///|
fn timeline_kind_name(kind : EventKind) -> String {
  match kind {
    FactSet(_, _, _, _, _, _, _) => "fact"
    FactRetracted(_, _) => "retract"
    DependencyAdded(_, _) => "dependency"
    DependencyRemoved(_, _) => "undependency"
    TaskFieldSet(_, _, _) => "field"
    DecisionAdded(_, _, _, _, _) => "decision"
    DecisionDepends(_, _) => "decision-depends"
    ObservationAdded(_, _, _, _, _, _) => "observation"
    ArtifactAdded(_, _, _, _) => "artifact"
    PolicySet(_, _, _, _) => "policy"
    ActionStateSet(_, _, _, _, _, _, _, _, _, _, _, _) => "action"
    MergeStrategySet(_, _) => "merge-strategy"
    SecuritySet(_, _, _, _) => "security"
    DecisionRetracted(_) => "decision-retract"
    ObservationRetracted(_) => "observation-retract"
    ArtifactRetracted(_) => "artifact-retract"
    TaskFieldCleared(_, _) => "field-clear"
    VectorSet(_, _) => "vector"
  }
}

///|
fn timeline_summary(kind : EventKind) -> String {
  match kind {
    FactSet(subject, predicate, object, _, _, _, _) =>
      "fact " + subject + "#" + predicate + "=" + object
    FactRetracted(subject, predicate) => "retract " + subject + "#" + predicate
    DependencyAdded(_, dependency) => "dependency added " + dependency
    DependencyRemoved(_, dependency) => "dependency removed " + dependency
    TaskFieldSet(_, field, value) => "set " + field + "=" + value
    DecisionAdded(id, question, choice, _, _) =>
      "decision " + id + ": " + question + " -> " + choice
    DecisionDepends(id, dependency) =>
      "decision " + id + " depends on " + dependency
    ObservationAdded(id, tool, status, _, _, _) =>
      "observation " + id + ": " + tool + " " + status
    ArtifactAdded(id, name, uri, _) =>
      "artifact " + id + ": " + name + " -> " + uri
    PolicySet(scope, key, value, enabled) =>
      "policy " +
      scope +
      "." +
      key +
      "=" +
      value +
      (if enabled { " on" } else { " off" })
    ActionStateSet(id, _, description, _, _, _, _, _, _, status, _, _) =>
      "action " + id + ": " + description + " [" + status + "]"
    MergeStrategySet(field, strategy) =>
      "merge strategy " + field + "=" + strategy
    SecuritySet(category, target, detail, value) =>
      "security " +
      category +
      " " +
      target +
      (if detail.is_blank() { "" } else { "/" + detail }) +
      "=" +
      value
    DecisionRetracted(id) => "retract decision " + id
    ObservationRetracted(id) => "retract observation " + id
    ArtifactRetracted(id) => "retract artifact " + id
    TaskFieldCleared(_, field) => "clear field " + field
    VectorSet(vector_id, _) => "vector set " + vector_id
  }
}

///|
pub fn Box::timeline(self : Box) -> Array[TimelineEntry] {
  let (ordered, _, dropped) = self.build_event_index()
  let entries : Array[TimelineEntry] = []
  for index in 0..<ordered.length() {
    let event = ordered[index]
    entries.push({
      position: dropped + index + 1,
      event_id: event.id,
      clock: event.clock,
      author: event.author,
      kind: timeline_kind_name(event.kind),
      summary: timeline_summary(event.kind),
    })
  }
  entries
}

///|
/// 按 agent 脱敏的 timeline：任务字段（TaskFieldSet）的值——
/// - 对该 agent 不可见 → 全遮 `***`（按角色差异化的强遮）
/// - 可见但被标记为敏感 → 按字段脱敏策略（full 全遮 / partial 首尾保留 /
///   hash 哈希化，见 set_sensitive_mode）打码
/// - 其余 → 原值。
/// 脱敏为纯展示层，不影响 stateHash。
pub fn Box::timeline_for(self : Box, agent_id : String) -> Array[TimelineEntry] {
  let (ordered, _, dropped) = self.build_event_index()
  let entries : Array[TimelineEntry] = []
  for index in 0..<ordered.length() {
    let event = ordered[index]
    let summary = match event.kind {
      TaskFieldSet(_, field, value) =>
        "set" +
        " " +
        field +
        "=" +
        (if !self.is_field_visible(field, agent_id) {
          "***"
        } else if self.is_sensitive_field(field) {
          redact_value(value, self.sensitive_mode(field))
        } else {
          value
        })
      _ => timeline_summary(event.kind)
    }
    entries.push({
      position: dropped + index + 1,
      event_id: event.id,
      clock: event.clock,
      author: event.author,
      kind: timeline_kind_name(event.kind),
      summary,
    })
  }
  entries
}

