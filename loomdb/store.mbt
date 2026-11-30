///|
pub struct Store {
  boxes : Map[String, Box]
  statuses : Map[String, String]
}

///|
pub fn new_store() -> Store {
  { boxes: Map([]), statuses: Map([]), }
}

///|
pub fn Store::create_box(
  self : Store,
  task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if self.boxes.contains(task_id) {
    return Err(BoxExists)
  }
  let agent = agent_id.unwrap_or("agent:local")
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let box = new_box(task_id, agent)
  self.boxes.set(task_id, box)
  self.statuses.set(task_id, "active")
  Ok(box)
}

///|
pub fn Store::archive_box(
  self : Store,
  task_id : String,
) -> Result[Unit, LoomError] {
  if !self.boxes.contains(task_id) {
    return Err(TaskNotFound)
  }
  self.statuses.set(task_id, "archived")
  Ok(())
}

///|
pub fn Store::box(self : Store, task_id : String) -> Box? {
  self.boxes.get(task_id)
}

///|
pub fn Store::status(self : Store, task_id : String) -> String? {
  self.statuses.get(task_id)
}

///|
pub fn Store::has_box(self : Store, task_id : String) -> Bool {
  self.boxes.contains(task_id)
}

///|
pub fn Store::box_count(self : Store) -> Int32 {
  self.boxes.length()
}

///|
pub fn Store::list_boxes(self : Store) -> Array[BoxInfo] {
  let ids = Array::from_iter(self.boxes.keys())
  ids.sort_by(fn(a, b) { a.compare(b) })
  let infos : Array[BoxInfo] = []
  for id in ids {
    infos.push({
      task_id: id,
      status: self.statuses.get_or_default(id, "active"),
    })
  }
  infos
}
