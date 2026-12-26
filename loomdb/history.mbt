///|
fn resolve_position(
  at : String,
  ordered : Array[Event],
  id_to_position : Map[String, Int32],
  dropped : Int32,
) -> Result[Int32, LoomError] {
  match parse_snapshot_at(at) {
    Some(index) =>
      if index <= dropped || index > dropped + ordered.length() {
        Err(UnknownEvent)
      } else {
        Ok(index)
      }
    None =>
      match id_to_position.get(at) {
        Some(pos) => Ok(dropped + pos + 1)
        None => Err(UnknownEvent)
      }
  }
}

///|
pub fn Box::load_history(
  self : Box,
  from : String,
  to : String,
) -> Result[Array[Event], LoomError] {
  let (ordered, _, dropped) = self.build_event_index()
  let id_to_position : Map[String, Int32] = Map([])
  for index in 0..<ordered.length() {
    id_to_position.set(ordered[index].id, index)
  }
  let from_position = match
    resolve_position(from, ordered, id_to_position, dropped) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let to_position = match
    resolve_position(to, ordered, id_to_position, dropped) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if from_position > to_position {
    return Err(InvalidRange)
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
  match self.touch_and_get(task_id) {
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
  match self.touch_and_get(task_id) {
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
  match self.touch_and_get(task_id) {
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
  match self.touch_and_get(task_id) {
    Some(box) => box.replay_step(position)
    None => Err(TaskNotFound)
  }
}
