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
  let raw = Array::from_iter(line.split("|"))
  let tokens : Array[String] = []
  for token in raw {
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
fn decode_kind(tokens : Array[String], offset : Int32) -> EventKind? {
  if tokens.length() <= offset {
    return None
  }
  let tag = tokens[offset]
  if tag == "fact" && tokens.length() >= offset + 4 {
    Some(
      FactSet(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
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
  } else if tag == "obs" && tokens.length() >= offset + 6 {
    Some(
      ObservationAdded(
        unescape_field(tokens[offset + 1]),
        unescape_field(tokens[offset + 2]),
        unescape_field(tokens[offset + 3]),
        unescape_field(tokens[offset + 4]),
        unescape_field(tokens[offset + 5]),
      ),
    )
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
pub fn Box::export_text(self : Box) -> String {
  let ordered = sorted_events(self.events)
  let mut output = "LOOMDB1\ntask|" + escape_field(self.task_id) + "\n"
  match self.template {
    Some(name) => output = output + "template|" + escape_field(name) + "\n"
    None => ()
  }
  for event in ordered {
    output = output + "event|" + encode_event(event) + "\n"
  }
  output
}

///|
pub fn Box::snapshot(self : Box) -> String {
  self.export_text()
}

///|
pub fn import_box(data : String, agent_id : String) -> Result[Box, LoomError] {
  if agent_id.is_blank() {
    return Err(EmptyAgentId)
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
  let events : Array[Event] = []
  let mut max_clock = 0
  for index in start..<lines.length() {
    let line = lines[index].to_owned()
    if line.is_blank() {
      continue
    }
    let tokens = split_tokens(line)
    if tokens.length() < 5 || tokens[0] != "event" {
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
    let event : Event = { id, author, clock, kind, }
    if !valid_event(event) {
      return Err(InvalidEvent)
    }
    events.push(event)
    if clock > max_clock {
      max_clock = clock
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
pub fn restore_snapshot(
  data : String,
  agent_id : String,
) -> Result[Box, LoomError] {
  import_box(data, agent_id)
}

///|
pub fn merge_to_box(a : Box, b : Box) -> Result[Box, LoomError] {
  if a.task_id != b.task_id {
    return Err(TaskMismatch)
  }
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  let merged = a.copy_box()
  match merged.merge_events(b.events) {
    Ok(_) => Ok(merged)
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
  box.events = subset
  box.clock = subset[subset.length() - 1].clock
  box.rebuild()
  Ok(box)
}