///|
fn normalize_causal_node(box : Box, dependency : String) -> String {
  if box.observation_by_id(dependency) is Some(_) {
    dependency
  } else if dependency.has_prefix("observation:") {
    dependency[12:].to_owned()
  } else {
    dependency
  }
}

///|
fn add_causal_edge(
  edges : Array[CausalEdge],
  seen : Map[String, Bool],
  from : String,
  to : String,
  relation : String,
) -> Unit {
  let key = from + "\u{1f}" + to + "\u{1f}" + relation
  if !seen.contains(key) {
    seen.set(key, true)
    edges.push({ from, to, relation, })
  }
}

///|
pub fn Box::causal_graph(self : Box) -> Array[CausalEdge] {
  let edges : Array[CausalEdge] = []
  let seen : Map[String, Bool] = Map([])
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(decision) =>
        for dependency in decision.depends_on {
          add_causal_edge(
            edges,
            seen,
            normalize_causal_node(self, dependency),
            decision.id,
            "depends",
          )
        }
      None => ()
    }
  }
  let status = self.status_of(self.task_id)
  if status == "blocked" {
    for id in self.observation_ids {
      match self.observations.get(id) {
        Some(observation) =>
          if observation.task_id == self.task_id &&
            failed_status(observation.status) {
            add_causal_edge(edges, seen, observation.id, "status", "blocks")
          }
        None => ()
      }
    }
    match self.current_decision() {
      Some(decision) =>
        add_causal_edge(edges, seen, decision.id, "status", "explains")
      None => ()
    }
  }
  match self.field_state(self.task_id, "status") {
    Some(state) =>
      add_causal_edge(edges, seen, state.event_id, "status", "sets")
    None => ()
  }
  edges
}

///|
/// I10：决策依赖图——可直接渲染的节点+边结构，含环检测。
/// 复用 causal_graph() 的边，补节点提取（decision/observation/status），
/// 并 DFS 检测环。纯只读派生，不进 stateHash。
pub fn Box::decision_graph(self : Box) -> DecisionGraph {
  let edges = self.causal_graph()
  // 从边集合提取节点
  let node_map : Map[String, GraphNode] = Map([])
  for edge in edges {
    // from 节点
    if !node_map.contains(edge.from) {
      node_map.set(edge.from, self.build_graph_node(edge.from))
    }
    // to 节点
    if !node_map.contains(edge.to) {
      node_map.set(edge.to, self.build_graph_node(edge.to))
    }
  }
  let nodes : Array[GraphNode] = Array::from_iter(node_map.values())
  nodes.sort_by(fn(a, b) { a.id.compare(b.id) })
  // 环检测
  let cycles = self.detect_cycles(edges)
  { nodes, edges, cycles, }
}

///|
/// I10：按节点 id 推断 kind/label。
fn Box::build_graph_node(self : Box, id : String) -> GraphNode {
  if id == "status" {
    let current = self.status_of(self.task_id)
    return { id, kind: "status", label: "status=" + current, }
  }
  match self.decision_by_id(id) {
    Some(decision) =>
      return {
        id,
        kind: "decision",
        label: decision.question + " → " + decision.choice,
      }
    None => ()
  }
  match self.observation_by_id(id) {
    Some(observation) =>
      return {
        id,
        kind: "observation",
        label: observation.tool + ":" + observation.status,
      }
    None => ()
  }
  { id, kind: "unknown", label: id, }
}

///|
/// I10：DFS 环检测。返回所有检测到的环（节点 id 序列，含首尾）。
fn Box::detect_cycles(
  self : Box,
  edges : Array[CausalEdge],
) -> Array[Array[String]] {
  // 构建邻接表
  let adj : Map[String, Array[String]] = Map([])
  for edge in edges {
    let list = match adj.get(edge.from) {
      Some(value) => value
      None => []
    }
    list.push(edge.to)
    adj.set(edge.from, list)
  }
  let cycles : Array[Array[String]] = []
  let visited : Map[String, Bool] = Map([])
  let stack : Map[String, Bool] = Map([])
  let path : Array[String] = []
  // 对每个节点做 DFS
  let nodes : Array[String] = Array::from_iter(adj.keys())
  for start in nodes {
    if !visited.get_or_default(start, false) {
      self.dfs_cycle(start, adj, visited, stack, path, cycles)
    }
  }
  cycles
}

