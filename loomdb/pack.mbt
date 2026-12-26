///|
fn pack_file_name(task_id : String) -> String {
  let mut name = ""
  for char in task_id {
    if char.is_ascii_alphabetic() ||
      char.is_ascii_digit() ||
      char == '-' ||
      char == '_' ||
      char == '.' {
      name = name + char.to_string()
    } else {
      name = name + "_"
    }
  }
  if name.is_empty() {
    name = "box"
  }
  name + ".loombox"
}

///|
fn pack_text(box : Box) -> String {
  let file_name = pack_file_name(box.task_id)
  // 收集片段后一次 join，避免逐事件 output = output + 的 O(n²) 累积分配。
  let parts : Array[String] = []
  parts.push("LOOMBOX1\n")
  parts.push("file|" + escape_field(file_name) + "\n")
  parts.push("task|" + escape_field(box.task_id) + "\n")
  match box.template {
    Some(name) => parts.push("template|" + escape_field(name) + "\n")
    None => ()
  }
  parts.push("state|" + escape_field(box.state_hash()) + "\n")
  parts.push("snapshot|" + escape_field(box.export_text()) + "\n")
  for event in sorted_events(box.events) {
    parts.push("event|" + event_json(event) + "\n")
  }
  parts.join("")
}

///|
pub fn Box::pack(self : Box) -> BoxPack {
  {
    file_name: pack_file_name(self.task_id),
    task_id: self.task_id,
    state_hash: self.state_hash(),
    content: pack_text(self),
  }
}

///|
pub fn Store::pack_box(
  self : Store,
  task_id : String,
) -> Result[BoxPack, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.pack())
    None => Err(TaskNotFound)
  }
}

///|
fn unpack_field(
  seen : Map[String, Unit],
  name : String,
  value : StringView,
) -> Result[String, LoomError] {
  if seen.contains(name) {
    return Err(ImportFailed)
  }
  seen.set(name, ())
  Ok(unescape_field(value.to_owned()))
}

///|
pub fn unpack_box(data : String, agent_id? : String) -> Result[Box, LoomError] {
  let agent = agent_id.unwrap_or("agent:local")
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let lines = Array::from_iter(data.split("\n"))
  if lines.length() < 2 {
    return Err(ImportFailed)
  }
  if lines[0].to_owned() != "LOOMBOX1" {
    return Err(ImportFailed)
  }
  let seen : Map[String, Unit] = Map([])
  let events : Array[Event] = []
  let mut task_id : String? = None
  let mut template : String? = None
  let mut declared_hash : String? = None
  let mut snapshot : String? = None
  for index in 1..<lines.length() {
    let line = lines[index].trim()
    if line.is_empty() {
      continue
    }
    let pair = match line.split_once("|") {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let name = pair.0.to_owned()
    let value = pair.1
    if name == "event" {
      let event = match decode_event_jsonl(value.trim()) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      events.push(event)
    } else if name == "file" {
      let _ = match unpack_field(seen, name, value) {
        Ok(field) => field
        Err(error) => return Err(error)
      }
    } else if name == "task" {
      let field = match unpack_field(seen, name, value) {
        Ok(field) => field
        Err(error) => return Err(error)
      }
      task_id = Some(field)
    } else if name == "template" {
      let field = match unpack_field(seen, name, value) {
        Ok(field) => field
        Err(error) => return Err(error)
      }
      template = Some(field)
    } else if name == "state" {
      let field = match unpack_field(seen, name, value) {
        Ok(field) => field
        Err(error) => return Err(error)
      }
      declared_hash = Some(field)
    } else if name == "snapshot" {
      let field = match unpack_field(seen, name, value) {
        Ok(field) => field
        Err(error) => return Err(error)
      }
      snapshot = Some(field)
    } else {
      return Err(ImportFailed)
    }
  }
  let task = match task_id {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let expected_hash = match declared_hash {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let snapshot_text = match snapshot {
    Some(value) => value
    None => return Err(ImportFailed)
  }
  let snapshot_box = match import_box(snapshot_text, agent) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if snapshot_box.task_id != task ||
    snapshot_box.template != template ||
    snapshot_box.state_hash() != expected_hash {
    return Err(ImportFailed)
  }
  let snapshot_events = sorted_events(snapshot_box.events)
  let given_events = sorted_events(events)
  if snapshot_events.length() != given_events.length() {
    return Err(ImportFailed)
  }
  for index in 0..<given_events.length() {
    if encode_event(snapshot_events[index]) != encode_event(given_events[index]) {
      return Err(ImportFailed)
    }
  }
  Ok(snapshot_box)
}
