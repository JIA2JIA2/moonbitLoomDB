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
  template? : String,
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
  match template {
    Some(name) =>
      match box.apply_template(name) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    None => ()
  }
  self.boxes.set(task_id, box)
  self.statuses.set(task_id, "active")
  Ok(box)
}

///|
pub fn Store::create_templated_box(
  self : Store,
  task_id : String,
  template : String,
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
  match box.apply_template(template) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  self.boxes.set(task_id, box)
  self.statuses.set(task_id, "active")
  Ok(box)
}

///|
pub fn Store::fork_box(
  self : Store,
  source_task_id : String,
  new_task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if self.boxes.contains(new_task_id) {
    return Err(BoxExists)
  }
  let source = match self.boxes.get(source_task_id) {
    Some(box) => box
    None => return Err(TaskNotFound)
  }
  let agent = agent_id.unwrap_or(source.agent_id)
  let forked = match source.fork(new_task_id, agent_id=agent) {
    Ok(box) => box
    Err(error) => return Err(error)
  }
  self.boxes.set(new_task_id, forked)
  self.statuses.set(new_task_id, "active")
  Ok(forked)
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
pub fn Store::put_fact(
  self : Store,
  task_id : String,
  subject : String,
  predicate : String,
  object : String,
  valid_from? : String,
  valid_to? : String,
  source? : String,
  confidence? : Double,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) =>
      box.put_fact(
        subject,
        predicate,
        object,
        valid_from?,
        valid_to?,
        source?,
        confidence?,
      )
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_decision(
  self : Store,
  task_id : String,
  question : String,
  choice : String,
  rationale : String,
  supersedes? : String,
  depends_on? : Array[String],
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) =>
      box.add_decision(question, choice, rationale, supersedes?, depends_on?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::link_decision(
  self : Store,
  task_id : String,
  decision_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.link_decision(decision_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::list_decisions(
  self : Store,
  task_id : String,
) -> Result[Array[DecisionView], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.list_decisions())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::why_decision(
  self : Store,
  task_id : String,
  decision_id : String,
) -> Result[DecisionExplanation, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.why_decision(decision_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::decision_history(
  self : Store,
  task_id : String,
  question : String,
) -> Result[Array[DecisionView], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.decision_history(question)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::stale_decisions(
  self : Store,
  task_id : String,
) -> Result[Array[StaleDecision], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.stale_decisions())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::context(
  self : Store,
  task_id : String,
  agent_id : String,
  as_of? : String,
  sort? : String,
  view? : String,
  budget? : ContextBudget,
  template? : String,
) -> Result[ContextPack, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) =>
      box.context(agent_id, task_id, as_of?, sort?, view?, budget?, template?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_observation(
  self : Store,
  task_id : String,
  tool : String,
  status : String,
  summary : String,
  output_ref? : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) =>
      box.add_observation(tool, status, summary, task_id~, output_ref?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_observations(
  self : Store,
  task_id : String,
  observations : Array[ObservationInput],
) -> Result[Array[Event], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.add_observations(observations)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_artifact(
  self : Store,
  task_id : String,
  name : String,
  uri : String,
  content_hash : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.add_artifact(name, uri, content_hash)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::artifacts(
  self : Store,
  task_id : String,
) -> Result[Array[ArtifactView], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.artifact_views())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_policy(
  self : Store,
  task_id : String,
  key : String,
  value : String,
  enabled : Bool,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  match self.boxes.get(task_id) {
    Some(box) => box.set_policy(key, value, enabled, scope=effective_scope)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::disable_policy(
  self : Store,
  task_id : String,
  key : String,
  value : String,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  match self.boxes.get(task_id) {
    Some(box) => box.disable_policy(key, value, scope=effective_scope)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::policies(
  self : Store,
  task_id : String,
) -> Result[Array[PolicyView], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.list_policies())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_dep(
  self : Store,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.add_dep(task_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::remove_dep(
  self : Store,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.remove_dep(task_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::dependencies(
  self : Store,
  task_id : String,
) -> Result[Array[String], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.dependencies())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_task(
  self : Store,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.set_task(task_id, field, value)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::history(
  self : Store,
  task_id : String,
  field : String,
) -> Result[Array[StateChange], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.history(task_id, field)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::blockers(
  self : Store,
  task_id : String,
) -> Result[Array[Blocker], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.blockers(task_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::next(
  self : Store,
  task_id : String,
  agent_id : String,
) -> Result[Array[Action], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.next(agent_id, task_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_now(
  self : Store,
  task_id : String,
  date : String,
) -> Result[Unit, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.set_now(date)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::retract_fact(
  self : Store,
  task_id : String,
  subject : String,
  predicate : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.retract_fact(subject, predicate)
    None => Err(TaskNotFound)
  }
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
pub fn Store::list_boxes(
  self : Store,
  include_archived? : Bool,
) -> Array[BoxInfo] {
  let with_archived = include_archived.unwrap_or(false)
  let ids = Array::from_iter(self.boxes.keys())
  ids.sort_by(fn(a, b) { a.compare(b) })
  let infos : Array[BoxInfo] = []
  for id in ids {
    let status = self.statuses.get_or_default(id, "active")
    if with_archived || status != "archived" {
      infos.push({ task_id: id, status, })
    }
  }
  infos
}

///|
pub fn Store::export_box(
  self : Store,
  task_id : String,
) -> Result[String, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.export_text())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::export_events(
  self : Store,
  task_id : String,
) -> Result[String, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.export_events_jsonl())
    None => Err(TaskNotFound)
  }
}
