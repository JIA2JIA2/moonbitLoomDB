///|
fn parse_snapshot_at(at : String) -> Int32? {
  if at.length() < 2 {
    return None
  }
  let first = match at.get_char(0) {
    Some(char) => char
    None => return None
  }
  if first != 'E' {
    return None
  }
  match parse_int(at[1:].to_owned()) {
    Some(index) => if index > 0 { Some(index) } else { None }
    None => None
  }
}

///|
fn snapshot_from_box(box : Box, at : String, position : Int32) -> BoxSnapshot {
  {
    task_id: box.task_id,
    at,
    position,
    event_count: box.event_count(),
    state_hash: box.state_hash(),
    content: box.export_text(),
  }
}

///|
pub fn Box::snapshot_at(
  self : Box,
  at : String,
) -> Result[BoxSnapshot, LoomError] {
  let ordered = sorted_events(self.events)
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  let prefix : Array[Event] = []
  let mut event_id = ""
  let mut position = 0
  match parse_snapshot_at(at) {
    Some(index) => {
      if index <= dropped || index > dropped + ordered.length() {
        return Err(UnknownEvent)
      }
      let count = index - dropped
      for offset in 0..<count {
        prefix.push(ordered[offset])
      }
      position = index
      event_id = ordered[count - 1].id
    }
    None => {
      let mut found = false
      for event in ordered {
        prefix.push(event)
        position = position + 1
        if event.id == at {
          found = true
          event_id = event.id
          break
        }
      }
      if !found {
        return Err(UnknownEvent)
      }
      position = dropped + position
    }
  }
  let prefix_box = new_box(self.task_id, self.agent_id)
  prefix_box.template = self.template
  prefix_box.slots = self.slots.copy()
  prefix_box.base = match self.base {
    Some(base) => Some(base.copy())
    None => None
  }
  prefix_box.now = self.now
  prefix_box.events = prefix
  prefix_box.clock = prefix[prefix.length() - 1].clock
  prefix_box.rebuild()
  Ok(snapshot_from_box(prefix_box, event_id, position))
}

///|
pub fn Store::snapshot(
  self : Store,
  task_id : String,
  at? : String,
) -> Result[BoxSnapshot, LoomError] {
  let box = match self.boxes.get(task_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  match at {
    Some(value) => box.snapshot_at(value)
    None => {
      let ordered = sorted_events(box.events)
      let position = box.event_count()
      let event_id = if ordered.length() > 0 {
        ordered[ordered.length() - 1].id
      } else {
        match box.base {
          Some(base) => base.last_event_id
          None => ""
        }
      }
      Ok(snapshot_from_box(box, event_id, position))
    }
  }
}

///|
pub fn BoxSnapshot::restore(
  self : BoxSnapshot,
  agent_id? : String,
) -> Result[Box, LoomError] {
  let agent = agent_id.unwrap_or("agent:local")
  let box = match restore_snapshot(self.content, agent) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if box.task_id != self.task_id ||
    box.event_count() != self.event_count ||
    box.state_hash() != self.state_hash {
    return Err(ImportFailed)
  }
  Ok(box)
}
