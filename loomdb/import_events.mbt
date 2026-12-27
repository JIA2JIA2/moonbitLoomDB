///|
fn parse_json_object(line : StringView) -> Map[String, @json.Json]? {
  let text = line.trim()
  if text.is_empty() {
    return None
  }
  let parsed = @json.parse(text) catch { _ => return None }
  guard parsed is Object(fields) else { return None }
  Some(fields)
}

///|
fn text_field(fields : Map[String, @json.Json], key : String) -> String? {
  match fields.get(key) {
    Some(String(value)) if !value.is_empty() => Some(value)
    _ => None
  }
}

///|
fn clock_field(fields : Map[String, @json.Json]) -> Int32? {
  match fields.get("clock") {
    Some(Number(value, ..)) =>
      if value > 0.0 &&
        value <= 2147483647.0 &&
        value == value.to_int().to_double() {
        Some(value.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
fn int_field(fields : Map[String, @json.Json], key : String) -> Int32? {
  match fields.get(key) {
    Some(Number(value, ..)) =>
      if value >= 0.0 &&
        value <= 2147483647.0 &&
        value == value.to_int().to_double() {
        Some(value.to_int())
      } else {
        None
      }
    _ => None
  }
}

///|
fn bool_field(fields : Map[String, @json.Json], key : String) -> Bool? {
  match fields.get(key) {
    Some(True) => Some(true)
    Some(False) => Some(false)
    _ => None
  }
}

///|
/// D2 WAL 语义：事件流解码容忍**尾部截断**——断电撕裂只会发生在追加写
/// 的文件尾：最后一行解析失败（ImportFailed）且原始数据不以换行结尾
/// （写入中断特征）→ 跳过尾部半行（截断在 JSON 闭合前必解析失败；闭合
/// 后截断的行完整合法正常解析）；中间行损坏仍硬失败（数据损坏不得静默
/// 跳过）。语义性错误（InvalidEvent 等）即使位于尾部也不容忍——那是
/// 数据损坏而非撕裂。
pub fn decode_events_jsonl(data : String) -> Result[Array[Event], LoomError] {
  let events : Array[Event] = []
  let lines = Array::from_iter(data.split("\n"))
  let last = lines.length() - 1
  let ends_with_newline = data.length() > 0 &&
    data.get(data.length() - 1) == Some(10)
  for index in 0..<lines.length() {
    let line = lines[index].trim().to_owned()
    if line.is_empty() {
      continue
    }
    let event = match decode_event_jsonl(line) {
      Ok(value) => value
      Err(error) => {
        if index == last &&
          !ends_with_newline &&
          error.code() == "E_IMPORT_FAILED" &&
          // 撕裂特征二次确认：JSON 本身不可解析（半行）——完整 JSON 的
          // 语义校验错误（字段缺失/事件非法等）即使位于尾部也硬失败
          parse_json_object(line) is None {
          break // 尾部半行（断电撕裂）——跳过，保留完整前缀
        }
        return Err(error)
      }
    }
    events.push(event)
  }
  Ok(events)
}

///|
fn decode_event_jsonl(line : StringView) -> Result[Event, LoomError] {
  let fields = match parse_json_object(line) {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let id = match text_field(fields, "id") {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let author = match text_field(fields, "author") {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let clock = match clock_field(fields) {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  // I1：schemaVersion 可选——旧事件（无此字段）缺省 = 1，向后兼容。
  let schema_version = match fields.get("schemaVersion") {
    Some(Number(value, ..)) => value.to_int()
    Some(_) | None => 1
  }
  let kind_name = match text_field(fields, "kind") {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let kind = if kind_name == "fact" {
    let subject = match text_field(fields, "subject") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let predicate = match text_field(fields, "predicate") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let object = match text_field(fields, "object") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let valid_from = match fields.get("validFrom") {
      Some(String(value)) if !value.is_empty() => Some(value)
      Some(String(_)) | Some(Null) | None => None
      _ => return Err(ImportFailed)
    }
    let valid_to = match fields.get("validTo") {
      Some(String(value)) if !value.is_empty() => Some(value)
      Some(String(_)) | Some(Null) | None => None
      _ => return Err(ImportFailed)
    }
    let source = match fields.get("source") {
      Some(String(value)) if !value.is_empty() => Some(value)
      Some(String(_)) | Some(Null) | None => None
      _ => return Err(ImportFailed)
    }
    let confidence = match fields.get("confidence") {
      Some(Number(value, ..)) =>
        if valid_confidence(Some(value)) {
          Some(value)
        } else {
          return Err(InvalidConfidence)
        }
      Some(Null) | None => None
      _ => return Err(ImportFailed)
    }
    FactSet(
      subject, predicate, object, valid_from, valid_to, source, confidence,
    )
  } else if kind_name == "retract" {
    let subject = match text_field(fields, "subject") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let predicate = match text_field(fields, "predicate") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    FactRetracted(subject, predicate)
  } else if kind_name == "dep" {
    let task_id = match text_field(fields, "taskId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let dependency = match text_field(fields, "dependency") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    DependencyAdded(task_id, dependency)
  } else if kind_name == "undep" {
    let task_id = match text_field(fields, "taskId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let dependency = match text_field(fields, "dependency") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    DependencyRemoved(task_id, dependency)
  } else if kind_name == "task" {
    let task_id = match text_field(fields, "taskId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let field = match text_field(fields, "field") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let value = match text_field(fields, "value") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    TaskFieldSet(task_id, field, value)
  } else if kind_name == "decision" {
    let decision_id = match text_field(fields, "decisionId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let question = match text_field(fields, "question") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let choice = match text_field(fields, "choice") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let rationale = match fields.get("rationale") {
      Some(String(value)) => value
      _ => return Err(ImportFailed)
    }
    let supersedes = match fields.get("supersedes") {
      Some(String(value)) if !value.is_empty() => Some(value)
      Some(String(_)) | Some(Null) | None => None
      _ => return Err(ImportFailed)
    }
    DecisionAdded(decision_id, question, choice, rationale, supersedes)
  } else if kind_name == "ddep" {
    let decision_id = match text_field(fields, "decisionId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let dependency = match text_field(fields, "dependency") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    DecisionDepends(decision_id, dependency)
  } else if kind_name == "observation" {
    let observation_id = match text_field(fields, "observationId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let tool = match text_field(fields, "tool") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let status = match text_field(fields, "status") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let summary = match text_field(fields, "summary") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let task_id = match text_field(fields, "taskId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let output_ref = text_field(fields, "outputRef")
    ObservationAdded(observation_id, tool, status, summary, task_id, output_ref)
  } else if kind_name == "artifact" {
    let artifact_id = match text_field(fields, "artifactId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let name = match text_field(fields, "name") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let uri = match text_field(fields, "uri") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let content_hash = match text_field(fields, "contentHash") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    ArtifactAdded(artifact_id, name, uri, content_hash)
  } else if kind_name == "policy" {
    let scope = match text_field(fields, "scope") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let key = match text_field(fields, "key") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let value = match text_field(fields, "value") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let enabled = match fields.get("enabled") {
      Some(True) => true
      Some(False) => false
      _ => return Err(ImportFailed)
    }
    PolicySet(scope, key, value, enabled)
  } else if kind_name == "action" {
    let action_id = match text_field(fields, "actionId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let key = match text_field(fields, "key") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let description = match text_field(fields, "description") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let priority = match text_field(fields, "priority") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let depends = match fields.get("depends") {
      Some(String(value)) => value
      _ => return Err(ImportFailed)
    }
    let requires_approval = match bool_field(fields, "requiresApproval") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let retry_delay = match int_field(fields, "retryDelay") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let retry_max = match int_field(fields, "retryMax") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let attempts = match int_field(fields, "attempts") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let status = match text_field(fields, "status") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let observation_id = match fields.get("observationId") {
      Some(String(value)) => value
      Some(Null) | None => ""
      _ => return Err(ImportFailed)
    }
    let plan_id = match fields.get("planId") {
      Some(String(value)) => value
      Some(Null) | None => ""
      _ => return Err(ImportFailed)
    }
    ActionStateSet(
      action_id, key, description, priority, depends, requires_approval, retry_delay,
      retry_max, attempts, status, observation_id, plan_id,
    )
  } else if kind_name == "merge-strategy" {
    let field = match text_field(fields, "field") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let strategy = match text_field(fields, "strategy") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    MergeStrategySet(field, strategy)
  } else if kind_name == "security" {
    let category = match text_field(fields, "category") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let target = match fields.get("target") {
      Some(String(value)) => value
      Some(Null) | None => ""
      _ => return Err(ImportFailed)
    }
    let detail = match fields.get("detail") {
      Some(String(value)) => value
      Some(Null) | None => ""
      _ => return Err(ImportFailed)
    }
    let value = match fields.get("value") {
      Some(String(value)) => value
      Some(Null) | None => ""
      _ => return Err(ImportFailed)
    }
    SecuritySet(category, target, detail, value)
  } else if kind_name == "decision-retract" {
    let decision_id = match text_field(fields, "decisionId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    DecisionRetracted(decision_id)
  } else if kind_name == "obs-retract" {
    let observation_id = match text_field(fields, "observationId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    ObservationRetracted(observation_id)
  } else if kind_name == "artifact-retract" {
    let artifact_id = match text_field(fields, "artifactId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    ArtifactRetracted(artifact_id)
  } else if kind_name == "task-clear" {
    let task_id = match text_field(fields, "taskId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let field = match text_field(fields, "field") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    TaskFieldCleared(task_id, field)
  } else if kind_name == "vector" {
    // P2-13 对称修复：encode_events_jsonl 输出 "kind":"vector" 行
    // （codec.mbt VectorSet 段——含 "dim" 字段）但 decode 缺失，导出的
    // 事件流重导入会在该行报 ImportFailed 且丢失向量归约态。对齐 encode
    // 格式（vectorId + dim + components），dim 与分量数不符判格式损坏。
    let vector_id = match text_field(fields, "vectorId") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let components : Array[Double] = []
    match fields.get("components") {
      Some(Array(items)) =>
        for item in items {
          match item {
            Number(value, ..) => components.push(value)
            _ => return Err(ImportFailed)
          }
        }
      _ => return Err(ImportFailed)
    }
    match fields.get("dim") {
      Some(Number(dim, ..)) =>
        if dim.to_int() != components.length() {
          return Err(ImportFailed)
        }
      Some(Null) | None => ()
      _ => return Err(ImportFailed)
    }
    VectorSet(vector_id, components)
  } else {
    return Err(ImportFailed)
  }
  let event : Event = { id, author, clock, kind, schema_version, }
  if !valid_event(event) {
    return Err(InvalidEvent)
  }
  Ok(event)
}

///|
fn infer_import_task_id(events : Array[Event]) -> Result[String, LoomError] {
  let mut found : String? = None
  for event in events {
    let candidate : String? = match event.kind {
      TaskFieldSet(task_id, _, _) => Some(task_id)
      TaskFieldCleared(task_id, _) => Some(task_id)
      ObservationAdded(_, _, _, _, task_id, _) => Some(task_id)
      DependencyAdded(task_id, _) => Some(task_id)
      DependencyRemoved(task_id, _) => Some(task_id)
      _ => None
    }
    match candidate {
      Some(task_id) =>
        match found {
          Some(existing) => if existing != task_id { return Err(TaskMismatch) }
          None => found = Some(task_id)
        }
      None => ()
    }
  }
  match found {
    Some(task_id) => Ok(task_id)
    None => Err(ImportFailed)
  }
}

///|
fn build_imported_box(
  task_id : String,
  agent_id : String,
  template : String?,
  events : Array[Event],
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if agent_id.is_blank() {
    return Err(EmptyAgentId)
  }
  if !valid_agent_id(agent_id) {
    return Err(InvalidAgentId)
  }
  // 自动 rewrite task kind 事件归目标 task_id
  // （跨 taskId import / merge 场景：事件来自别的盒子，task kind 字段不同，统一改写）
  let events = events.map(fn(e) { rewrite_event_for_task(e, "", task_id) })
  let seen : Map[String, Unit] = Map([])
  let mut max_clock = 0
  for event in events {
    if seen.contains(event.id) {
      return Err(InvalidEvent)
    }
    seen.set(event.id, ())
    // task kind 事件已在上面 rewrite 归 task_id，不再检查
    if event.clock > max_clock {
      max_clock = event.clock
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
  box.clock = max_clock
  box.rebuild()
  Ok(box)
}

///|
pub fn import_events_jsonl(
  data : String,
  task_id : String,
  agent_id? : String,
  template? : String,
  since_clock? : Int32,
) -> Result[Box, LoomError] {
  let agent = agent_id.unwrap_or("agent:local")
  let events = match decode_events_jsonl(data) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // since_clock = N → 只 import clock > N 的事件（增量 restore 场景）
  let filtered_events = match since_clock {
    Some(n) => {
      let result : Array[Event] = []
      for e in events {
        if e.clock > n {
          result.push(e)
        }
      }
      result
    }
    None => events
  }
  build_imported_box(task_id, agent, template, filtered_events)
}

///|
/// 从 events JSONL 中过滤出 clock > prev_clock 的事件，返回 JSONL 格式。
/// prev_clock = None 时返回空字符串（无增量）。
pub fn snapshot_since_clock_jsonl(data : String, prev_clock : Int32?) -> String {
  match prev_clock {
    Some(n) => {
      let events = match decode_events_jsonl(data) {
        Ok(value) => value
        Err(_) => return ""
      }
      let lines : Array[String] = []
      for e in events {
        if e.clock > n {
          lines.push(event_json(e))
        }
      }
      lines.join("\n")
    }
    None => ""
  }
}

///|
pub fn import_events(
  data : String,
  agent_id? : String,
  template? : String,
) -> Result[Box, LoomError] {
  let agent = agent_id.unwrap_or("agent:local")
  let events = match decode_events_jsonl(data) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let task_id = match infer_import_task_id(events) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  build_imported_box(task_id, agent, template, events)
}

///|
pub fn Store::import_events_jsonl(
  self : Store,
  task_id : String,
  data : String,
  agent_id? : String,
  template? : String,
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if self.boxes.contains(task_id) {
    return Err(BoxExists)
  }
  let box = match import_events_jsonl(data, task_id, agent_id?, template?) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  self.boxes.set(task_id, box)
  self.touch_new(task_id)
  self.statuses.set(task_id, "active")
  self.evict_lru()
  Ok(box)
}

///|
pub fn Store::import_events(
  self : Store,
  data : String,
  agent_id? : String,
  template? : String,
) -> Result[Box, LoomError] {
  let box = match import_events(data, agent_id?, template?) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if self.boxes.contains(box.task_id) {
    return Err(BoxExists)
  }
  self.boxes.set(box.task_id, box)
  self.touch_new(box.task_id)
  self.statuses.set(box.task_id, "active")
  self.evict_lru()
  Ok(box)
}
