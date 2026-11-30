///|
fn Box::history_position(self : Box, at : String) -> Result[Int32, LoomError] {
  let ordered = sorted_events(self.events)
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  match parse_snapshot_at(at) {
    Some(index) =>
      if index <= dropped || index > dropped + ordered.length() {
        Err(UnknownEvent)
      } else {
        Ok(index)
      }
    None => {
      for index in 0..<ordered.length() {
        if ordered[index].id == at {
          return Ok(dropped + index + 1)
        }
      }
      Err(UnknownEvent)
    }
  }
}

///|
pub fn Box::load_history(
  self : Box,
  from : String,
  to : String,
) -> Result[Array[Event], LoomError] {
  let from_position = match self.history_position(from) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let to_position = match self.history_position(to) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if from_position > to_position {
    return Err(InvalidRange)
  }
  let ordered = sorted_events(self.events)
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  let start = from_position - dropped - 1
  let count = to_position - from_position + 1
  let events : Array[Event] = []
  for offset in 0..<count {
    events.push(ordered[start + offset])
  }
  Ok(events)
}

///|
pub fn Box::replay(self : Box, events : Array[Event]) -> Result[Box, LoomError] {
  for event in events {
    if !valid_event(event) {
      return Err(InvalidEvent)
    }
  }
  let ordered = sorted_events(events)
  let replay = new_box(self.task_id, self.agent_id)
  replay.template = self.template
  replay.slots = self.slots.copy()
  replay.now = self.now
  replay.events = ordered
  replay.clock = if ordered.length() > 0 {
    ordered[ordered.length() - 1].clock
  } else {
    0
  }
  replay.rebuild()
  Ok(replay)
}

///|
pub fn Box::replay_step(self : Box, position : Int32) -> Result[Box, LoomError] {
  if position <= 0 {
    return Err(UnknownEvent)
  }
  let snapshot = match self.snapshot_at("E" + position.to_string()) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  snapshot.restore(agent_id=self.agent_id)
}

///|
pub fn Store::events(
  self : Store,
  task_id : String,
) -> Result[Array[Event], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.events())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::load_history(
  self : Store,
  task_id : String,
  from : String,
  to : String,
) -> Result[Array[Event], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.load_history(from, to)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::replay(
  self : Store,
  task_id : String,
  events : Array[Event],
) -> Result[Box, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.replay(events)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::replay_step(
  self : Store,
  task_id : String,
  position : Int32,
) -> Result[Box, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.replay_step(position)
    None => Err(TaskNotFound)
  }
}
