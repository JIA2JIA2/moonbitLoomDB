///|
struct FactState {
  object : String
  event_id : String
  retracted : Bool
  valid_from : String?
  valid_to : String?
  source : String?
  confidence : Double?
}

///|
struct FieldState {
  value : String
  event_id : String
}

///|
struct DecisionState {
  id : String
  question : String
  choice : String
  rationale : String
  supersedes : String?
  mut superseded_by : String?
  depends_on : Array[String]
}

///|
struct ObservationState {
  id : String
  tool : String
  status : String
  summary : String
  task_id : String
  output_ref : String?
}

///|
struct ArtifactState {
  id : String
  name : String
  uri : String
  content_hash : String
}

///|
struct PolicyState {
  scope : String
  key : String
  value : String
  enabled : Bool
}

///|
struct ActionState {
  id : String
  key : String
  description : String
  priority : String
  depends_on : Array[String]
  requires_approval : Bool
  retry_delay : Int32
  retry_max : Int32
  attempts : Int32
  status : String
  observation_id : String
  plan_id : String
}

///|
struct DependencyState {
  event_id : String
}

///|
struct BoxBase {
  events_dropped : Int32
  last_event_id : String
  clock : Int32
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
}

///|
pub struct Box {
  task_id : String
  agent_id : String
  mut template : String?
  mut slots : Array[BoxSlot]
  mut clock : Int32
  mut events : Array[Event]
  mut base : BoxBase?
  mut now : String
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
  mut search_index_cache : Array[SearchHit]?
  mut search_index_id_index : Map[String, Int32]
  mut event_index_cache : (Array[Event], Map[String, Int32], Int32)?
  mut cache_version : Int32
  mut state_hash_cache : String?
  /// 已 replay 到的最大 clock（rebuild 增量 apply 优化）
  mut replayed_clock : Int32
  /// 最后一次 rebuild 时 replay 的 events 数量（快速路径检测 events 集合变化）
  mut replayed_count : Int32
  /// canonical() 输出缓存（5000 facts → ~400KB 大字符串生成 + join 省掉）
  mut canonical_cache : String?
}

///|
fn template_slots(name : String) -> Array[BoxSlot]? {
  if name == "bugfix" {
    Some([
      { kind: "field", name: "status", },
      { kind: "field", name: "owner", },
      { kind: "decision", name: "current", },
      { kind: "observation", name: "tool-result", },
    ])
  } else {
    None
  }
}

///|
fn new_box(task_id : String, agent_id : String) -> Box {
  {
    task_id,
    agent_id,
    template: None,
    slots: [],
    clock: 0,
    events: [],
    base: None,
    now: "9999-12-31",
    facts: Map([]),
    tasks: Map([]),
    decisions: Map([]),
    decision_ids: [],
    observations: Map([]),
    observation_ids: [],
    artifacts: Map([]),
    artifact_ids: [],
    policies: Map([]),
    actions: Map([]),
    action_ids: [],
    merge_strategies: Map([]),
    permissions: Map([]),
    field_visibility: Map([]),
    sensitive_fields: Map([]),
    integrity_ledger: None,
    dependencies: Map([]),
    search_index_cache: None,
    search_index_id_index: Map([]),
    event_index_cache: None,
    cache_version: 0,
    state_hash_cache: None,
    replayed_clock: 0,
    replayed_count: 0,
    canonical_cache: None,
  }
}

