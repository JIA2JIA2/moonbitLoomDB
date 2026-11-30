///|
struct FactState {
  object : String
  event_id : String
}

///|
struct FieldState {
  value : String
  event_id : String
}

///|
struct DecisionState {
  id : String
  question : String
  choice : String
  rationale : String
  supersedes : String?
  mut superseded_by : String?
}

///|
struct ObservationState {
  id : String
  tool : String
  status : String
  summary : String
  task_id : String
}

///|
pub struct Box {
  task_id : String
  agent_id : String
  mut template : String?
  mut slots : Array[BoxSlot]
  mut clock : Int32
  mut events : Array[Event]
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
}

///|
fn template_slots(name : String) -> Array[BoxSlot]? {
  if name == "bugfix" {
    Some([
      { kind: "field", name: "status", },
      { kind: "field", name: "owner", },
      { kind: "decision", name: "current", },
      { kind: "observation", name: "tool-result", },
    ])
  } else {
    None
  }
}

///|
fn new_box(task_id : String, agent_id : String) -> Box {
  {
    task_id,
    agent_id,
    template: None,
    slots: [],
    clock: 0,
    events: [],
    facts: Map([]),
    tasks: Map([]),
    decisions: Map([]),
    decision_ids: [],
    observations: Map([]),
    observation_ids: [],
  }
}

///|
fn Box::rebuild(self : Box) -> Unit {
  self.facts.clear()
  self.tasks.clear()
  self.decisions.clear()
  self.decision_ids.clear()
  self.observations.clear()
  self.observation_ids.clear()
  let ordered = sorted_events(self.events)
  for event in ordered {
    match event.kind {
      FactSet(subject, predicate, object) => {
        let key = subject + "\u{1f}" + predicate
        self.facts.set(key, { object, event_id: event.id, })
      }
      TaskFieldSet(task_id, field, value) => {
        let fields = self.tasks.get_or_init(task_id, fn() {
          let inner : Map[String, FieldState] = Map([])
          inner
        })
        fields.set(field, { value, event_id: event.id, })
      }
      DecisionAdded(id, question, choice, rationale, supersedes) => {
        if !self.decisions.contains(id) {
          self.decision_ids.push(id)
        }
        self.decisions.set(id, {
          id,
          question,
          choice,
          rationale,
          supersedes,
          superseded_by: None,
        })
      }
      ObservationAdded(id, tool, status, summary, task_id) => {
        if !self.observations.contains(id) {
          self.observation_ids.push(id)
        }
        self.observations.set(id, { id, tool, status, summary, task_id, })
      }
    }
  }
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(decision) =>
        match decision.supersedes {
          Some(previous) =>
            match self.decisions.get(previous) {
              Some(old) => old.superseded_by = Some(id)
              None => ()
            }
          None => ()
        }
      None => ()
    }
  }
}

///|
fn Box::append(self : Box, kind : EventKind) -> Event {
  self.clock = self.clock + 1
  let event : Event = {
    id: self.agent_id + "#" + self.clock.to_string(),
    author: self.agent_id,
    clock: self.clock,
    kind,
  }
  self.events.push(event)
  self.rebuild()
  event
}

///|
fn Box::copy_box(self : Box) -> Box {
  let copy = new_box(self.task_id, self.agent_id)
  copy.template = self.template
  copy.slots = self.slots.copy()
  copy.events = self.events.copy()
  copy.clock = self.clock
  copy.rebuild()
  copy
}

///|
fn Box::apply_template(self : Box, name : String) -> Result[Unit, LoomError] {
  let slots = match template_slots(name) {
    Some(value) => value
    None => return Err(UnknownTemplate)
  }
  self.template = Some(name)
  self.slots = slots
  Ok(())
}

///|
pub fn Box::template(self : Box) -> String? {
  self.template
}

///|
pub fn Box::slots(self : Box) -> Array[BoxSlot] {
  self.slots.copy()
}

///|
pub fn Box::task_id(self : Box) -> String {
  self.task_id
}

///|
pub fn Box::agent_id(self : Box) -> String {
  self.agent_id
}

///|
pub fn Box::clock(self : Box) -> Int32 {
  self.clock
}

