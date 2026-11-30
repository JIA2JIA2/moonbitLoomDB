///|
fn Box::field_state(
  self : Box,
  task_id : String,
  field : String,
) -> FieldState? {
  match self.tasks.get(task_id) {
    Some(fields) => fields.get(field)
    None => None
  }
}

///|
fn Box::status_of(self : Box, task_id : String) -> String {
  match self.field_state(task_id, "status") {
    Some(state) => state.value
    None =>
      if self.has_failed_observation(task_id) {
        "blocked"
      } else {
        "open"
      }
  }
}

///|
fn Box::has_failed_observation(self : Box, task_id : String) -> Bool {
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(observation) =>
        if observation.task_id == task_id && failed_status(observation.status) {
          return true
        }
      None => ()
    }
  }
  false
}

///|
fn DecisionState::view(self : DecisionState) -> DecisionView {
  {
    id: self.id,
    question: self.question,
    choice: self.choice,
    rationale: self.rationale,
    supersedes: self.supersedes,
    superseded_by: self.superseded_by,
    depends_on: self.depends_on.copy(),
  }
}

///|
fn observation_text(summary : String, output_ref : String?) -> String {
  match output_ref {
    Some(value) => summary + " (output: " + value + ")"
    None => summary
  }
}

///|
fn ObservationState::view(self : ObservationState) -> ObservationView {
  {
    id: self.id,
    tool: self.tool,
    status: self.status,
    summary: self.summary,
    task_id: self.task_id,
    output_ref: self.output_ref,
  }
}

///|
fn ArtifactState::view(self : ArtifactState) -> ArtifactView {
  {
    id: self.id,
    name: self.name,
    uri: self.uri,
    content_hash: self.content_hash,
  }
}

///|
fn PolicyState::view(self : PolicyState) -> PolicyView {
  {
    scope: self.scope,
    key: self.key,
    value: self.value,
    enabled: self.enabled,
  }
}

///|
fn Box::policy_for(self : Box, task_id : String, key : String) -> PolicyState? {
  let task_scope = "task:" + task_id
  match self.policies.get(policy_storage_key(task_scope, key)) {
    Some(policy) => return Some(policy)
    None => ()
  }
  self.policies.get(policy_storage_key("box", key))
}

///|
pub fn Box::list_policies(self : Box) -> Array[PolicyView] {
  let views : Array[PolicyView] = []
  for storage_key in sorted_keys(self.policies) {
    match self.policies.get(storage_key) {
      Some(policy) => views.push(policy.view())
      None => ()
    }
  }
  views
}

///|
fn FactState::valid_at(self : FactState, as_of : String) -> Bool {
  let after_start = match self.valid_from {
    Some(value) => value <= as_of
    None => true
  }
  let before_end = match self.valid_to {
    Some(value) => as_of <= value
    None => true
  }
  after_start && before_end
}

///|
fn confidence_display(confidence : Double?) -> String? {
  match confidence {
    Some(value) => Some((value * 100.0 + 0.5).to_int().to_string() + "%")
    None => None
  }
}

///|
fn fact_key(view : FactView) -> String {
  view.subject + "\u{1f}" + view.predicate
}

///|
fn compare_fact_confidence(a : FactView, b : FactView) -> Int32 {
  let left = match a.confidence {
    Some(value) => value
    None => -1.0
  }
  let right = match b.confidence {
    Some(value) => value
    None => -1.0
  }
  if left > right {
    -1
  } else if left < right {
    1
  } else {
    fact_key(a).compare(fact_key(b))
  }
}

///|
fn Box::dependency_views(self : Box) -> Array[DependencyView] {
  let dependencies = self.dependencies()
  let views : Array[DependencyView] = []
  for dependency in dependencies {
    match self.dependencies.get(dependency) {
      Some(state) => views.push({ dependency, event_id: state.event_id, })
      None => ()
    }
  }
  views
}

///|
fn Box::fact_views(
  self : Box,
  as_of : String,
  sort_order : String,
) -> Array[FactView] {
  let entries = self.facts.to_array()
  entries.sort_by(fn(a, b) { a.0.compare(b.0) })
  let views : Array[FactView] = []
  for entry in entries {
    let (key, state) = entry
    let parts = Array::from_iter(key.split("\u{1f}"))
    if parts.length() == 2 && !state.retracted && state.valid_at(as_of) {
      views.push({
        subject: parts[0].to_owned(),
        predicate: parts[1].to_owned(),
        object: state.object,
        event_id: state.event_id,
        valid_from: state.valid_from,
        valid_to: state.valid_to,
        source: state.source,
        confidence: state.confidence,
        confidence_display: confidence_display(state.confidence),
      })
    }
  }
  if sort_order == "confidence" {
    views.sort_by(compare_fact_confidence)
  }
  views
}

