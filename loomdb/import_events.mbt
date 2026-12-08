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
/// 取引号内字符串：以第一个 '"' 为界，返回 (值视图, 该引号之后视图)。
/// 仅用于「无转义」行（值内不可能出现未转义 '"'），故首个 '"' 即值收尾。
fn take_quoted(rest : StringView) -> (StringView, StringView)? {
  rest.split_once("\"")
}

///|
/// 去掉定长前缀 prefix（形如 `,"key":"`）后再取引号内值，返回 (值, 剩余视图)。
fn consume_quoted(rest : StringView, prefix : StringView) -> (String, StringView)? {
  match rest.strip_prefix(prefix) {
    Some(r) =>
      match take_quoted(r) {
        Some(pair) => Some((pair.0.to_owned(), pair.1))
        None => None
      }
    None => None
  }
}

///|
/// 从 s 起点扫描到首个 ',' 或 '}'（数字/布尔值边界），返回其下标；无则返回长度。
fn scan_value_end(s : StringView) -> Int32 {
  let n = s.length()
  let mut i = 0
  while i < n {
    match s.get_char(i) {
      Some(c) =>
        if c == ',' || c == '}' {
          return i
        }
      None => break
    }
    i = i + 1
  }
  n
}

///|
/// 去掉定长前缀后读取布尔值（true/false），返回 (值, 剩余视图)。
fn consume_bool(rest : StringView, prefix : StringView) -> (Bool, StringView)? {
  match rest.strip_prefix(prefix) {
    Some(r) => {
      let (tok, tail) = r.split_at(scan_value_end(r))
      if tok.equal_to_string("true") {
        Some((true, tail))
      } else if tok.equal_to_string("false") {
        Some((false, tail))
      } else {
        None
      }
    }
    None => None
  }
}

///|
/// 去掉定长前缀后读取整数，返回 (值, 剩余视图)。
fn consume_int_field(rest : StringView, prefix : StringView) -> (Int32, StringView)? {
  match rest.strip_prefix(prefix) {
    Some(r) => {
      let (tok, tail) = r.split_at(scan_value_end(r))
      match parse_int(tok.to_owned()) {
        Some(value) => Some((value, tail))
        None => None
      }
    }
    None => None
  }
}