///|
fn Box::dfs_cycle(
  self : Box,
  node : String,
  adj : Map[String, Array[String]],
  visited : Map[String, Bool],
  stack : Map[String, Bool],
  path : Array[String],
  cycles : Array[Array[String]],
) -> Unit {
  visited.set(node, true)
  stack.set(node, true)
  path.push(node)
  match adj.get(node) {
    Some(neighbors) =>
      for neighbor in neighbors {
        if !visited.get_or_default(neighbor, false) {
          self.dfs_cycle(neighbor, adj, visited, stack, path, cycles)
        } else if stack.get_or_default(neighbor, false) {
          // 找到环：从 path 中截取环
          let mut start_idx = -1
          let mut i = 0
          while i < path.length() {
            if path[i] == neighbor {
              start_idx = i
            }
            i += 1
          }
          if start_idx >= 0 {
            let cycle : Array[String] = []
            let mut j = start_idx
            while j < path.length() {
              cycle.push(path[j])
              j += 1
            }
            cycle.push(neighbor)
            cycles.push(cycle)
          }
        }
      }
    None => ()
  }
  ignore(path.pop())
  stack.set(node, false)
}

///|
fn fact_label(key : String) -> String {
  let parts = Array::from_iter(key.split("\u{1f}"))
  if parts.length() == 2 {
    parts[0].to_owned() + "#" + parts[1].to_owned()
  } else {
    key
  }
}

///|
pub fn Box::diff(
  self : Box,
  from : String,
  to : String,
) -> Result[DiffReport, LoomError] {
  let from_snapshot = match self.snapshot_at(from) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let to_snapshot = match self.snapshot_at(to) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if from_snapshot.position > to_snapshot.position {
    return Err(InvalidRange)
  }
  let from_box = match from_snapshot.restore(agent_id=self.agent_id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let to_box = match to_snapshot.restore(agent_id=self.agent_id) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let facts_added : Array[String] = []
  let facts_removed : Array[String] = []
  let facts_changed : Array[String] = []
  for key in sorted_keys(to_box.facts) {
    if !from_box.facts.contains(key) {
      facts_added.push(fact_label(key))
    } else {
      let before = from_box.facts.get(key)
      let after = to_box.facts.get(key)
      match (before, after) {
        (Some(old), Some(current)) =>
          if old.object != current.object || old.retracted != current.retracted {
            facts_changed.push(fact_label(key))
          }
        _ => ()
      }
    }
  }
  for key in sorted_keys(from_box.facts) {
    if !to_box.facts.contains(key) {
      facts_removed.push(fact_label(key))
    }
  }
  let decisions_added : Array[String] = []
  let decisions_removed : Array[String] = []
  for id in to_box.decision_ids {
    if !from_box.decisions.contains(id) {
      match to_box.decisions.get(id) {
        Some(decision) => decisions_added.push(decision.id)
        None => ()
      }
    }
  }
  for id in from_box.decision_ids {
    if !to_box.decisions.contains(id) {
      match from_box.decisions.get(id) {
        Some(decision) => decisions_removed.push(decision.id)
        None => ()
      }
    }
  }
  let observations_added : Array[String] = []
  for id in to_box.observation_ids {
    if !from_box.observations.contains(id) {
      match to_box.observations.get(id) {
        Some(observation) => observations_added.push(observation.id)
        None => ()
      }
    }
  }
  let artifacts_added : Array[String] = []
  for id in to_box.artifact_ids {
    if !from_box.artifacts.contains(id) {
      match to_box.artifacts.get(id) {
        Some(artifact) => artifacts_added.push(artifact.id)
        None => ()
      }
    }
  }
  Ok({
    from,
    to,
    facts_added,
    facts_removed,
    facts_changed,
    decisions_added,
    decisions_removed,
    observations_added,
    artifacts_added,
    status_before: from_box.status_of(self.task_id),
    status_after: to_box.status_of(self.task_id),
  })
}

///|
pub fn Box::explain_rules(
  self : Box,
  agent_id : String,
) -> Result[Array[RuleHit], LoomError] {
  let task_id = self.task_id
  let status = self.status_of(task_id)
  let owner = match self.field_state(task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  let owner_mismatch = match owner {
    Some(value) => value != agent_id
    None => false
  }
  let only_blocked = match self.policy_for(task_id, "next") {
    Some(policy) => policy.enabled && policy.value == "only_blocked"
    None => false
  }
  let blocked_hit = !owner_mismatch && status == "blocked"
  let open_hit = !owner_mismatch && status == "open" && !only_blocked
  let rules : Array[RuleHit] = []
  rules.push({
    rule: "R1",
    matched: only_blocked,
    description: if only_blocked {
      "policy only_blocked matched"
    } else {
      "policy only_blocked not matched"
    },
  })
  rules.push({
    rule: "R2",
    matched: owner_mismatch,
    description: if owner_mismatch {
      "agent does not own task; no actions"
    } else {
      "agent owns task"
    },
  })
  rules.push({
    rule: "R3",
    matched: blocked_hit,
    description: if blocked_hit {
      "task is blocked; regression test suggested"
    } else {
      "task is not blocked"
    },
  })
  rules.push({
    rule: "R4",
    matched: open_hit,
    description: if open_hit {
      "task is open; start work suggested"
    } else {
      "task is not open or next is restricted"
    },
  })
  Ok(rules)
}

///|
pub fn Box::health(self : Box) -> HealthReport {
  let mut unlinked = 0
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(observation) =>
        if observation.task_id.is_blank() || observation.task_id != self.task_id {
          unlinked = unlinked + 1
        }
      None => ()
    }
  }
  {
    contradictions: self.contradictions().length(),
    stale_decisions: self.stale_decisions().length(),
    unlinked_observations: unlinked,
  }
}