///|
fn Box::decision_views(self : Box) -> Array[DecisionView] {
  let views : Array[DecisionView] = []
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(state) => views.push(state.view())
      None => ()
    }
  }
  views
}

///|
fn Box::current_decision(self : Box) -> DecisionView? {
  let length = self.decision_ids.length()
  let mut index = length - 1
  while index >= 0 {
    let id = self.decision_ids[index]
    match self.decisions.get(id) {
      Some(state) =>
        if state.superseded_by is None {
          return Some(state.view())
        }
      None => ()
    }
    index = index - 1
  }
  if length > 0 {
    match self.decisions.get(self.decision_ids[length - 1]) {
      Some(state) => Some(state.view())
      None => None
    }
  } else {
    None
  }
}

///|
fn failed_status(status : String) -> Bool {
  status == "failed" ||
  status == "fail" ||
  status == "failure" ||
  status == "error" ||
  status == "blocked"
}

///|
fn Box::observation_views(
  self : Box,
  task_id : String,
) -> Array[ObservationView] {
  let views : Array[ObservationView] = []
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(state) => if state.task_id == task_id { views.push(state.view()) }
      None => ()
    }
  }
  views
}

///|
fn Box::artifact_views(self : Box) -> Array[ArtifactView] {
  let views : Array[ArtifactView] = []
  for id in self.artifact_ids {
    match self.artifacts.get(id) {
      Some(state) => views.push(state.view())
      None => ()
    }
  }
  views
}

///|
fn Box::field_views(self : Box, task_id : String) -> Array[FieldView] {
  let views : Array[FieldView] = []
  match self.tasks.get(task_id) {
    Some(fields) => {
      let entries = fields.to_array()
      entries.sort_by(fn(a, b) { a.0.compare(b.0) })
      for entry in entries {
        let (field, state) = entry
        views.push({ field, value: state.value, event_id: state.event_id, })
      }
    }
    None => ()
  }
  views
}

///|
pub fn Box::context(
  self : Box,
  agent_id : String,
  task_id : String,
  as_of? : String,
  sort? : String,
) -> Result[ContextPack, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let effective = as_of.unwrap_or(self.now)
  let sort_order = sort.unwrap_or("key")
  if sort_order != "key" && sort_order != "confidence" {
    return Err(InvalidSort)
  }
  if !valid_date(effective) {
    return Err(InvalidDate)
  }
  let status = self.status_of(task_id)
  let owner = match self.field_state(task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  let priority = match self.field_state(task_id, "priority") {
    Some(state) => Some(state.value)
    None => None
  }
  let observations = self.observation_views(task_id)
  let reasons : Array[String] = []
  if status == "blocked" {
    for observation in observations {
      if failed_status(observation.status) {
        reasons.push(observation.summary)
      }
    }
    if reasons.is_empty() {
      reasons.push("task status is blocked")
    }
  }
  Ok({
    agent_id,
    task_id,
    as_of: effective,
    sort: sort_order,
    template: self.template,
    status,
    owner,
    priority,
    slots: self.slots.copy(),
    fields: self.field_views(task_id),
    facts: self.fact_views(effective, sort_order),
    dependencies: self.dependency_views(),
    current_decision: self.current_decision(),
    decisions: self.decision_views(),
    observations,
    artifacts: self.artifact_views(),
    policies: self.list_policies(),
    blocked_reasons: reasons,
  })
}

///|
pub fn Box::why_fact(
  self : Box,
  subject : String,
  predicate : String,
) -> Result[FactExplanation, LoomError] {
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  let key = subject + "\u{1f}" + predicate
  match self.facts.get(key) {
    Some(state) =>
      Ok({
        subject,
        predicate,
        object: state.object,
        source: state.source,
        event_id: state.event_id,
        valid_from: state.valid_from,
        valid_to: state.valid_to,
        confidence: state.confidence,
        retracted: state.retracted,
      })
    None => Err(FactNotFound)
  }
}

///|
pub fn Box::why(
  self : Box,
  task_id : String,
  field : String,
) -> Result[Explanation, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let state = match self.field_state(task_id, field) {
    Some(state) => state
    None => return Err(FieldNotFound)
  }
  let chain : Array[ExplanationStep] = []
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(decision) => {
        let rationale = if decision.rationale.is_blank() {
          None
        } else {
          Some(decision.rationale)
        }
        let mut text = match rationale {
          Some(value) =>
            decision.question +
            " -> " +
            decision.choice +
            " (reason: " +
            value +
            ")"
          None => decision.question + " -> " + decision.choice
        }
        if !decision.depends_on.is_empty() {
          text = text + " (depends on: "
          for index in 0..<decision.depends_on.length() {
            if index > 0 {
              text = text + ", "
            }
            text = text + decision.depends_on[index]
          }
          text = text + ")"
        }
        chain.push({ kind: "decision", id: decision.id, text, rationale, })
        for dependency in decision.depends_on {
          chain.push({
            kind: "dependency",
            id: dependency,
            text: decision.id + " -> " + dependency,
            rationale: None,
          })
        }
      }
      None => ()
    }
  }
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(observation) =>
        if observation.task_id == task_id {
          chain.push({
            kind: "observation",
            id: observation.id,
            text: observation_text(observation.summary, observation.output_ref),
            rationale: None,
          })
        }
      None => ()
    }
  }
  match self.find_event(state.event_id) {
    Some(event) =>
      chain.push({
        kind: "event",
        id: event.id,
        text: "set " + field + "=" + state.value,
        rationale: None,
      })
    None =>
      chain.push({
        kind: "event",
        id: state.event_id,
        text: "set " + field + "=" + state.value,
        rationale: None,
      })
  }
  Ok({ task_id, field, value: Some(state.value), chain, })
}