///|
fn copy_facts(source : Map[String, FactState]) -> Map[String, FactState] {
  let result : Map[String, FactState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, {
          object: value.object,
          event_id: value.event_id,
          retracted: value.retracted,
          valid_from: value.valid_from,
          valid_to: value.valid_to,
          source: value.source,
          confidence: value.confidence,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_fields(source : Map[String, FieldState]) -> Map[String, FieldState] {
  let result : Map[String, FieldState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, { value: value.value, event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_tasks(
  source : Map[String, Map[String, FieldState]],
) -> Map[String, Map[String, FieldState]] {
  let result : Map[String, Map[String, FieldState]] = Map([])
  for task_id in source.keys() {
    match source.get(task_id) {
      Some(fields) => result.set(task_id, copy_fields(fields))
      None => ()
    }
  }
  result
}

///|
fn copy_dependencies(
  source : Map[String, DependencyState],
) -> Map[String, DependencyState] {
  let result : Map[String, DependencyState] = Map([])
  for dependency in source.keys() {
    match source.get(dependency) {
      Some(value) => result.set(dependency, { event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_decisions(
  source : Map[String, DecisionState],
) -> Map[String, DecisionState] {
  let result : Map[String, DecisionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          question: value.question,
          choice: value.choice,
          rationale: value.rationale,
          supersedes: value.supersedes,
          superseded_by: value.superseded_by,
          depends_on: value.depends_on.copy(),
        })
      None => ()
    }
  }
  result
}

///|
fn copy_observations(
  source : Map[String, ObservationState],
) -> Map[String, ObservationState] {
  let result : Map[String, ObservationState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: value.task_id,
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_artifacts(
  source : Map[String, ArtifactState],
) -> Map[String, ArtifactState] {
  let result : Map[String, ArtifactState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          name: value.name,
          uri: value.uri,
          content_hash: value.content_hash,
        })
      None => ()
    }
  }
  result
}

///|
fn policy_storage_key(scope : String, key : String) -> String {
  scope + "\u{1f}" + key
}

///|
fn copy_policies(source : Map[String, PolicyState]) -> Map[String, PolicyState] {
  let result : Map[String, PolicyState] = Map([])
  for storage_key in source.keys() {
    match source.get(storage_key) {
      Some(value) =>
        result.set(storage_key, {
          scope: value.scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_actions(source : Map[String, ActionState]) -> Map[String, ActionState] {
  let result : Map[String, ActionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          key: value.key,
          description: value.description,
          priority: value.priority,
          depends_on: value.depends_on.copy(),
          requires_approval: value.requires_approval,
          retry_delay: value.retry_delay,
          retry_max: value.retry_max,
          attempts: value.attempts,
          status: value.status,
          observation_id: value.observation_id,
          plan_id: value.plan_id,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_strategies(source : Map[String, String]) -> Map[String, String] {
  let result : Map[String, String] = Map([])
  for field in source.keys() {
    match source.get(field) {
      Some(value) => result.set(field, value)
      None => ()
    }
  }
  result
}

///|
fn copy_bool_map(source : Map[String, Bool]) -> Map[String, Bool] {
  let result : Map[String, Bool] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) => result.set(key, value)
      None => ()
    }
  }
  result
}

///|
fn BoxBase::copy(self : BoxBase) -> BoxBase {
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    facts: copy_facts(self.facts),
    tasks: copy_tasks(self.tasks),
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations: copy_observations(self.observations),
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies: copy_policies(self.policies),
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn BoxBase::fork(
  self : BoxBase,
  old_task_id : String,
  new_task_id : String,
) -> BoxBase {
  let tasks : Map[String, Map[String, FieldState]] = Map([])
  for task_id in self.tasks.keys() {
    let key = if task_id == old_task_id { new_task_id } else { task_id }
    match self.tasks.get(task_id) {
      Some(fields) => tasks.set(key, copy_fields(fields))
      None => ()
    }
  }
  let policies : Map[String, PolicyState] = Map([])
  for storage_key in self.policies.keys() {
    match self.policies.get(storage_key) {
      Some(value) => {
        let scope = if value.scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          value.scope
        }
        policies.set(policy_storage_key(scope, value.key), {
          scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      }
      None => ()
    }
  }
  let observations : Map[String, ObservationState] = Map([])
  for id in self.observations.keys() {
    match self.observations.get(id) {
      Some(value) =>
        observations.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: if value.task_id == old_task_id {
            new_task_id
          } else {
            value.task_id
          },
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    facts: copy_facts(self.facts),
    tasks,
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations,
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies,
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn action_depends(csv : String) -> Array[String] {
  let result : Array[String] = []
  for part in csv.split(",") {
    let value = part.to_owned()
    if !value.is_blank() {
      result.push(value)
    }
  }
  result
}

///|
///|
fn Box::apply_one_event(self : Box, event : Event) -> Unit {
  match event.kind {
    FactSet(subject, predicate, object, valid_from, valid_to, source, confidence) => {
      let key = subject + "\u{1f}" + predicate
      self.facts.set(key, {
        object,
        event_id: event.id,
        retracted: false,
        valid_from,
        valid_to,
        source,
        confidence,
      })
    }
    DependencyAdded(_, dependency) =>
      self.dependencies.set(dependency, { event_id: event.id, })
    DependencyRemoved(_, dependency) => self.dependencies.remove(dependency)
    FactRetracted(subject, predicate) => {
      let key = subject + "\u{1f}" + predicate
      let previous = self.facts.get(key)
      self.facts.set(key, {
        object: "",
        event_id: event.id,
        retracted: true,
        valid_from: None,
        valid_to: None,
        source: match previous {
          Some(state) => state.source
          None => None
        },
        confidence: match previous {
          Some(state) => state.confidence
          None => None
        },
      })
    }
    TaskFieldSet(task_id, field, value) => {
      let fields = self.tasks.get_or_init(task_id, fn() {
        let inner : Map[String, FieldState] = Map([])
        inner
      })
      let is_counter = match self.merge_strategies.get(field) {
        Some(strategy) => strategy == "counter"
        None => false
      }
      if is_counter {
        let previous = match fields.get(field) {
          Some(state) => parse_int(state.value).unwrap_or(0)
          None => 0
        }
        let increment = parse_int(value).unwrap_or(0)
        fields.set(field, {
          value: (previous + increment).to_string(),
          event_id: event.id,
        })
      } else {
        fields.set(field, { value, event_id: event.id, })
      }
    }
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      if !self.decisions.contains(id) {
        self.decision_ids.push(id)
      }
      self.decisions.set(id, {
        id,
        question,
        choice,
        rationale,
        supersedes,
        superseded_by: None,
        depends_on: [],
      })
      match supersedes {
        Some(previous) =>
          match self.decisions.get(previous) {
            Some(old) => old.superseded_by = Some(id)
            None => ()
          }
        None => ()
      }
    }
    DecisionDepends(decision_id, dependency) =>
      match self.decisions.get(decision_id) {
        Some(decision) =>
          if !decision.depends_on.contains(dependency) {
            decision.depends_on.push(dependency)
          }
        None => ()
      }
    ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
      if !self.observations.contains(id) {
        self.observation_ids.push(id)
      }
      self.observations.set(id, {
        id,
        tool,
        status,
        summary,
        task_id,
        output_ref,
      })
    }
    ArtifactAdded(id, name, uri, content_hash) =>
      if self.artifact_by_hash(content_hash) is None {
        if !self.artifacts.contains(id) {
          self.artifact_ids.push(id)
        }
        self.artifacts.set(id, { id, name, uri, content_hash, })
      }
    PolicySet(scope, key, value, enabled) =>
      self.policies.set(policy_storage_key(scope, key), {
        scope,
        key,
        value,
        enabled,
      })
    ActionStateSet(
      id,
      key,
      description,
      priority,
      depends_display,
      requires_approval,
      retry_delay,
      retry_max,
      attempts,
      status,
      observation_id,
      plan_id,
    ) => {
      if !self.actions.contains(id) {
        self.action_ids.push(id)
      }
      self.actions.set(id, {
        id,
        key,
        description,
        priority,
        depends_on: action_depends(depends_display),
        requires_approval,
        retry_delay,
        retry_max,
        attempts,
        status,
        observation_id,
        plan_id,
      })
    }
    MergeStrategySet(field, strategy) =>
      self.merge_strategies.set(field, strategy)
    SecuritySet(category, target, detail, value) =>
      if category == "permission" {
        self.permissions.set(target, value)
      } else if category == "visibility" {
        self.field_visibility.set(target + "\u{1f}" + detail, value == "1")
      } else if category == "sensitive" {
        self.sensitive_fields.set(target, value == "1")
      } else if category == "seal" {
        self.integrity_ledger = Some(value)
      }
  }
  // apply 完事件后自动维护 replayed_clock（append / incremental_apply / rebuild replay 全路径受益）
  if event.clock > self.replayed_clock {
    self.replayed_clock = event.clock
  }
}

///|
fn Box::rebuild(self : Box) -> Unit {
  self.invalidate_caches()

  // ── 1. 计算最大 clock，快速路径检测 ────────────────────────
  let mut max_clock : Int32 = 0
  for e in self.events {
    if e.clock > max_clock { max_clock = e.clock }
  }
  let current_count = self.events.length()
  // 快速路径：events 集合完全没变（max_clock + count 都没变）
  // 注意：merge push 同 clock 的 back-dated 事件 → count 变大 → 不触发（正确）
  //       compact 切分 → max_clock 变小 + count 变小 → 不触发（正确）
  if self.replayed_clock == max_clock && self.replayed_count == current_count && max_clock > 0 {
    let _hash = self.state_hash()
    return
  }

  // ── 2. 检测：是否存在 back-dated 事件 ────────────────────────
  // 如果 events 里有 clock <= replayed_clock 的事件，说明 events 集合被改过
  // （比如 merge 加了 back-dated、fork rewrite、compact 改了 events）
  // 这种情况下必须 clear + base copy + 全量 replay
  let sorted_for_check = sorted_events(self.events)
  let mut has_backdated : Bool = self.replayed_clock <= 0
  if !has_backdated {
    for e in sorted_for_check {
      if e.clock <= self.replayed_clock {
        has_backdated = true
        break
      }
    }
  }

  if has_backdated {
    // ═══ 全量重建路径 ═══ clear 所有派生状态 + base copy + replay 所有事件
    self.facts.clear()
    self.tasks.clear()
    self.decisions.clear()
    self.decision_ids.clear()
    self.observations.clear()
    self.observation_ids.clear()
    self.artifacts.clear()
    self.artifact_ids.clear()
    self.policies.clear()
    self.actions.clear()
    self.action_ids.clear()
    self.merge_strategies.clear()
    self.permissions.clear()
    self.field_visibility.clear()
    self.sensitive_fields.clear()
    self.integrity_ledger = None
    self.dependencies.clear()
    match self.base {
      Some(base) => {
        for key in base.facts.keys() {
          match base.facts.get(key) {
            Some(value) => self.facts.set(key, {
              object: value.object,
              event_id: value.event_id,
              retracted: value.retracted,
              valid_from: value.valid_from,
              valid_to: value.valid_to,
              source: value.source,
              confidence: value.confidence,
            })
            None => ()
          }
        }
        for dep in base.dependencies.keys() {
          match base.dependencies.get(dep) {
            Some(value) => self.dependencies.set(dep, { event_id: value.event_id })
            None => ()
          }
        }
        for task_id in base.tasks.keys() {
          match base.tasks.get(task_id) {
            Some(fields) => self.tasks.set(task_id, copy_fields(fields))
            None => ()
          }
        }
        for id in base.decision_ids {
          match base.decisions.get(id) {
            Some(value) => self.decisions.set(id, {
              id: value.id,
              question: value.question,
              choice: value.choice,
              rationale: value.rationale,
              supersedes: value.supersedes,
              superseded_by: value.superseded_by,
              depends_on: value.depends_on.copy(),
            })
            None => ()
          }
          self.decision_ids.push(id)
        }
        for id in base.observation_ids {
          match base.observations.get(id) {
            Some(value) => self.observations.set(id, {
              id: value.id,
              tool: value.tool,
              status: value.status,
              summary: value.summary,
              task_id: value.task_id,
              output_ref: value.output_ref,
            })
            None => ()
          }
          self.observation_ids.push(id)
        }
        for id in base.artifact_ids {
          match base.artifacts.get(id) {
            Some(value) => self.artifacts.set(id, {
              id: value.id,
              name: value.name,
              uri: value.uri,
              content_hash: value.content_hash,
            })
            None => ()
          }
          self.artifact_ids.push(id)
        }
        for sk in base.policies.keys() {
          match base.policies.get(sk) {
            Some(v) => self.policies.set(sk, { scope: v.scope, key: v.key, value: v.value, enabled: v.enabled })
            None => ()
          }
        }
        for f in base.merge_strategies.keys() {
          match base.merge_strategies.get(f) {
            Some(v) => self.merge_strategies.set(f, v)
            None => ()
          }
        }
        for a in base.permissions.keys() {
          match base.permissions.get(a) {
            Some(v) => self.permissions.set(a, v)
            None => ()
          }
        }
        for k in base.field_visibility.keys() {
          match base.field_visibility.get(k) {
            Some(v) => self.field_visibility.set(k, v)
            None => ()
          }
        }
        for f in base.sensitive_fields.keys() {
          match base.sensitive_fields.get(f) {
            Some(v) => self.sensitive_fields.set(f, v)
            None => ()
          }
        }
        match base.integrity_ledger {
          Some(v) => self.integrity_ledger = Some(v)
          None => ()
        }
        for id in base.action_ids {
          match base.actions.get(id) {
            Some(value) => self.actions.set(id, {
              id: value.id,
              key: value.key,
              description: value.description,
              priority: value.priority,
              depends_on: value.depends_on.copy(),
              requires_approval: value.requires_approval,
              retry_delay: value.retry_delay,
              retry_max: value.retry_max,
              attempts: value.attempts,
              status: value.status,
              observation_id: value.observation_id,
              plan_id: value.plan_id,
            })
            None => ()
          }
          self.action_ids.push(id)
        }
      }
      None => ()
    }
    let ordered = sorted_for_check
    for event in ordered {
      self.apply_one_event(event)
    }
  } else {
    // ═══ 增量重建路径 ═══ events 全是 clock > replayed_clock 的新增事件
    let ordered = sorted_for_check
    for event in ordered {
      if event.clock > self.replayed_clock {
        self.apply_one_event(event)
      }
    }
  }

  self.replayed_clock = max_clock
  self.replayed_count = current_count
  // rebuild 完成后 state 全齐，预计算并缓存 state_hash
  let _final_hash = self.state_hash()
}

///|
fn Box::invalidate_caches(self : Box) -> Unit {
  self.search_index_cache = None
  self.search_index_id_index = Map([])
  self.event_index_cache = None
  self.cache_version = self.cache_version + 1
  self.state_hash_cache = None
  self.canonical_cache = None
}

///|
fn Box::append(self : Box, kind : EventKind) -> Event {
  self.clock = self.clock + 1
  let event : Event = {
    id: self.agent_id + "#" + self.clock.to_string(),
    author: self.agent_id,
    clock: self.clock,
    kind,
  }
  self.events.push(event)
  self.apply_one_event(event)
  self.incremental_update_caches(event)
  event
}

///|
fn Box::incremental_update_caches(self : Box, event : Event) -> Unit {
  // state_hash + canonical 增量更新失效
  self.state_hash_cache = None
  self.canonical_cache = None
  // event_index_cache: O(1) push 到有序数组（append 事件 Lamport 必然最大）
  match self.event_index_cache {
    Some((ordered, positions, dropped)) => {
      ordered.push(event)
      positions.set(event.id, dropped + ordered.length())
    }
    None => ()
  }
  // search_index_cache: 精确 patch（upsert / 删除），而非全量 invalidate
  match self.search_index_cache {
    Some(_) => self.patch_search_index(event)
    None => ()
  }
}

///|
fn Box::patch_search_index(self : Box, event : Event) -> Unit {
  match event.kind {
    FactSet(subj, pred, obj, _, _, _, _) => {
      let key = "fact:" + subj + "\u{1f}" + pred
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("subject", subj)
      fields.set("predicate", pred)
      fields.set("object", obj)
      let text = subj + "#" + pred + "=" + obj
      let hit : SearchHit = {
        kind: "fact",
        id: subj + "#" + pred,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    FactRetracted(subj, pred) => {
      let key = "fact:" + subj + "\u{1f}" + pred
      self.remove_search_hit(key)
    }
    DecisionAdded(id, question, choice, rationale, _) => {
      let key = "decision:" + id
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("question", question)
      fields.set("choice", choice)
      fields.set("rationale", rationale)
      let mut text = id + ": " + question + " -> " + choice
      if !rationale.is_blank() {
        text = text + " (" + rationale + ")"
      }
      let hit : SearchHit = {
        kind: "decision",
        id,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    ObservationAdded(id, tool, status, summary, _, _) => {
      let key = "observation:" + id
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("tool", tool)
      fields.set("status", status)
      fields.set("summary", summary)
      let text = id + ": " + tool + " " + status + " " + summary
      let hit : SearchHit = {
        kind: "observation",
        id,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    ArtifactAdded(id, _, _, _) => {
      // 只有 content_hash 去重后 self.artifacts 里真的新增了才 upsert
      match self.artifacts.get(id) {
        Some(_) => {
          let key = "artifact:" + id
          let position = self.current_position(event.id)
          let art = self.artifacts.get(id).unwrap()
          let fields : Map[String, String] = Map([])
          fields.set("name", art.name)
          fields.set("uri", art.uri)
          fields.set("contentHash", art.content_hash)
          let hit : SearchHit = {
            kind: "artifact",
            id,
            text: id + ": " + art.name + " -> " + art.uri,
            task_id: self.task_id,
            event_id: event.id,
            position,
            fields,
          }
          self.upsert_search_hit(key, hit)
        }
        None => ()  // 被 artifact_by_hash 去重了，不进 hits
      }
    }
    DependencyAdded(_, dependency) => {
      let key = "dependency:" + dependency
      let position = self.current_position(event.id)
      // 只有首次添加的 DependencyAdded 事件有意义（LWW 不覆盖依赖）
      match self.search_index_id_index.get(key) {
        Some(_) => ()  // 已存在，不重复 push
        None => {
          let fields : Map[String, String] = Map([])
          fields.set("dependency", dependency)
          let hit : SearchHit = {
            kind: "dependency",
            id: dependency,
            text: dependency,
            task_id: self.task_id,
            event_id: event.id,
            position,
            fields,
          }
          self.upsert_search_hit(key, hit)
        }
      }
    }
    DependencyRemoved(_, dependency) => {
      let key = "dependency:" + dependency
      self.remove_search_hit(key)
    }
    _ => ()  // 其他 EventKind 不影响 search_index
  }
}

///|
fn Box::current_position(self : Box, event_id : String) -> Int32 {
  match self.event_index_cache {
    Some((_, positions, _)) => match positions.get(event_id) {
      Some(pos) => pos
      None => 0
    }
    None => 0
  }
}

///|
fn Box::upsert_search_hit(self : Box, index_key : String, hit : SearchHit) -> Unit {
  match self.search_index_cache {
    Some(hits) => {
      match self.search_index_id_index.get(index_key) {
        Some(pos) => hits[pos] = hit   // LWW 覆盖同 id
        None => {
          self.search_index_id_index.set(index_key, hits.length())
          hits.push(hit)
        }
      }
    }
    None => ()  // 无缓存时跳过，下次 search_index() 会全量构建
  }
}

///|
fn Box::remove_search_hit(self : Box, index_key : String) -> Unit {
  match self.search_index_cache {
    Some(hits) => {
      match self.search_index_id_index.get(index_key) {
        Some(pos) => {
          ignore(hits.remove(pos))
          self.search_index_id_index.remove(index_key)
          // 删除后 pos 之后的所有 index 前移
          for k in self.search_index_id_index.keys() {
            match self.search_index_id_index.get(k) {
              Some(idx) if idx > pos =>
                self.search_index_id_index.set(k, idx - 1)
              _ => ()
            }
          }
        }
        None => ()
      }
    }
    None => ()
  }
}

///|
fn Box::copy_box(self : Box) -> Box {
  let copy = new_box(self.task_id, self.agent_id)
  copy.template = self.template
  copy.slots = self.slots.copy()
  copy.events = self.events.copy()
  copy.base = match self.base {
    Some(base) => Some(base.copy())
    None => None
  }
  copy.now = self.now
  copy.clock = self.clock
  copy.rebuild()
  copy
}

///|
fn Box::apply_template(self : Box, name : String) -> Result[Unit, LoomError] {
  let slots = match template_slots(name) {
    Some(value) => value
    None => return Err(UnknownTemplate)
  }
  self.template = Some(name)
  self.slots = slots
  Ok(())
}

///|
pub fn Box::template(self : Box) -> String? {
  self.template
}

///|
pub fn Box::slots(self : Box) -> Array[BoxSlot] {
  self.slots.copy()
}

///|
pub fn Box::task_id(self : Box) -> String {
  self.task_id
}

///|
pub fn Box::agent_id(self : Box) -> String {
  self.agent_id
}

///|
pub fn Box::clock(self : Box) -> Int32 {
  self.clock
}

///|
pub fn Box::events(self : Box) -> Array[Event] {
  self.build_event_index().0.copy()
}

///|
pub fn Box::event_count(self : Box) -> Int32 {
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  dropped + self.events.length()
}

///|
pub fn Box::stored_event_count(self : Box) -> Int32 {
  self.events.length()
}

///|
/// 增量 apply 一组事件到已 rebuild 好的 Box。用于 checkpoint + delta restore：
/// checkpoint.restore() 得到 prefix box.clock = N，然后 new_events 全 clock > N。
/// O(delta) 增量更新，不重新 rebuild 所有事件。
pub fn Box::apply_events_incremental(self : Box, new_events : Array[Event]) -> Box {
  for event in new_events {
    if event.clock > self.clock { self.clock = event.clock }
    self.events.push(event)
    self.apply_one_event(event)
    self.incremental_update_caches(event)
  }
  self
}

///|
fn digit_at(value : String, index : Int32) -> Int32? {
  match value.get_char(index) {
    Some(char) =>
      if char.is_ascii_digit() {
        Some(char.to_int() - '0'.to_int())
      } else {
        None
      }
    None => None
  }
}

///|
fn valid_date(value : String) -> Bool {
  if value.length() != 10 {
    return false
  }
  if value.get_char(4) != Some('-') || value.get_char(7) != Some('-') {
    return false
  }
  let month_high = match digit_at(value, 5) {
    Some(digit) => digit
    None => return false
  }
  let month_low = match digit_at(value, 6) {
    Some(digit) => digit
    None => return false
  }
  let day_high = match digit_at(value, 8) {
    Some(digit) => digit
    None => return false
  }
  let day_low = match digit_at(value, 9) {
    Some(digit) => digit
    None => return false
  }
  for index in [0, 1, 2, 3] {
    match digit_at(value, index) {
      Some(_) => ()
      None => return false
    }
  }
  let month = month_high * 10 + month_low
  let day = day_high * 10 + day_low
  month >= 1 && month <= 12 && day >= 1 && day <= 31
}

///|
fn valid_confidence(confidence : Double?) -> Bool {
  match confidence {
    Some(value) => value.is_finite() && value >= 0.0 && value <= 1.0
    None => true
  }
}

///|
fn valid_fact_range(valid_from : String?, valid_to : String?) -> Bool {
  let start = match valid_from {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  let end = match valid_to {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  if !start || !end {
    return false
  }
  match valid_from {
    Some(from) =>
      match valid_to {
        Some(to) => from <= to
        None => true
      }
    None => true
  }
}

///|
pub fn Box::put_fact(
  self : Box,
  subject : String,
  predicate : String,
  object : String,
  valid_from? : String,
  valid_to? : String,
  source? : String,
  confidence? : Double,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  if object.is_blank() {
    return Err(EmptyObject)
  }
  let from = match valid_from {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  let to = match valid_to {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  match from {
    Some(start) =>
      match to {
        Some(end) => if start > end { return Err(InvalidDate) }
        None => ()
      }
    None => ()
  }
  let effective_source = match source {
    Some(value) => if value.is_blank() { self.agent_id } else { value }
    None => self.agent_id
  }
  let confidence_value = match confidence {
    Some(value) =>
      if !valid_confidence(Some(value)) {
        return Err(InvalidConfidence)
      } else {
        Some(value)
      }
    None => None
  }
  Ok(
    self.append(
      FactSet(
        subject,
        predicate,
        object,
        from,
        to,
        Some(effective_source),
        confidence_value,
      ),
    ),
  )
}

///|
pub fn Box::now(self : Box) -> String {
  self.now
}

///|
pub fn Box::set_now(self : Box, date : String) -> Result[Unit, LoomError] {
  if !valid_date(date) {
    return Err(InvalidDate)
  }
  self.now = date
  Ok(())
}

///|
pub fn Box::retract_fact(
  self : Box,
  subject : String,
  predicate : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  Ok(self.append(FactRetracted(subject, predicate)))
}

///|
pub fn Box::add_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyAdded(task_id, dependency)))
}

///|
pub fn Box::remove_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyRemoved(task_id, dependency)))
}

///|
pub fn Box::dependencies(self : Box) -> Array[String] {
  let result = Array::from_iter(self.dependencies.keys())
  result.sort_by(fn(a, b) { a.compare(b) })
  result
}

///|
pub fn Box::set_task(
  self : Box,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if value.is_blank() {
    return Err(EmptyValue)
  }
  Ok(self.append(TaskFieldSet(task_id, field, value)))
}

///|
pub fn Box::add_decision(
  self : Box,
  question : String,
  choice : String,
  rationale : String,
  supersedes? : String,
  depends_on? : Array[String],
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if question.is_blank() {
    return Err(EmptyQuestion)
  }
  if choice.is_blank() {
    return Err(EmptyChoice)
  }
  let dependencies : Array[String] = depends_on.unwrap_or([])
  for dependency in dependencies {
    if dependency.is_blank() {
      return Err(EmptyDependency)
    }
  }
  let next_clock = self.clock + 1
  let id = "decision:d" + next_clock.to_string()
  for dependency in dependencies {
    if decision_would_cycle(self, id, dependency) {
      return Err(DecisionCycle)
    }
  }
  let decision = self.append(
    DecisionAdded(id, question, choice, rationale, supersedes),
  )
  for dependency in dependencies {
    let _ = self.append(DecisionDepends(id, dependency))
  }
  Ok(decision)
}

///|
pub fn Box::link_decision(
  self : Box,
  decision_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if !self.decisions.contains(decision_id) {
    return Err(DecisionNotFound)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  if decision_would_cycle(self, decision_id, dependency) {
    return Err(DecisionCycle)
  }
  Ok(self.append(DecisionDepends(decision_id, dependency)))
}

///|
fn normalized_output_ref(output_ref : String?) -> String? {
  match output_ref {
    Some(value) => if value.is_blank() { None } else { Some(value) }
    None => None
  }
}

///|
pub fn Box::add_observation(
  self : Box,
  tool : String,
  status : String,
  summary : String,
  task_id? : String,
  output_ref? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let task = task_id.unwrap_or(self.task_id)
  if task != self.task_id {
    return Err(TaskMismatch)
  }
  if tool.is_blank() {
    return Err(EmptyTool)
  }
  if status.is_blank() {
    return Err(EmptyStatus)
  }
  if summary.is_blank() {
    return Err(EmptySummary)
  }
  let next_clock = self.clock + 1
  let id = "o" + next_clock.to_string()
  Ok(
    self.append(
      ObservationAdded(
        id,
        tool,
        status,
        summary,
        task,
        normalized_output_ref(output_ref),
      ),
    ),
  )
}

///|
pub fn Box::add_observations(
  self : Box,
  observations : Array[ObservationInput],
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  for observation in observations {
    if observation.tool.is_blank() {
      return Err(EmptyTool)
    }
    if observation.status.is_blank() {
      return Err(EmptyStatus)
    }
    if observation.summary.is_blank() {
      return Err(EmptySummary)
    }
    let task = observation.task_ref.unwrap_or(self.task_id)
    if task != self.task_id {
      return Err(TaskMismatch)
    }
  }
  let events : Array[Event] = []
  for observation in observations {
    let task = observation.task_ref.unwrap_or(self.task_id)
    let next_clock = self.clock + 1
    let id = "o" + next_clock.to_string()
    events.push(
      self.append(
        ObservationAdded(
          id,
          observation.tool,
          observation.status,
          observation.summary,
          task,
          normalized_output_ref(observation.output_ref),
        ),
      ),
    )
  }
  Ok(events)
}

///|
fn Box::artifact_by_hash(self : Box, content_hash : String) -> ArtifactState? {
  for id in self.artifact_ids {
    match self.artifacts.get(id) {
      Some(value) =>
        if value.content_hash == content_hash {
          return Some(value)
        }
      None => ()
    }
  }
  None
}

///|
pub fn Box::add_artifact(
  self : Box,
  name : String,
  uri : String,
  content_hash : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if name.is_blank() {
    return Err(EmptyArtifactName)
  }
  if uri.is_blank() {
    return Err(EmptyArtifactUri)
  }
  if content_hash.is_blank() {
    return Err(EmptyContentHash)
  }
  let next_clock = self.clock + 1
  let id = "artifact:a" + next_clock.to_string()
  Ok(self.append(ArtifactAdded(id, name, uri, content_hash)))
}

///|
pub fn Box::set_policy(
  self : Box,
  key : String,
  value : String,
  enabled : Bool,
  scope? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let effective_scope = scope.unwrap_or("box")
  if effective_scope.is_blank() {
    return Err(EmptyPolicyScope)
  }
  if key.is_blank() {
    return Err(EmptyPolicyKey)
  }
  if value.is_blank() {
    return Err(EmptyPolicyValue)
  }
  Ok(self.append(PolicySet(effective_scope, key, value, enabled)))
}

///|
pub fn Box::disable_policy(
  self : Box,
  key : String,
  value : String,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  self.set_policy(key, value, false, scope=effective_scope)
}

///|
fn valid_event(event : Event) -> Bool {
  let kind_valid = match event.kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) =>
      !subject.is_blank() &&
      !predicate.is_blank() &&
      !object.is_blank() &&
      valid_fact_range(valid_from, valid_to) &&
      (match source {
        Some(value) => !value.is_blank()
        None => true
      }) &&
      valid_confidence(confidence)
    FactRetracted(subject, predicate) =>
      !subject.is_blank() && !predicate.is_blank()
    DependencyAdded(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DependencyRemoved(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DecisionDepends(decision_id, dependency) =>
      !decision_id.is_blank() && !dependency.is_blank()
    ArtifactAdded(id, name, uri, content_hash) =>
      !id.is_blank() &&
      !name.is_blank() &&
      !uri.is_blank() &&
      !content_hash.is_blank()
    PolicySet(scope, key, value, _) =>
      !scope.is_blank() && !key.is_blank() && !value.is_blank()
    MergeStrategySet(field, strategy) =>
      !field.is_blank() && !strategy.is_blank()
    SecuritySet(category, target, _, value) =>
      (
        category == "permission" ||
        category == "visibility" ||
        category == "sensitive" ||
        category == "seal"
      ) &&
      (category == "seal" || (!target.is_blank() && !value.is_blank()))
    ActionStateSet(
      id,
      key,
      description,
      priority,
      _,
      _,
      delay,
      maximum,
      attempts,
      status,
      _,
      _,
    ) =>
      !id.is_blank() &&
      !key.is_blank() &&
      !description.is_blank() &&
      !priority.is_blank() &&
      delay >= 0 &&
      maximum >= 0 &&
      attempts >= 0 &&
      (
        status == "pending" ||
        status == "approved" ||
        status == "done" ||
        status == "failed"
      )
    _ => true
  }
  !event.author.is_blank() &&
  event.clock > 0 &&
  event.id == event.author + "#" + event.clock.to_string() &&
  kind_valid
}

///|
fn Box::merge_events(
  self : Box,
  incoming : Array[Event],
) -> Result[MergeReport, LoomError] {
  for event in incoming {
    if !valid_event(event) {
      return Err(InvalidEvent)
    }
  }
  let known : Map[String, Unit] = Map([])
  for event in self.events {
    known.set(event.id, ())
  }
  let mut added = 0
  let mut duplicates = 0
  for event in incoming {
    if known.contains(event.id) {
      duplicates = duplicates + 1
    } else {
      known.set(event.id, ())
      self.events.push(event)
      added = added + 1
    }
  }
  for event in incoming {
    if event.clock > self.clock {
      self.clock = event.clock
    }
  }
  self.rebuild()
  Ok({ added, duplicates, state_hash: self.state_hash(), })
}

///|
pub fn merge_boxes(a : Box, b : Box) -> Result[MergeReport, LoomError] {
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  if b.base is Some(_) {
    return Err(CompactedSource)
  }
  let merged = a.copy_box()
  let events_to_merge = if a.task_id != b.task_id {
    // 跨 taskId 合并：改写 b 事件里的 task kind 字段归 a
    b.events.map(fn(e) {
      rewrite_event_for_task(e, b.task_id, a.task_id)
    })
  } else {
    b.events
  }
  merged.merge_events(events_to_merge)
}

///|
fn Box::find_event(self : Box, event_id : String) -> Event? {
  for event in self.events {
    if event.id == event_id {
      return Some(event)
    }
  }
  None
}

///|
pub fn rewrite_event_for_task(
  event : Event,
  old_task_id : String,
  new_task_id : String,
) -> Event {
  let kind = match event.kind {
    TaskFieldSet(_, field, value) => TaskFieldSet(new_task_id, field, value)
    ObservationAdded(id, tool, status, summary, _, output_ref) =>
      ObservationAdded(id, tool, status, summary, new_task_id, output_ref)
    DependencyAdded(_, dependency) => DependencyAdded(new_task_id, dependency)
    DependencyRemoved(_, dependency) =>
      DependencyRemoved(new_task_id, dependency)
    PolicySet(scope, key, value, enabled) =>
      PolicySet(
        if scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          scope
        },
        key,
        value,
        enabled,
      )
    _ => event.kind
  }
  // 注意：这里**不改 event.id / author / clock**。
  // fork 的 agent_id 加 task_id 后缀（sdk → sdk-{new_task_id}）天然隔离 counter，
  // 保持了 valid_event 的 id == author#clock 硬约束，import_events_jsonl / rebuild / replay 全兼容。
  { id: event.id, author: event.author, clock: event.clock, kind, }
}

///|
pub fn Box::fork(
  self : Box,
  new_task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if new_task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if new_task_id == self.task_id {
    return Err(TaskMismatch)
  }
  // 默认 agent_id 加 task_id 后缀 —— 这是关键设计：
  // fork 出来的 box agent 不同，各自 edit 产生的 {agent}#{clock} 天然隔离，
  // merge 时不会被 event.id dedup 吞掉（不需要破坏 valid_event 的 id == author#clock 约束）
  let agent = agent_id.unwrap_or(self.agent_id + "-" + new_task_id)
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let forked = new_box(new_task_id, agent)
  forked.template = self.template
  forked.slots = self.slots.copy()
  forked.clock = self.clock
  forked.now = self.now
  forked.base = match self.base {
    Some(base) => Some(base.fork(self.task_id, new_task_id))
    None => None
  }
  let copied : Array[Event] = []
  for event in self.events {
    // 只改 kind 里的 task 字段，event.id 不动（保持 {agent}#{clock} 格式，valid_event 不变）
    copied.push(rewrite_event_for_task(event, self.task_id, new_task_id))
  }
  forked.events = copied
  forked.rebuild()
  Ok(forked)
}
