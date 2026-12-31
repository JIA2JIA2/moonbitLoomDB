///|
fn unescape_field(value : String) -> String {
  value
  .replace_all(old="%0D", new="\r")
  .replace_all(old="%0A", new="\n")
  .replace_all(old="%7C", new="|")
  .replace_all(old="%25", new="%")
}

///|
fn split_tokens(line : String) -> Array[String] {
  // 直接迭代 split 结果并复制，省掉 Array::from_iter 的中间 StringView 数组。
  let tokens : Array[String] = []
  for token in line.split("|") {
    tokens.push(token.to_owned())
  }
  tokens
}

///|
fn parse_int(text : String) -> Int32? {
  if text.is_empty() {
    return None
  }
  let zero = '0'.to_int()
  let mut value = 0
  for char in text {
    let digit = char.to_int() - zero
    if digit < 0 || digit > 9 {
      return None
    }
    value = value * 10 + digit
  }
  Some(value)
}

///|
fn parse_confidence_text(text : String) -> Double? {
  let parsed = @json.parse(text) catch { _ => return None }
  match parsed {
    Number(value, ..) =>
      if value.is_finite() && value >= 0.0 && value <= 1.0 {
        Some(value)
      } else {
        None
      }
    _ => None
  }
}

///|
fn decode_kind(tokens : Array[String], offset : Int32) -> EventKind? {
  if tokens.length() <= offset {
    return None
  }
  let tag = tokens[offset]
  if tag == "fact" && tokens.length() >= offset + 4 {
    let valid_from = if tokens.length() >= offset + 6 &&
      !tokens[offset + 4].is_empty() {
      Some(unescape_field(tokens[offset + 4]))
    } else {
      None
    }
    let valid_to = if tokens.length() >= offset + 6 &&
      !tokens[offset + 5].is_empty() {
      Some(unescape_field(tokens[offset + 5]))
    } else {
      None
    }
    let source = if tokens.length() >= offset + 7 &&
      !tokens[offset + 6].is_empty() {
      Some(unescape_field(tokens[offset + 6]))
    } else {
      None
    }
    let confidence = if tokens.length() >= offset + 8 &&
      !tokens[offset + 7].is_empty() {
      match parse_confidence_text(tokens[offset + 7]) {
        Some(value) => Some(value)
        None => return None
      }
    } else {
      None
    }
    Some(
      FactSet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        valid_from,
        valid_to,
        source,
        confidence,
      ),
    )
  } else if tag == "retract" && tokens.length() >= offset + 3 {
    Some(
      FactRetracted(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "dep" && tokens.length() >= offset + 3 {
    Some(
      DependencyAdded(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "undep" && tokens.length() >= offset + 3 {
    Some(
      DependencyRemoved(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "task" && tokens.length() >= offset + 4 {
    Some(
      TaskFieldSet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
      ),
    )
  } else if tag == "decision" && tokens.length() >= offset + 6 {
    let supersedes = if tokens[offset + 5].is_empty() {
      None
    } else {
      Some(unescape_field(tokens[offset + 5]))
    }
    Some(
      DecisionAdded(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
        supersedes,
      ),
    )
  } else if tag == "ddep" && tokens.length() >= offset + 3 {
    Some(
      DecisionDepends(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "obs" && tokens.length() >= offset + 6 {
    let output_ref = if tokens.length() >= offset + 7 &&
      !tokens[offset + 6].is_blank() {
      Some(unescape_field(tokens[offset + 6]))
    } else {
      None
    }
    Some(
      ObservationAdded(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
        unescape_field(tokens[offset + 5]),
        output_ref,
      ),
    )
  } else if tag == "artifact" && tokens.length() >= offset + 5 {
    Some(
      ArtifactAdded(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
      ),
    )
  } else if tag == "policy" && tokens.length() >= offset + 5 {
    Some(
      PolicySet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        tokens[offset + 4] == "1",
      ),
    )
  } else if tag == "action" && tokens.length() >= offset + 13 {
    let delay = match parse_int(tokens[offset + 7]) {
      Some(value) => value
      None => return None
    }
    let maximum = match parse_int(tokens[offset + 8]) {
      Some(value) => value
      None => return None
    }
    let attempts = match parse_int(tokens[offset + 9]) {
      Some(value) => value
      None => return None
    }
    Some(
      ActionStateSet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
        unescape_field(tokens[offset + 5]),
        tokens[offset + 6] == "1",
        delay,
        maximum,
        attempts,
        unescape_field(tokens[offset + 10]),
        unescape_field(tokens[offset + 11]),
        unescape_field(tokens[offset + 12]),
      ),
    )
  } else if tag == "mstrategy" && tokens.length() >= offset + 3 {
    Some(
      MergeStrategySet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "security" && tokens.length() >= offset + 5 {
    Some(
      SecuritySet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
      ),
    )
  } else if tag == "decision-retract" && tokens.length() >= offset + 2 {
    Some(DecisionRetracted(unescape_field(tokens[offset + 1])))
  } else if tag == "obs-retract" && tokens.length() >= offset + 2 {
    Some(ObservationRetracted(unescape_field(tokens[offset + 1])))
  } else if tag == "artifact-retract" && tokens.length() >= offset + 2 {
    Some(ArtifactRetracted(unescape_field(tokens[offset + 1])))
  } else if tag == "task-clear" && tokens.length() >= offset + 3 {
    Some(
      TaskFieldCleared(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
      ),
    )
  } else if tag == "vec" && tokens.length() >= offset + 3 {
    // P2-13：向量事件行（id|浮点逗号串）——Double.to_string 往返（confidence
    // 段先例跨端一致），parse_double 解析失败 → 整行无效
    let vector_id = unescape_field(tokens[offset + 1])
    let comps_text = tokens[offset + 2]
    let components : Array[Double] = []
    let comps = Array::from_iter(comps_text.split(","))
    let mut valid = comps.length() > 0
    for part in comps {
      if part.length() == 0 {
        valid = false
        break
      }
      let parsed = Some(@string.parse_double(part)) catch { _ => None }
      match parsed {
        Some(value) => components.push(value)
        None => {
          valid = false
          break
        }
      }
    }
    if !valid {
      return None
    }
    Some(VectorSet(vector_id, components))
  } else {
    None
  }
}

///|
fn build_box(
  task_id : String,
  template : String?,
  agent_id : String?,
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  let agent = agent_id.unwrap_or("agent:local")
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  if !valid_agent_id(agent) {
    return Err(InvalidAgentId)
  }
  let box = new_box(task_id, agent)
  match template {
    Some(name) =>
      match box.apply_template(name) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    None => ()
  }
  Ok(box)
}

///|
pub fn create_box(
  task_id : String,
  template? : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  build_box(task_id, template, agent_id)
}

///|
pub fn create_templated_box(
  task_id : String,
  template : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  build_box(task_id, Some(template), agent_id)
}

///|
fn Box::export_base_text(self : Box) -> String {
  // C10 冷启动直载：快照总是携带归约态 base 段——import_box 命中 rebuild
  // 快路径免全量 replay（10k 盒 cold 120-170ms → <40ms）。self.base 为
  // None（未 compact 盒）时用当前归约态构造临时 base 导出，与 compact 盒
  // （self.base 已有）同格式；import 侧统一按 base 段直载。旧快照（无 base
  // 段）import 侧保持全量 replay 兼容。base 段 == replay(events) 归约态
  // （确定性），stateHash/canonical 逐字节不变。
  let base : BoxBase = match self.base {
    Some(value) => value
    None => {
      let last_id : String = if self.events.length() > 0 {
        self.events[self.events.length() - 1].id
      } else {
        ""
      }
      {
        // events_dropped = 0：本 base 段是当前归约态的完整快照（非 compact
        // 前缀），events 数组已含全部事件——event_count() = dropped +
        // events.length() 必须等于实际事件数，故 dropped 置 0（compact
        // 前缀 base 的 dropped 来自盘面，语义另立）。
        events_dropped: 0,
        last_event_id: last_id,
        clock: self.clock,
        facts: self.facts,
        tasks: self.tasks,
        decisions: self.decisions,
        decision_ids: self.decision_ids,
        observations: self.observations,
        observation_ids: self.observation_ids,
        artifacts: self.artifacts,
        artifact_ids: self.artifact_ids,
        policies: self.policies,
        actions: self.actions,
        action_ids: self.action_ids,
        merge_strategies: self.merge_strategies,
        permissions: self.permissions,
        field_visibility: self.field_visibility,
        sensitive_fields: self.sensitive_fields,
        integrity_ledger: self.integrity_ledger,
        dependencies: self.dependencies,
        vectors: self.vectors,
      }
    }
  }
  let parts : Array[String] = []
  parts.push(
    "base|" +
    base.events_dropped.to_string() +
    "|" +
    base.clock.to_string() +
    "|" +
    escape_field(base.last_event_id) +
    "\n",
  )
  for key in sorted_keys(base.facts) {
    match base.facts.get(key) {
      Some(value) =>
        parts.push(
          "bfact|" +
          escape_field(key) +
          "|" +
          escape_field(value.object) +
          "|" +
          escape_field(value.event_id) +
          "|" +
          (if value.retracted { "1" } else { "0" }) +
          "|" +
          (match value.valid_from {
            Some(valid) => escape_field(valid)
            None => ""
          }) +
          "|" +
          (match value.valid_to {
            Some(valid) => escape_field(valid)
            None => ""
          }) +
          "|" +
          (match value.source {
            Some(valid) => escape_field(valid)
            None => ""
          }) +
          "|" +
          (match value.confidence {
            Some(score) => score.to_string()
            None => ""
          }) +
          "\n",
        )
      None => ()
    }
  }
  for dependency in sorted_keys(base.dependencies) {
    match base.dependencies.get(dependency) {
      Some(value) =>
        parts.push(
          "bdep|" +
          escape_field(dependency) +
          "|" +
          escape_field(value.event_id) +
          "\n",
        )
      None => ()
    }
  }
  // P2-13：base 段的向量归约态（restore 后 vectors 恢复）
  for vector_id in sorted_keys(base.vectors) {
    match base.vectors.get(vector_id) {
      Some(components) => {
        let comps : Array[String] = []
        for value in components {
          comps.push(value.to_string())
        }
        parts.push(
          "bvec|" + escape_field(vector_id) + "|" + comps.join(",") + "\n",
        )
      }
      None => ()
    }
  }
  for task_id in sorted_keys(base.tasks) {
    match base.tasks.get(task_id) {
      Some(fields) =>
        for field in sorted_keys(fields) {
          match fields.get(field) {
            Some(value) =>
              parts.push(
                "bfield|" +
                escape_field(task_id) +
                "|" +
                escape_field(field) +
                "|" +
                escape_field(value.value) +
                "|" +
                escape_field(value.event_id) +
                "\n",
              )
            None => ()
          }
        }
      None => ()
    }
  }
  for id in base.decision_ids {
    match base.decisions.get(id) {
      Some(value) => {
        let supersedes = match value.supersedes {
          Some(text) => escape_field(text)
          None => ""
        }
        let superseded_by = match value.superseded_by {
          Some(text) => escape_field(text)
          None => ""
        }
        parts.push(
          "bdecision2|" +
          escape_field(id) +
          "|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.question) +
          "|" +
          escape_field(value.choice) +
          "|" +
          escape_field(value.rationale) +
          "|" +
          supersedes +
          "|" +
          superseded_by +
          "\n",
        )
        for dependency in value.depends_on {
          parts.push(
            "bdepend2|" +
            escape_field(id) +
            "|" +
            escape_field(dependency) +
            "\n",
          )
        }
      }
      None => ()
    }
  }
  for id in base.observation_ids {
    match base.observations.get(id) {
      Some(value) => {
        // bobs2 携带内部存储键（事件坐标）+ 逻辑编号，compact base 往返
        // 重放保留事件时才能识别同一条观测，避免重复或编号漂移。
        let mut line = "bobs2|" +
          escape_field(id) +
          "|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.tool) +
          "|" +
          escape_field(value.status) +
          "|" +
          escape_field(value.summary) +
          "|" +
          escape_field(value.task_id)
        match value.output_ref {
          Some(output_ref) => line = line + "|" + escape_field(output_ref)
          None => ()
        }
        parts.push(line + "\n")
      }
      None => ()
    }
  }
  for id in base.artifact_ids {
    match base.artifacts.get(id) {
      Some(value) =>
        parts.push(
          "bartifact2|" +
          escape_field(id) +
          "|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.name) +
          "|" +
          escape_field(value.uri) +
          "|" +
          escape_field(value.content_hash) +
          "\n",
        )
      None => ()
    }
  }
  for storage_key in sorted_keys(base.policies) {
    match base.policies.get(storage_key) {
      Some(value) =>
        parts.push(
          "bpolicy|" +
          escape_field(value.scope) +
          "|" +
          escape_field(value.key) +
          "|" +
          escape_field(value.value) +
          "|" +
          (if value.enabled { "1" } else { "0" }) +
          "\n",
        )
      None => ()
    }
  }
  for id in sorted_keys(base.actions) {
    match base.actions.get(id) {
      Some(value) =>
        parts.push(
          "baction2|" +
          escape_field(id) +
          "|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.key) +
          "|" +
          escape_field(value.description) +
          "|" +
          escape_field(value.priority) +
          "|" +
          escape_field(action_depends_csv(value.depends_on)) +
          "|" +
          (if value.requires_approval { "1" } else { "0" }) +
          "|" +
          value.retry_delay.to_string() +
          "|" +
          value.retry_max.to_string() +
          "|" +
          value.attempts.to_string() +
          "|" +
          escape_field(value.status) +
          "|" +
          escape_field(value.observation_id) +
          "|" +
          escape_field(value.plan_id) +
          "\n",
        )
      None => ()
    }
  }
  for field in sorted_keys(base.merge_strategies) {
    match base.merge_strategies.get(field) {
      Some(value) =>
        parts.push(
          "bmstrategy|" + escape_field(field) + "|" + escape_field(value) + "\n",
        )
      None => ()
    }
  }
  for agent in sorted_keys(base.permissions) {
    match base.permissions.get(agent) {
      Some(value) =>
        parts.push(
          "bsecurity|permission|" +
          escape_field(agent) +
          "||" +
          escape_field(value) +
          "\n",
        )
      None => ()
    }
  }
  for key in sorted_keys(base.field_visibility) {
    let parts_key = Array::from_iter(key.split("\u{1f}"))
    if parts_key.length() == 2 {
      match base.field_visibility.get(key) {
        Some(value) =>
          parts.push(
            "bsecurity|visibility|" +
            escape_field(parts_key[0].to_owned()) +
            "|" +
            escape_field(parts_key[1].to_owned()) +
            "|" +
            (if value { "1" } else { "0" }) +
            "\n",
          )
        None => ()
      }
    }
  }
  for field in sorted_keys(base.sensitive_fields) {
    match base.sensitive_fields.get(field) {
      Some(value) =>
        parts.push(
          "bsecurity|sensitive|" +
          escape_field(field) +
          "||" +
          (if value { "1" } else { "0" }) +
          "\n",
        )
      None => ()
    }
  }
  match base.integrity_ledger {
    Some(ledger) =>
      parts.push("bsecurity|seal|||" + escape_field(ledger) + "\n")
    None => ()
  }
  parts.join("")
}

///|

///|
/// P1 组合 data 的 delta 应用：直接 push + apply_one_event + rebuild 兜底
/// （delta 契约「clock > 基线」在同 clock 并发事件下不成立——P1 修正）。
/// 返回实际应用的事件数（调用方校验静默跳过）。
pub fn Box::apply_delta_events(self : Box, delta : Array[Event]) -> Int32 {
  let before = self.events.length()
  // B1：快照进入批量前的 replayed_clock（= 前缀最大 clock，自洽契约推论），
  // 供 rebuild 纯追加快速路径判定「尾段全部为已 apply 的新事件」。
  self.append_base_clock = self.replayed_clock
  for event in delta {
    self.events.push(event)
    // P2 修复：推进分配时钟。rebuild 只维护 replayed_clock，self.clock
    // （下一事件分配计数器）必须显式恢复到 max(事件 clock)，与
    // apply_events_incremental / merge_events 对齐——否则组合 data reload
    // 后新事件与已有事件撞 clock 撞 id（restore 回归根因）。
    if event.clock > self.clock {
      self.clock = event.clock
    }
    self.apply_one_event(event)
  }
  self.rebuild()
  self.events.length() - before
}

///|
/// P0-e 索引持久化导出：search_index 缓存 + clock/count 一致性锚。
/// 触发惰性构建（首个读查询同款成本），鉴权与 context 同款（读级）。
pub fn Box::export_search_index(
  self : Box,
  agent_id : String,
  task_id : String,
) -> Result[(Int32, Int32, Array[SearchHit]), LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if !self.can_read(agent_id) {
    return Err(PermissionDenied)
  }
  let hits = self.search_index()
  Ok((self.clock, self.event_count(), hits))
}

///|
/// P0-e 索引持久化注入：clock/count 锚与当前事件集一致才接受
/// （不一致说明盘面已演进，调用方应忽略并走惰性重建）。
/// 注入后 state_hash/派生状态不受影响（索引不影响归约结果）。
pub fn Box::import_search_index(
  self : Box,
  clock : Int32,
  count : Int32,
  hits : Array[SearchHit],
) -> Bool {
  // 锚 = 事件集（clock + 事件数）；hits 是实体粒度（一条 fact 键一条
  // hit，同键 LWW 合并后数量远小于事件数），与 count 不可比。
  if clock != self.clock || count != self.event_count() {
    return false
  }
  profile_stage("index.import", fn() {
    self.search_index_cache = Some(hits)
    self.search_index_id_index = Map([])
    for index in 0..<hits.length() {
      let hit = hits[index]
      self.search_index_id_index.set(hit.kind + ":" + hit.id, index)
    }
  })
  true
}

///|
pub fn Box::export_text(self : Box) -> String {
  let ordered = sorted_events(self.events)
  // 性能（perf：写路径专项优化）：原实现逐事件 "event|" + encode_event(...)
  // + "\n" 三段字符串拼接（每次拷贝整个前缀，O(len²)），快照又是全量 O(n)
  // 序列化且按节流周期反复发生。改为片段数组 + 一次 join。
  let parts : Array[String] = []
  parts.push("LOOMDB1\n")
  parts.push("task|")
  parts.push(escape_field(self.task_id))
  parts.push("\n")
  match self.template {
    Some(name) => {
      parts.push("template|")
      parts.push(escape_field(name))
      parts.push("\n")
    }
    None => ()
  }
  // P0-c 快照时钟头：SDK 断电一致性检测用（events.jsonl 尾行 clock 与此
  // 对比，落后则回退 events 直载）。import 对旧快照（无此行）兼容。
  parts.push("clock|")
  parts.push(self.clock.to_string())
  parts.push("\n")
  // P1 计数锚：clock 数值无法区分「同 clock 不同 author」的并发事件
  // （executor#2 与 planner#2 同 clock=2）——快照直载按 clock 判同步
  // 会丢同 clock 的事件。事件计数严格单调（每事件 +1）作第二锚。
  parts.push("count|")
  parts.push(self.stored_event_count().to_string())
  parts.push("\n")
  parts.push(self.export_base_text())
  for event in ordered {
    parts.push("event|")
    parts.push(event.clock.to_string())
    parts.push("|")
    parts.push(escape_field(event.author))
    parts.push("|")
    parts.push(escape_field(event.id))
    parts.push("|")
    push_event_kind(parts, event.kind)
    parts.push("\n")
  }
  parts.join("")
}

///|
pub fn Box::snapshot(self : Box) -> String {
  self.export_text()
}

///|
/// 是否存在 compact 基座。有基座时快照含不可由事件复原的归约状态，
/// 必须持久化 snapshot；无基座时 snapshot 与完整事件等价，可省略以省传输。
pub fn Box::has_base(self : Box) -> Bool {
  self.base is Some(_)
}

///|
pub fn import_box(
  data : String,
  agent_id : String,
  rebuild? : Bool,
  warm? : Bool,
) -> Result[Box, LoomError] {
  if agent_id.is_blank() {
    return Err(EmptyAgentId)
  }
  if !valid_agent_id(agent_id) {
    return Err(InvalidAgentId)
  }
  let lines = Array::from_iter(data.split("\n"))
  if lines.length() < 2 {
    return Err(ImportFailed)
  }
  if lines[0].to_owned() != "LOOMDB1" {
    return Err(ImportFailed)
  }
  let header = split_tokens(lines[1].to_owned())
  if header.length() != 2 || header[0] != "task" {
    return Err(ImportFailed)
  }
  let task_id = unescape_field(header[1])
  if task_id.is_blank() {
    return Err(ImportFailed)
  }
  let mut start = 2
  let mut template : String? = None
  if start < lines.length() {
    let candidate = split_tokens(lines[start].to_owned())
    if candidate.length() == 2 && candidate[0] == "template" {
      template = Some(unescape_field(candidate[1]))
      start = start + 1
    }
  }
  // P0-c 快照时钟头（可选行，旧快照无此行）：仅校验与事件 max_clock 一致
  // 性时使用；当前解析容忍缺失，不做硬校验（base/compact 的 clock 语义
  // 另行处理）。
  let mut snapshot_clock : Int32 = 0
  if start < lines.length() {
    let candidate = split_tokens(lines[start].to_owned())
    if candidate.length() == 2 && candidate[0] == "clock" {
      match parse_int(candidate[1]) {
        Some(value) => {
          snapshot_clock = value
          start = start + 1
        }
        None => ()
      }
    }
  }
  let mut snapshot_count : Int32 = 0
  if start < lines.length() {
    let candidate = split_tokens(lines[start].to_owned())
    if candidate.length() == 2 && candidate[0] == "count" {
      match parse_int(candidate[1]) {
        Some(value) => {
          snapshot_count = value
          start = start + 1
        }
        None => ()
      }
    }
  }
  ignore(snapshot_clock)
  ignore(snapshot_count)
  let events : Array[Event] = []
  let mut max_clock = 0
  let mut base_state : BoxBase? = None
  let seen_ids : Map[String, Unit] = Map([])
  for index in start..<lines.length() {
    let line = lines[index].to_owned()
    if line.is_blank() {
      continue
    }
    let tokens = split_tokens(line)
    if tokens.length() < 1 {
      return Err(ImportFailed)
    }
    if tokens[0] == "event" {
      if tokens.length() < 5 {
        return Err(ImportFailed)
      }
      let clock = match parse_int(tokens[1]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let author = unescape_field(tokens[2])
      let id = unescape_field(tokens[3])
      let kind = match decode_kind(tokens, 4) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let event : Event = { id, author, clock, kind, schema_version: 1, }
      if !valid_event(event) {
        return Err(InvalidEvent)
      }
      if seen_ids.contains(id) {
        return Err(ImportFailed)
      }
      seen_ids.set(id, ())
      events.push(event)
      if clock > max_clock {
        max_clock = clock
      }
    } else if tokens[0] == "base" {
      if base_state is Some(_) || tokens.length() != 4 {
        return Err(ImportFailed)
      }
      let dropped = match parse_int(tokens[1]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let clock = match parse_int(tokens[2]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      base_state = Some({
        events_dropped: dropped,
        last_event_id: unescape_field(tokens[3]),
        clock,
        vectors: Map([]),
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
      })
    } else if tokens[0] == "bfact" {
      if tokens.length() != 4 &&
        tokens.length() != 5 &&
        tokens.length() != 7 &&
        tokens.length() != 8 &&
        tokens.length() != 9 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let retracted = if tokens.length() >= 5 {
        if tokens[4] == "1" {
          true
        } else if tokens[4] == "0" {
          false
        } else {
          return Err(ImportFailed)
        }
      } else {
        false
      }
      let valid_from = if tokens.length() >= 7 && !tokens[5].is_empty() {
        Some(unescape_field(tokens[5]))
      } else {
        None
      }
      let valid_to = if tokens.length() >= 7 && !tokens[6].is_empty() {
        Some(unescape_field(tokens[6]))
      } else {
        None
      }
      let source = if tokens.length() >= 8 && !tokens[7].is_empty() {
        Some(unescape_field(tokens[7]))
      } else {
        None
      }
      let confidence = if tokens.length() == 9 && !tokens[8].is_empty() {
        match parse_confidence_text(tokens[8]) {
          Some(value) => Some(value)
          None => return Err(ImportFailed)
        }
      } else {
        None
      }
      base.facts.set(unescape_field(tokens[1]), {
        object: unescape_field(tokens[2]),
        event_id: unescape_field(tokens[3]),
        retracted,
        valid_from,
        valid_to,
        source,
        confidence,
      })
    } else if tokens[0] == "bdep" {
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      base.dependencies.set(unescape_field(tokens[1]), {
        event_id: unescape_field(tokens[2]),
      })
    } else if tokens[0] == "bfield" {
      if tokens.length() != 5 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let task_id = unescape_field(tokens[1])
      let field = unescape_field(tokens[2])
      let fields = base.tasks.get_or_init(task_id, fn() {
        let inner : Map[String, FieldState] = Map([])
        inner
      })
      fields.set(field, {
        value: unescape_field(tokens[3]),
        event_id: unescape_field(tokens[4]),
      })
    } else if tokens[0] == "bdecision2" {
      if tokens.length() != 8 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let storage_key = unescape_field(tokens[1])
      if base.decisions.contains(storage_key) {
        return Err(ImportFailed)
      }
      let supersedes = if tokens[6].is_empty() {
        None
      } else {
        Some(unescape_field(tokens[6]))
      }
      let superseded_by = if tokens[7].is_empty() {
        None
      } else {
        Some(unescape_field(tokens[7]))
      }
      base.decisions.set(storage_key, {
        id: unescape_field(tokens[2]),
        question: unescape_field(tokens[3]),
        choice: unescape_field(tokens[4]),
        rationale: unescape_field(tokens[5]),
        supersedes,
        superseded_by,
        depends_on: [],
      })
      base.decision_ids.push(storage_key)
    } else if tokens[0] == "bdepend2" {
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let storage_key = unescape_field(tokens[1])
      let dependency = unescape_field(tokens[2])
      let decision = match base.decisions.get(storage_key) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      if !decision.depends_on.contains(dependency) {
        decision.depends_on.push(dependency)
      }
    } else if tokens[0] == "bdecision" {
      if tokens.length() != 7 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let id = unescape_field(tokens[1])
      if base.decisions.contains(id) {
        return Err(ImportFailed)
      }
      let supersedes = if tokens[5].is_empty() {
        None
      } else {
        Some(unescape_field(tokens[5]))
      }
      let superseded_by = if tokens[6].is_empty() {
        None
      } else {
        Some(unescape_field(tokens[6]))
      }
      base.decisions.set(id, {
        id,
        question: unescape_field(tokens[2]),
        choice: unescape_field(tokens[3]),
        rationale: unescape_field(tokens[4]),
        supersedes,
        superseded_by,
        depends_on: [],
      })
      base.decision_ids.push(id)
    } else if tokens[0] == "bdepend" {
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let decision_id = unescape_field(tokens[1])
      let dependency = unescape_field(tokens[2])
      let decision = match base.decisions.get(decision_id) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      if !decision.depends_on.contains(dependency) {
        decision.depends_on.push(dependency)
      }
    } else if tokens[0] == "bvec" {
      // P2-13：base 段的向量归约态（id|浮点逗号串）
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let vector_id = unescape_field(tokens[1])
      let comps_text = tokens[2]
      let components : Array[Double] = []
      let comps = Array::from_iter(comps_text.split(","))
      let mut valid = comps.length() > 0
      for part in comps {
        if part.length() == 0 {
          valid = false
          break
        }
        let parsed = Some(@string.parse_double(part)) catch { _ => None }
        match parsed {
          Some(value) => components.push(value)
          None => {
            valid = false
            break
          }
        }
      }
      if !valid {
        return Err(ImportFailed)
      }
      base.vectors.set(vector_id, components)
    } else if tokens[0] == "bobs2" {
      if tokens.length() < 7 || tokens.length() > 8 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let storage_key = unescape_field(tokens[1])
      if base.observations.contains(storage_key) {
        return Err(ImportFailed)
      }
      let output_ref = if tokens.length() == 8 && !tokens[7].is_blank() {
        Some(unescape_field(tokens[7]))
      } else {
        None
      }
      base.observations.set(storage_key, {
        id: unescape_field(tokens[2]),
        tool: unescape_field(tokens[3]),
        status: unescape_field(tokens[4]),
        summary: unescape_field(tokens[5]),
        task_id: unescape_field(tokens[6]),
        output_ref,
      })
      base.observation_ids.push(storage_key)
    } else if tokens[0] == "bobs" {
      if tokens.length() < 6 || tokens.length() > 7 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let id = unescape_field(tokens[1])
      if base.observations.contains(id) {
        return Err(ImportFailed)
      }
      let output_ref = if tokens.length() == 7 && !tokens[6].is_blank() {
        Some(unescape_field(tokens[6]))
      } else {
        None
      }
      base.observations.set(id, {
        id,
        tool: unescape_field(tokens[2]),
        status: unescape_field(tokens[3]),
        summary: unescape_field(tokens[4]),
        task_id: unescape_field(tokens[5]),
        output_ref,
      })
      base.observation_ids.push(id)
    } else if tokens[0] == "bartifact2" {
      if tokens.length() != 6 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let storage_key = unescape_field(tokens[1])
      if base.artifacts.contains(storage_key) {
        return Err(ImportFailed)
      }
      base.artifacts.set(storage_key, {
        id: unescape_field(tokens[2]),
        name: unescape_field(tokens[3]),
        uri: unescape_field(tokens[4]),
        content_hash: unescape_field(tokens[5]),
      })
      base.artifact_ids.push(storage_key)
    } else if tokens[0] == "bartifact" {
      if tokens.length() != 5 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let id = unescape_field(tokens[1])
      if base.artifacts.contains(id) {
        return Err(ImportFailed)
      }
      base.artifacts.set(id, {
        id,
        name: unescape_field(tokens[2]),
        uri: unescape_field(tokens[3]),
        content_hash: unescape_field(tokens[4]),
      })
      base.artifact_ids.push(id)
    } else if tokens[0] == "bpolicy" {
      if tokens.length() != 5 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let scope = unescape_field(tokens[1])
      let key = unescape_field(tokens[2])
      let storage_key = policy_storage_key(scope, key)
      if base.policies.contains(storage_key) {
        return Err(ImportFailed)
      }
      base.policies.set(storage_key, {
        scope,
        key,
        value: unescape_field(tokens[3]),
        enabled: tokens[4] == "1",
      })
    } else if tokens[0] == "baction2" {
      if tokens.length() != 14 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let storage_key = unescape_field(tokens[1])
      if base.actions.contains(storage_key) {
        return Err(ImportFailed)
      }
      let delay = match parse_int(tokens[8]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let maximum = match parse_int(tokens[9]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let attempts = match parse_int(tokens[10]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      base.actions.set(storage_key, {
        id: unescape_field(tokens[2]),
        key: unescape_field(tokens[3]),
        description: unescape_field(tokens[4]),
        priority: unescape_field(tokens[5]),
        depends_on: action_depends(unescape_field(tokens[6])),
        requires_approval: tokens[7] == "1",
        retry_delay: delay,
        retry_max: maximum,
        attempts,
        status: unescape_field(tokens[11]),
        observation_id: unescape_field(tokens[12]),
        plan_id: unescape_field(tokens[13]),
      })
      base.action_ids.push(storage_key)
    } else if tokens[0] == "baction" {
      if tokens.length() != 13 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let id = unescape_field(tokens[1])
      if base.actions.contains(id) {
        return Err(ImportFailed)
      }
      let delay = match parse_int(tokens[7]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let maximum = match parse_int(tokens[8]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let attempts = match parse_int(tokens[9]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      base.actions.set(id, {
        id,
        key: unescape_field(tokens[2]),
        description: unescape_field(tokens[3]),
        priority: unescape_field(tokens[4]),
        depends_on: action_depends(unescape_field(tokens[5])),
        requires_approval: tokens[6] == "1",
        retry_delay: delay,
        retry_max: maximum,
        attempts,
        status: unescape_field(tokens[10]),
        observation_id: unescape_field(tokens[11]),
        plan_id: unescape_field(tokens[12]),
      })
      base.action_ids.push(id)
    } else if tokens[0] == "bmstrategy" {
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let field = unescape_field(tokens[1])
      if base.merge_strategies.contains(field) {
        return Err(ImportFailed)
      }
      base.merge_strategies.set(field, unescape_field(tokens[2]))
    } else if tokens[0] == "bsecurity" {
      if tokens.length() != 5 {
        return Err(ImportFailed)
      }
      let base = match base_state {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let category = unescape_field(tokens[1])
      let target = unescape_field(tokens[2])
      let detail = unescape_field(tokens[3])
      let value = unescape_field(tokens[4])
      if category == "permission" {
        base.permissions.set(target, value)
      } else if category == "visibility" {
        base.field_visibility.set(target + "\u{1f}" + detail, value == "1")
      } else if category == "sensitive" {
        base.sensitive_fields.set(target, value == "1")
      } else if category == "seal" {
        base.integrity_ledger = Some(value)
      } else {
        return Err(ImportFailed)
      }
    } else {
      return Err(ImportFailed)
    }
  }
  let box = new_box(task_id, agent_id)
  match template {
    Some(name) =>
      match box.apply_template(name) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    None => ()
  }
  box.events = events
  // base 段归约态复制与 replayed 标记必须在 events 赋值之后——rebuild
  // 快路径判定 replayed_count == events.length()，且全量路径 replay
  // 依赖 self.events 就绪。
  match base_state {
    Some(base) => {
      if base.events_dropped > 0 {
        box.base = Some(base)
        if base.clock > max_clock {
          max_clock = base.clock
        }
        box.apply_base_state()
      } else {
        // C10 快照直载：完整归约快照（events_dropped==0）——临时设
        // box.base 使 apply_base_state 复制归约态到派生状态，复制后
        // 立即清 None。不保留 base 的原因：merge_events 对 base=Some
        // 报 CompactedSource（box.mbt:4228），完整快照不应被当作
        // compacted 源；rebuild 快路径只需派生状态已填充，不依赖
        // self.base 保留。replayed_clock = base.clock 标记使 rebuild
        // 命中 snapshot_direct 路径免全量 replay。
        box.base = Some(base)
        box.apply_base_state()
        box.base = None
        box.replayed_clock = base.clock
      }
    }
    None => ()
  }
  box.clock = max_clock
  // merge 场景只需 b 的事件与元信息，无需构建派生状态；rebuild=false
  // （merge 中转盒）不复制 base/不标记 replayed——其派生状态不被消费，
  // 标记会污染 merge 快速路径判定。rebuild=true 路径：apply_base_state +
  // 标记（仅完整归约快照 events_dropped==0）→ rebuild 快路径命中免全量
  // replay；compact 前缀 base（events_dropped>0）走全量路径 replay 全部
  // 事件（前缀事件需在 base 之上重放维护派生索引，与改动前一致）。
  // 旧快照无 base 段保持全量 replay。state_hash 契约不变：base 归约态
  // == replay(events)。
  if rebuild.unwrap_or(true) {
    box.rebuild()
    // C10：冷启动索引预热——反序列化收尾顺带内存构建全部读路径索引，
    // 消除首查惰性抖动（10k 盒首查 search 36ms / context 41ms /
    // timeline 33ms → 缓存命中 ~3ms）。一次性语义调用；rebuild=false
    // （merge 中转盒）与增量 append 路径不 warm（后者 upsert 细粒度
    // 维护，且 patch 惰性重建兜底）。ivf_index（C5 向量）保持惰性：
    // k-means 构建成本与向量数相关且近似检索为 opt-in，默认冷启动
    // 场景多数无向量。
    if warm.unwrap_or(true) {
      box.warm_derived_indexes()
    }
  }
  Ok(box)
}

///|
/// C10 冷启动派生索引预热：依次触发 event_index（事件序 + 位置）、
/// search_index + id_index（实体命中集）、倒排（gram/kind/field）、
/// fact_range（P2-11 范围条目）的惰性构建——全部内存内构建（P0-e 的
/// JSON 通道注入实测负优化：load_search_index 453ms > 惰性重建总和
/// ~110ms，SDK 侧已移除该通道；op 保留向后兼容）。
fn Box::warm_derived_indexes(self : Box) -> Unit {
  profile_stage("index.warm", fn() {
    ignore(self.build_event_index())
    ignore(self.search_index())
    ignore(self.inverted_index())
    ignore(self.fact_range_index())
  })
}

///|
pub fn restore_snapshot(
  data : String,
  agent_id : String,
) -> Result[Box, LoomError] {
  import_box(data, agent_id)
}

///|

///|
/// merge 到 a 并返回合并后的盒与 MergeReport（含 new_events：other 侧有
/// 而主盒无的事件本体，协议 v4 merge 增量响应用）。merge_to_box 的薄壳。
pub fn merge_to_box_with_report(
  a : Box,
  b : Box,
) -> Result[(Box, MergeReport), LoomError] {
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  if !a.can_write(a.agent_id) {
    return Err(PermissionDenied)
  }
  if a.base is Some(_) {
    return Err(CompactedSource)
  }
  if b.base is Some(_) {
    return Err(CompactedSource)
  }
  let events_to_merge = if a.task_id != b.task_id {
    b.events.map(fn(e) {
      // 只改 kind 里的 task 字段，event.id 不动
      // fork 后 b 的 agent = {原agent}-{b.task_id}，a 的 agent 不同，id 天然隔离
      // 所以不需要改 id（改 id 会破坏 valid_event 的 id == author#clock 约束）
      rewrite_event_for_task(e, b.task_id, a.task_id)
    })
  } else {
    b.events
  }
  // B2：后缀判定（与 merge_events 内部同输入同口径）——纯新增形态
  // deep 拷贝派生状态走增量免 rebuild，否则现状全量路径。
  let deep = merge_suffix_eligible(a.events, events_to_merge)
  let merged = a.copy_box_for_merge(deep~)
  match merged.merge_events(events_to_merge) {
    Ok(report) => Ok((merged, report))
    Err(error) => Err(error)
  }
}

///|
pub fn merge_to_box(a : Box, b : Box) -> Result[Box, LoomError] {
  match merge_to_box_with_report(a, b) {
    Ok((merged, _report)) => Ok(merged)
    Err(error) => Err(error)
  }
}

///|
pub fn Box::at_event(self : Box, event_id : String) -> Result[Box, LoomError] {
  let ordered = sorted_events(self.events)
  let subset : Array[Event] = []
  let mut found = false
  for event in ordered {
    subset.push(event)
    if event.id == event_id {
      found = true
      break
    }
  }
  if !found {
    return Err(UnknownEvent)
  }
  let box = new_box(self.task_id, self.agent_id)
  box.template = self.template
  box.slots = self.slots.copy()
  box.base = match self.base {
    Some(base) => Some(base.copy())
    None => None
  }
  box.now = self.now
  box.events = subset
  box.clock = subset[subset.length() - 1].clock
  box.rebuild()
  Ok(box)
}

///|
/// P2-13：向量写入（VectorSet 事件——events.jsonl 落盘 + bundle 跨端同步）。
/// 向量为独立命名实体（id → 浮点分量），盒内维度不必一致（检索时按维度校验）。
pub fn Box::set_vector(
  self : Box,
  vector_id : String,
  components : Array[Double],
) -> Result[Event, LoomError] {
  if vector_id.is_blank() {
    return Err(EmptyField)
  }
  if components.length() == 0 {
    return Err(InvalidVector)
  }
  Ok(self.append(VectorSet(vector_id, components)))
}

///|
/// C5 IVF 索引缓存：惰性构建（id 升序 entries——Map 迭代序无关化，
/// k-means 确定性前提）；VectorSet 写时失效 / invalidate 清空后此处重建。
fn Box::ivf_index(self : Box) -> IvfIndex {
  match self.ivf_index_cache {
    Some(index) => index
    None => {
      let ids : Array[String] = []
      for kv in self.vectors {
        ids.push(kv.0)
      }
      ids.sort_by(fn(a, b) { a.compare(b) })
      let entries : Array[(String, Array[Double])] = []
      for vid in ids {
        match self.vectors.get(vid) {
          Some(vec) => entries.push((vid, vec))
          None => ()
        }
      }
      let index = build_ivf_index(
        entries,
        ivf_cluster_count(entries.length()),
        8,
      )
      self.ivf_index_cache = Some(index)
      index
    }
  }
}

///|
/// P2-13：盒内向量检索（self.vectors → VectorEntry → 复用纯函数精确
/// top-k——确定性 tie-break score 降序+id 序）。向量持久化落地后本方法
/// 为默认入口；宿主传参形态（search_by_vector）保留纯函数兼容。
/// C5：nprobe 可选参数启用 IVF 近似检索（opt-in——默认精确路径与既有
/// 行为完全一致）；nprobe ≥ 簇数时覆盖全部簇退化为精确解。近似模式语义
/// 边界：维度校验对质心进行（免 O(N) 全量遍历），簇内成员维度不符防御
/// 性跳过；确定性由 k-means 全路径无随机源保证（同向量同数据 → 同结果）。
pub fn Box::search_vectors(
  self : Box,
  query : Array[Double],
  limit? : Int32,
  nprobe? : Int32,
) -> Result[Array[VectorHit], LoomError] {
  if query.length() == 0 {
    return Err(InvalidVector)
  }
  match limit {
    Some(value) => if value <= 0 { return Err(InvalidVector) }
    None => ()
  }
  match nprobe {
    Some(value) => if value < 1 { return Err(InvalidVector) }
    None => ()
  }
  let vectors : Array[VectorEntry] = []
  for kv in self.vectors {
    vectors.push({ id: kv.0, vector: kv.1, })
  }
  match nprobe {
    None => search_by_vector(query, vectors, limit?)
    Some(np) => {
      if vectors.is_empty() {
        return Ok([])
      }
      // 近似模式维度校验：对质心进行（索引构建自向量集，质心维度 = 集内
      // 向量维度）；免 O(N) 全量遍历——与「检索耗时与规模解耦」一致
      let index = self.ivf_index()
      if index.centroids.length() > 0 &&
        index.centroids[0].length() != query.length() {
        return Err(InvalidVector)
      }
      let lookup : (String) -> Array[Double]? = fn(vid) {
        self.vectors.get(vid)
      }
      let capacity = match limit {
        Some(value) => value
        None => vectors.length()
      }
      Ok(ivf_search(index, lookup, query, capacity, np))
    }
  }
}