///|
fn audit_json_optional(value : String?) -> String {
  match value {
    Some(text) => "\"" + json_escape(text) + "\""
    None => "null"
  }
}

///|
fn audit_json_chain(chain : Array[ExplanationStep]) -> String {
  let mut output = "["
  for index in 0..<chain.length() {
    if index > 0 {
      output = output + ","
    }
    let step = chain[index]
    output = output +
      "{\"kind\":\"" +
      json_escape(step.kind) +
      "\",\"id\":\"" +
      json_escape(step.id) +
      "\",\"text\":\"" +
      json_escape(step.text) +
      "\",\"rationale\":" +
      audit_json_optional(step.rationale) +
      "}"
  }
  output + "]"
}

///|
fn audit_json_field(field : FieldView, explanation : Explanation) -> String {
  "{\"field\":\"" +
  json_escape(field.field) +
  "\",\"value\":\"" +
  json_escape(field.value) +
  "\",\"chain\":" +
  audit_json_chain(explanation.chain) +
  "}"
}

///|
pub fn Box::export_audit(self : Box) -> String {
  let (ordered, _, _) = self.build_event_index()
  let mut events = "["
  for index in 0..<ordered.length() {
    if index > 0 {
      events = events + ","
    }
    events = events + event_json(ordered[index])
  }
  events = events + "]"
  let mut explanations = "["
  let mut first = true
  for field in self.field_views(self.task_id) {
    match self.why(self.task_id, field.field) {
      Ok(explanation) => {
        if !first {
          explanations = explanations + ","
        }
        first = false
        explanations = explanations + audit_json_field(field, explanation)
      }
      Err(_) => ()
    }
  }
  match self.current_decision() {
    Some(decision) =>
      match self.why_decision(decision.id) {
        Ok(explanation) => {
          if !first {
            explanations = explanations + ","
          }
          first = false
          explanations = explanations +
            "{\"decisionId\":\"" +
            json_escape(decision.id) +
            "\",\"chain\":" +
            audit_json_chain(explanation.chain) +
            "}"
        }
        Err(_) => ()
      }
    None => ()
  }
  explanations = explanations + "]"
  let health = self.health()
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  // E5 合并冲突可观测：冲突统计 + 解决建议透出（JSON 附加字段，旧客户端兼容）
  let stats = self.conflict_stats()
  let mut suggestions_json = "["
  for index in 0..<stats.suggestions.length() {
    if index > 0 {
      suggestions_json = suggestions_json + ","
    }
    suggestions_json = suggestions_json +
      "\"" +
      json_escape(stats.suggestions[index]) +
      "\""
  }
  suggestions_json = suggestions_json + "]"
  "{\"taskId\":\"" +
  json_escape(self.task_id) +
  "\",\"agentId\":\"" +
  json_escape(self.agent_id) +
  "\",\"stateHash\":\"" +
  json_escape(self.state_hash()) +
  "\",\"eventCount\":" +
  self.event_count().to_string() +
  ",\"events\":" +
  events +
  ",\"explanations\":" +
  explanations +
  ",\"health\":{\"contradictions\":" +
  health.contradictions.to_string() +
  ",\"staleDecisions\":" +
  health.stale_decisions.to_string() +
  ",\"unlinkedObservations\":" +
  health.unlinked_observations.to_string() +
  "},\"conflictStats\":{\"total\":" +
  stats.total.to_string() +
  ",\"fieldConflicts\":" +
  stats.field_conflicts.to_string() +
  ",\"factConflicts\":" +
  stats.fact_conflicts.to_string() +
  ",\"suggestions\":" +
  suggestions_json +
  "},\"mergeReport\":{\"stateHash\":\"" +
  json_escape(self.state_hash()) +
  "\",\"eventCount\":" +
  self.event_count().to_string() +
  ",\"baseEventsDropped\":" +
  dropped.to_string() +
  "}}"
}