///|
/// 快路径：event_json 产出的「无转义纯文本」行直接构造 Event，跳过 @json.parse 的
/// Json 树/Map 分配（解析占 rebuild ~75%）。覆盖 fact/retract/dep/undep/task/decision/
/// ddep/observation/artifact/merge-strategy（字符串主体 kind）。返回 None 表示回落标准解析：
/// 含 '\' 转义、confidence / policy(bool) / action(数字) 等复杂 kind、非上述 kind、字段顺序或
/// 结构异常、valid_event 失败等。正确性：无 '\' 保证值内无转义引号/换行，take_quoted 首个 '"'
/// 即值边界；其余异常一律回落标准解析兜底。
fn decode_event_fast(line : StringView) -> Event? {
  if line.contains_char('\\') {
    return None
  }
  let mut rest = match line.strip_prefix("{\"id\":\"") {
    Some(value) => value
    None => return None
  }
  let (id_sv, r1) = match take_quoted(rest) {
    Some(pair) => pair
    None => return None
  }
  let id = id_sv.to_owned()
  rest = r1
  rest = match rest.strip_prefix(",\"author\":\"") {
    Some(value) => value
    None => return None
  }
  let (author_sv, r2) = match take_quoted(rest) {
    Some(pair) => pair
    None => return None
  }
  let author = author_sv.to_owned()
  rest = r2
  rest = match rest.strip_prefix(",\"clock\":") {
    Some(value) => value
    None => return None
  }
  let (clock_sv, r3) = match rest.split_once(",") {
    Some(pair) => pair
    None => return None
  }
  let clock = match parse_int(clock_sv.to_owned()) {
    Some(value) => value
    None => return None
  }
  rest = r3
  // 兼容 verbose(type/actor/lamport/payload/refs 前缀) 与扁平两种格式：
  // body 的 "kind":" 是行内最后一次出现（payload 内还有一次），从其位置继续解析。
  let kind_pos = match rest.rev_find("\"kind\":\"") {
    Some(pos) => pos
    None => return None
  }
  rest = rest.clamped_view(start=kind_pos)
  rest = match rest.strip_prefix("\"kind\":\"") {
    Some(value) => value
    None => return None
  }
  let (kind_sv, r4) = match take_quoted(rest) {
    Some(pair) => pair
    None => return None
  }
  let kind = kind_sv.to_owned()
  rest = r4
  let kind_event : EventKind = if kind == "fact" {
    let (subject, r) = match consume_quoted(rest, ",\"subject\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (predicate, r) = match consume_quoted(rest, ",\"predicate\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (object, r) = match consume_quoted(rest, ",\"object\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let mut valid_from : String? = None
    let mut valid_to : String? = None
    let mut source : String? = None
    match rest.strip_prefix(",\"validFrom\":\"") {
      Some(value) => {
        let (sv, tail) = match take_quoted(value) {
          Some(pair) => pair
          None => return None
        }
        valid_from = Some(sv.to_owned())
        rest = tail
      }
      None => ()
    }
    match rest.strip_prefix(",\"validTo\":\"") {
      Some(value) => {
        let (sv, tail) = match take_quoted(value) {
          Some(pair) => pair
          None => return None
        }
        valid_to = Some(sv.to_owned())
        rest = tail
      }
      None => ()
    }
    match rest.strip_prefix(",\"source\":\"") {
      Some(value) => {
        let (sv, tail) = match take_quoted(value) {
          Some(pair) => pair
          None => return None
        }
        source = Some(sv.to_owned())
        rest = tail
      }
      None => ()
    }
    // confidence 为 Double，走标准解析
    match rest.strip_prefix(",\"confidence\":") {
      Some(_) => return None
      None => ()
    }
    FactSet(subject, predicate, object, valid_from, valid_to, source, None)
  } else if kind == "retract" {
    let (subject, r) = match consume_quoted(rest, ",\"subject\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (predicate, r) = match consume_quoted(rest, ",\"predicate\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    FactRetracted(subject, predicate)
  } else if kind == "dep" || kind == "undep" {
    let (task_id, r) = match consume_quoted(rest, ",\"taskId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (dependency, r) = match consume_quoted(rest, ",\"dependency\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    if kind == "dep" {
      DependencyAdded(task_id, dependency)
    } else {
      DependencyRemoved(task_id, dependency)
    }
  } else if kind == "task" {
    let (task_id, r) = match consume_quoted(rest, ",\"taskId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (field, r) = match consume_quoted(rest, ",\"field\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (value, r) = match consume_quoted(rest, ",\"value\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    TaskFieldSet(task_id, field, value)
  } else if kind == "decision" {
    let (decision_id, r) = match consume_quoted(rest, ",\"decisionId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (question, r) = match consume_quoted(rest, ",\"question\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (choice, r) = match consume_quoted(rest, ",\"choice\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (rationale, r) = match consume_quoted(rest, ",\"rationale\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let mut supersedes : String? = None
    match rest.strip_prefix(",\"supersedes\":\"") {
      Some(value) => {
        let (sv, tail) = match take_quoted(value) {
          Some(pair) => pair
          None => return None
        }
        supersedes = Some(sv.to_owned())
        rest = tail
      }
      None => ()
    }
    DecisionAdded(decision_id, question, choice, rationale, supersedes)
  } else if kind == "ddep" {
    let (decision_id, r) = match consume_quoted(rest, ",\"decisionId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (dependency, r) = match consume_quoted(rest, ",\"dependency\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    DecisionDepends(decision_id, dependency)
  } else if kind == "observation" {
    let (observation_id, r) = match consume_quoted(rest, ",\"observationId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (tool, r) = match consume_quoted(rest, ",\"tool\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (status, r) = match consume_quoted(rest, ",\"status\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (summary, r) = match consume_quoted(rest, ",\"summary\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (task_id, r) = match consume_quoted(rest, ",\"taskId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let mut output_ref : String? = None
    match rest.strip_prefix(",\"outputRef\":\"") {
      Some(value) => {
        let (sv, tail) = match take_quoted(value) {
          Some(pair) => pair
          None => return None
        }
        output_ref = Some(sv.to_owned())
        rest = tail
      }
      None => ()
    }
    ObservationAdded(observation_id, tool, status, summary, task_id, output_ref)
  } else if kind == "artifact" {
    let (artifact_id, r) = match consume_quoted(rest, ",\"artifactId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (name, r) = match consume_quoted(rest, ",\"name\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (uri, r) = match consume_quoted(rest, ",\"uri\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (content_hash, r) = match consume_quoted(rest, ",\"contentHash\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    ArtifactAdded(artifact_id, name, uri, content_hash)
  } else if kind == "merge-strategy" {
    let (field, r) = match consume_quoted(rest, ",\"field\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (strategy, r) = match consume_quoted(rest, ",\"strategy\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    MergeStrategySet(field, strategy)
  } else if kind == "policy" {
    let (scope, r) = match consume_quoted(rest, ",\"scope\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (key, r) = match consume_quoted(rest, ",\"key\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (value, r) = match consume_quoted(rest, ",\"value\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (enabled, r) = match consume_bool(rest, ",\"enabled\":") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    PolicySet(scope, key, value, enabled)
  } else if kind == "action" {
    let (action_id, r) = match consume_quoted(rest, ",\"actionId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (key, r) = match consume_quoted(rest, ",\"key\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (description, r) = match consume_quoted(rest, ",\"description\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (priority, r) = match consume_quoted(rest, ",\"priority\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (depends, r) = match consume_quoted(rest, ",\"depends\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (requires_approval, r) = match consume_bool(rest, ",\"requiresApproval\":") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (retry_delay, r) = match consume_int_field(rest, ",\"retryDelay\":") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (retry_max, r) = match consume_int_field(rest, ",\"retryMax\":") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (attempts, r) = match consume_int_field(rest, ",\"attempts\":") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (status, r) = match consume_quoted(rest, ",\"status\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (observation_id, r) = match consume_quoted(rest, ",\"observationId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    let (plan_id, r) = match consume_quoted(rest, ",\"planId\":\"") {
      Some(pair) => pair
      None => return None
    }
    rest = r
    ActionStateSet(
      action_id, key, description, priority, depends, requires_approval,
      retry_delay, retry_max, attempts, status, observation_id, plan_id,
    )
  } else {
    return None
  }
  match rest.strip_prefix("}") {
    Some(_) => ()
    None => return None
  }
  let event : Event = {
    id: id,
    author: author,
    clock: clock,
    kind: kind_event,
  }
  // 与标准解析末尾一致：非法事件回落标准解析（由其返回 E_INVALID_EVENT）
  if !valid_event(event) {
    return None
  }
  Some(event)
}

///|
pub fn decode_events_jsonl(data : String) -> Result[Array[Event], LoomError] {
  let events : Array[Event] = []
  for line in data.split("\n") {
    let text = line.trim()
    if text.is_empty() {
      continue
    }
    let event = match decode_event_fast(text) {
      Some(value) => value
      None =>
        match decode_event_jsonl(text) {
          Ok(value) => value
          Err(error) => return Err(error)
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
  } else {
    return Err(ImportFailed)
  }
  let event : Event = { id, author, clock, kind, }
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
  let events = events.map(fn(e) {
    rewrite_event_for_task(e, "", task_id)
  })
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
        if e.clock > n { result.push(e) }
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
        if e.clock > n { lines.push(event_json(e)) }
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
  self.statuses.set(task_id, "active")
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
  self.statuses.set(box.task_id, "active")
  Ok(box)
}