///|
pub fn Box::history(
  self : Box,
  task_id : String,
  field : String,
) -> Result[Array[StateChange], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  let changes : Array[StateChange] = []
  match self.base {
    Some(base) =>
      match base.tasks.get(task_id) {
        Some(fields) =>
          match fields.get(field) {
            Some(state) =>
              changes.push({
                value: state.value,
                event_id: state.event_id,
                clock: base.clock,
                author: "",
              })
            None => ()
          }
        None => ()
      }
    None => ()
  }
  for event in sorted_events(self.events) {
    match event.kind {
      TaskFieldSet(task, name, value) =>
        if task == task_id && name == field {
          changes.push({
            value,
            event_id: event.id,
            clock: event.clock,
            author: event.author,
          })
        }
      _ => ()
    }
  }
  Ok(changes)
}

///|
pub fn Box::blockers(
  self : Box,
  task_id : String,
) -> Result[Array[Blocker], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let blockers : Array[Blocker] = []
  if self.status_of(task_id) != "blocked" {
    return Ok(blockers)
  }
  for observation in self.observation_views(task_id) {
    if failed_status(observation.status) {
      blockers.push({
        observation_id: observation.id,
        tool: observation.tool,
        status: observation.status,
        summary: observation.summary,
        output_ref: observation.output_ref,
        reason: "observation:" + observation.id + " " + observation.status,
      })
    }
  }
  Ok(blockers)
}

///|
pub fn Box::next(
  self : Box,
  agent_id : String,
  task_id : String,
) -> Result[Array[Action], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let owner = match self.field_state(task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  match owner {
    Some(assignee) => if assignee != agent_id { return Ok([]) }
    None => ()
  }
  let actions : Array[Action] = []
  let status = self.status_of(task_id)
  let only_blocked = match self.policy_for(task_id, "next") {
    Some(policy) => policy.enabled && policy.value == "only_blocked"
    None => false
  }
  if only_blocked && status != "blocked" {
    return Ok([])
  }
  if status == "blocked" {
    let mut failure = ""
    for observation in self.observation_views(task_id) {
      if failed_status(observation.status) {
        failure = observation.summary
      }
    }
    let mut reason = "task " + task_id + " is blocked"
    match self.current_decision() {
      Some(decision) =>
        reason = "decision " + decision.id + " (" + decision.choice + ")"
      None => ()
    }
    if failure != "" {
      reason = reason + "; latest failure: " + failure
    }
    actions.push({
      id: "a1",
      description: "write regression test for " + task_id,
      reason,
      assignee: owner,
    })
  } else if status == "open" {
    let mut reason = "task " + task_id + " has no blocking observation"
    if agent_id != "" {
      reason = reason + " for " + agent_id
    }
    actions.push({
      id: "a1",
      description: "start work on " + task_id,
      reason,
      assignee: owner,
    })
  }
  Ok(actions)
}