///|
/// G6：安全审计日志。从事件流**派生**安全敏感事件的结构化审计轨迹——
/// 筛 SecuritySet（permission/field_visibility/sensitive/smode/seal）与
/// PolicySet，渲染为 JSON 数组 `{who, clock, eventId, action, target, detail}`。
/// 纯派生视图（不入 canonical、不进 stateHash、不新增事件类型），与
/// export_audit（调试解释视图）互补：后者解释"字段为何如此"，本函数回答
/// "谁在何时改了什么安全设置"。
pub fn Box::security_audit(self : Box) -> String {
  let (ordered, _, _) = self.build_event_index()
  let entries : Array[String] = []
  for event in ordered {
    let action = match event.kind {
      SecuritySet(category, _, _, _) =>
        // 映射为人类可读的安全动作名。
        if category == "permission" {
          "set_permission"
        } else if category == "visibility" {
          "set_field_visibility"
        } else if category == "sensitive" {
          "set_sensitive"
        } else if category == "smode" {
          "set_sensitive_mode"
        } else if category == "seal" {
          "seal_integrity"
        } else {
          "security:" + category
        }
      PolicySet(_, key, _, _) => "set_policy:" + key
      _ => ""
    }
    if action.is_empty() {
      continue
    }
    let (target, detail) = match event.kind {
      SecuritySet(_, t, d, v) => (t, d + "=" + v)
      PolicySet(scope, _, v, enabled) =>
        (
          scope,
          "enabled=" + (if enabled { "true" } else { "false" }) + ",value=" + v,
        )
      _ => ("", "")
    }
    entries.push(
      "{\"who\":\"" +
      json_escape(event.author) +
      "\",\"clock\":" +
      event.clock.to_string() +
      ",\"eventId\":\"" +
      json_escape(event.id) +
      "\",\"action\":\"" +
      json_escape(action) +
      "\",\"target\":\"" +
      json_escape(target) +
      "\",\"detail\":\"" +
      json_escape(detail) +
      "\"}",
    )
  }
  let mut json = "["
  for index in 0..<entries.length() {
    if index > 0 {
      json = json + ","
    }
    json = json + entries[index]
  }
  json + "]"
}

///|
pub fn Store::timeline(
  self : Store,
  task_id : String,
) -> Result[Array[TimelineEntry], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.timeline())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::causal_graph(
  self : Store,
  task_id : String,
) -> Result[Array[CausalEdge], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.causal_graph())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::diff(
  self : Store,
  task_id : String,
  from : String,
  to : String,
) -> Result[DiffReport, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.diff(from, to)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::explain_rules(
  self : Store,
  task_id : String,
  agent_id : String,
) -> Result[Array[RuleHit], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.explain_rules(agent_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::health(
  self : Store,
  task_id : String,
) -> Result[HealthReport, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.health())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::export_audit(
  self : Store,
  task_id : String,
) -> Result[String, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.export_audit())
    None => Err(TaskNotFound)
  }
}