///|
pub fn Box::events(self : Box) -> Array[Event] {
  self.events.copy()
}

///|
pub fn Box::event_count(self : Box) -> Int32 {
  self.events.length()
}

///|
pub fn Box::put_fact(
  self : Box,
  subject : String,
  predicate : String,
  object : String,
) -> Result[Event, LoomError] {
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  if object.is_blank() {
    return Err(EmptyObject)
  }
  Ok(self.append(FactSet(subject, predicate, object)))
}

///|
pub fn Box::set_task(
  self : Box,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if value.is_blank() {
    return Err(EmptyValue)
  }
  Ok(self.append(TaskFieldSet(task_id, field, value)))
}

///|
pub fn Box::add_decision(
  self : Box,
  question : String,
  choice : String,
  rationale : String,
  supersedes? : String,
) -> Result[Event, LoomError] {
  if question.is_blank() {
    return Err(EmptyQuestion)
  }
  if choice.is_blank() {
    return Err(EmptyChoice)
  }
  let next_clock = self.clock + 1
  let id = "d" + next_clock.to_string()
  Ok(self.append(DecisionAdded(id, question, choice, rationale, supersedes)))
}

///|
pub fn Box::add_observation(
  self : Box,
  tool : String,
  status : String,
  summary : String,
  task_id : String,
) -> Result[Event, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if tool.is_blank() {
    return Err(EmptyTool)
  }
  if status.is_blank() {
    return Err(EmptyStatus)
  }
  if summary.is_blank() {
    return Err(EmptySummary)
  }
  let next_clock = self.clock + 1
  let id = "o" + next_clock.to_string()
  Ok(self.append(ObservationAdded(id, tool, status, summary, task_id)))
}

///|
fn valid_event(event : Event) -> Bool {
  !event.author.is_blank() &&
  event.clock > 0 &&
  event.id == event.author + "#" + event.clock.to_string()
}

///|
fn Box::merge_events(
  self : Box,
  incoming : Array[Event],
) -> Result[MergeReport, LoomError] {
  for event in incoming {
    if !valid_event(event) {
      return Err(InvalidEvent)
    }
  }
  let known : Map[String, Unit] = Map([])
  for event in self.events {
    known.set(event.id, ())
  }
  let mut added = 0
  let mut duplicates = 0
  for event in incoming {
    if known.contains(event.id) {
      duplicates = duplicates + 1
    } else {
      known.set(event.id, ())
      self.events.push(event)
      added = added + 1
    }
  }
  for event in incoming {
    if event.clock > self.clock {
      self.clock = event.clock
    }
  }
  self.rebuild()
  Ok({ added, duplicates, state_hash: self.state_hash(), })
}

///|
pub fn merge_boxes(a : Box, b : Box) -> Result[MergeReport, LoomError] {
  if a.task_id != b.task_id {
    return Err(TaskMismatch)
  }
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  let merged = a.copy_box()
  merged.merge_events(b.events)
}

///|
fn Box::find_event(self : Box, event_id : String) -> Event? {
  for event in self.events {
    if event.id == event_id {
      return Some(event)
    }
  }
  None
}

///|
fn rewrite_event_for_task(event : Event, new_task_id : String) -> Event {
  let kind = match event.kind {
    TaskFieldSet(_, field, value) => TaskFieldSet(new_task_id, field, value)
    ObservationAdded(id, tool, status, summary, _) =>
      ObservationAdded(id, tool, status, summary, new_task_id)
    _ => event.kind
  }
  { id: event.id, author: event.author, clock: event.clock, kind, }
}

///|
pub fn Box::fork(
  self : Box,
  new_task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if new_task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if new_task_id == self.task_id {
    return Err(TaskMismatch)
  }
  let agent = agent_id.unwrap_or(self.agent_id)
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let forked = new_box(new_task_id, agent)
  forked.template = self.template
  forked.slots = self.slots.copy()
  forked.clock = self.clock
  let copied : Array[Event] = []
  for event in self.events {
    copied.push(rewrite_event_for_task(event, new_task_id))
  }
  forked.events = copied
  forked.rebuild()
  Ok(forked)
}
