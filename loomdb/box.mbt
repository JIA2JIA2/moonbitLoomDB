///|
struct FactState {
  object : String
  event_id : String
  retracted : Bool
  valid_from : String?
  valid_to : String?
  source : String?
  confidence : Double?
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
  depends_on : Array[String]
}

///|
struct ObservationState {
  id : String
  tool : String
  status : String
  summary : String
  task_id : String
  output_ref : String?
}

///|
struct ArtifactState {
  id : String
  name : String
  uri : String
  content_hash : String
}

///|
struct PolicyState {
  scope : String
  key : String
  value : String
  enabled : Bool
}

///|
struct ActionState {
  id : String
  key : String
  description : String
  priority : String
  depends_on : Array[String]
  requires_approval : Bool
  retry_delay : Int32
  retry_max : Int32
  attempts : Int32
  status : String
  observation_id : String
  plan_id : String
}

///|
struct DependencyState {
  event_id : String
}

///|
struct BoxBase {
  events_dropped : Int32
  last_event_id : String
  clock : Int32
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
}

///|
pub struct Box {
  task_id : String
  agent_id : String
  mut template : String?
  mut slots : Array[BoxSlot]
  mut clock : Int32
  mut events : Array[Event]
  mut base : BoxBase?
  mut now : String
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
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
    base: None,
    now: "9999-12-31",
    facts: Map([]),
    tasks: Map([]),
    decisions: Map([]),
    decision_ids: [],
    observations: Map([]),
    observation_ids: [],
    artifacts: Map([]),
    artifact_ids: [],
    policies: Map([]),
    actions: Map([]),
    action_ids: [],
    merge_strategies: Map([]),
    permissions: Map([]),
    field_visibility: Map([]),
    sensitive_fields: Map([]),
    integrity_ledger: None,
    dependencies: Map([]),
  }
}

///|
fn copy_facts(source : Map[String, FactState]) -> Map[String, FactState] {
  let result : Map[String, FactState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, {
          object: value.object,
          event_id: value.event_id,
          retracted: value.retracted,
          valid_from: value.valid_from,
          valid_to: value.valid_to,
          source: value.source,
          confidence: value.confidence,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_fields(source : Map[String, FieldState]) -> Map[String, FieldState] {
  let result : Map[String, FieldState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, { value: value.value, event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_tasks(
  source : Map[String, Map[String, FieldState]],
) -> Map[String, Map[String, FieldState]] {
  let result : Map[String, Map[String, FieldState]] = Map([])
  for task_id in source.keys() {
    match source.get(task_id) {
      Some(fields) => result.set(task_id, copy_fields(fields))
      None => ()
    }
  }
  result
}

///|
fn copy_dependencies(
  source : Map[String, DependencyState],
) -> Map[String, DependencyState] {
  let result : Map[String, DependencyState] = Map([])
  for dependency in source.keys() {
    match source.get(dependency) {
      Some(value) => result.set(dependency, { event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_decisions(
  source : Map[String, DecisionState],
) -> Map[String, DecisionState] {
  let result : Map[String, DecisionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          question: value.question,
          choice: value.choice,
          rationale: value.rationale,
          supersedes: value.supersedes,
          superseded_by: value.superseded_by,
          depends_on: value.depends_on.copy(),
        })
      None => ()
    }
  }
  result
}

///|
fn copy_observations(
  source : Map[String, ObservationState],
) -> Map[String, ObservationState] {
  let result : Map[String, ObservationState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: value.task_id,
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_artifacts(
  source : Map[String, ArtifactState],
) -> Map[String, ArtifactState] {
  let result : Map[String, ArtifactState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          name: value.name,
          uri: value.uri,
          content_hash: value.content_hash,
        })
      None => ()
    }
  }
  result
}

///|
fn policy_storage_key(scope : String, key : String) -> String {
  scope + "\u{1f}" + key
}

///|
fn copy_policies(source : Map[String, PolicyState]) -> Map[String, PolicyState] {
  let result : Map[String, PolicyState] = Map([])
  for storage_key in source.keys() {
    match source.get(storage_key) {
      Some(value) =>
        result.set(storage_key, {
          scope: value.scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_actions(source : Map[String, ActionState]) -> Map[String, ActionState] {
  let result : Map[String, ActionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          key: value.key,
          description: value.description,
          priority: value.priority,
          depends_on: value.depends_on.copy(),
          requires_approval: value.requires_approval,
          retry_delay: value.retry_delay,
          retry_max: value.retry_max,
          attempts: value.attempts,
          status: value.status,
          observation_id: value.observation_id,
          plan_id: value.plan_id,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_strategies(source : Map[String, String]) -> Map[String, String] {
  let result : Map[String, String] = Map([])
  for field in source.keys() {
    match source.get(field) {
      Some(value) => result.set(field, value)
      None => ()
    }
  }
  result
}

///|
fn copy_bool_map(source : Map[String, Bool]) -> Map[String, Bool] {
  let result : Map[String, Bool] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) => result.set(key, value)
      None => ()
    }
  }
  result
}

///|
fn BoxBase::copy(self : BoxBase) -> BoxBase {
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    facts: copy_facts(self.facts),
    tasks: copy_tasks(self.tasks),
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations: copy_observations(self.observations),
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies: copy_policies(self.policies),
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn BoxBase::fork(
  self : BoxBase,
  old_task_id : String,
  new_task_id : String,
) -> BoxBase {
  let tasks : Map[String, Map[String, FieldState]] = Map([])
  for task_id in self.tasks.keys() {
    let key = if task_id == old_task_id { new_task_id } else { task_id }
    match self.tasks.get(task_id) {
      Some(fields) => tasks.set(key, copy_fields(fields))
      None => ()
    }
  }
  let policies : Map[String, PolicyState] = Map([])
  for storage_key in self.policies.keys() {
    match self.policies.get(storage_key) {
      Some(value) => {
        let scope = if value.scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          value.scope
        }
        policies.set(policy_storage_key(scope, value.key), {
          scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      }
      None => ()
    }
  }
  let observations : Map[String, ObservationState] = Map([])
  for id in self.observations.keys() {
    match self.observations.get(id) {
      Some(value) =>
        observations.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: if value.task_id == old_task_id {
            new_task_id
          } else {
            value.task_id
          },
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    facts: copy_facts(self.facts),
    tasks,
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations,
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies,
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn action_depends(csv : String) -> Array[String] {
  let result : Array[String] = []
  for part in csv.split(",") {
    let value = part.to_owned()
    if !value.is_blank() {
      result.push(value)
    }
  }
  result
}

///|
fn Box::rebuild(self : Box) -> Unit {
  self.facts.clear()
  self.tasks.clear()
  self.decisions.clear()
  self.decision_ids.clear()
  self.observations.clear()
  self.observation_ids.clear()
  self.artifacts.clear()
  self.artifact_ids.clear()
  self.policies.clear()
  self.actions.clear()
  self.action_ids.clear()
  self.merge_strategies.clear()
  self.permissions.clear()
  self.field_visibility.clear()
  self.sensitive_fields.clear()
  self.integrity_ledger = None
  self.dependencies.clear()
  match self.base {
    Some(base) => {
      for key in base.facts.keys() {
        match base.facts.get(key) {
          Some(value) =>
            self.facts.set(key, {
              object: value.object,
              event_id: value.event_id,
              retracted: value.retracted,
              valid_from: value.valid_from,
              valid_to: value.valid_to,
              source: value.source,
              confidence: value.confidence,
            })
          None => ()
        }
      }
      for dependency in base.dependencies.keys() {
        match base.dependencies.get(dependency) {
          Some(value) =>
            self.dependencies.set(dependency, { event_id: value.event_id, })
          None => ()
        }
      }
      for task_id in base.tasks.keys() {
        match base.tasks.get(task_id) {
          Some(fields) => self.tasks.set(task_id, copy_fields(fields))
          None => ()
        }
      }
      for id in base.decision_ids {
        match base.decisions.get(id) {
          Some(value) =>
            self.decisions.set(id, {
              id: value.id,
              question: value.question,
              choice: value.choice,
              rationale: value.rationale,
              supersedes: value.supersedes,
              superseded_by: value.superseded_by,
              depends_on: value.depends_on.copy(),
            })
          None => ()
        }
        self.decision_ids.push(id)
      }
      for id in base.observation_ids {
        match base.observations.get(id) {
          Some(value) =>
            self.observations.set(id, {
              id: value.id,
              tool: value.tool,
              status: value.status,
              summary: value.summary,
              task_id: value.task_id,
              output_ref: value.output_ref,
            })
          None => ()
        }
        self.observation_ids.push(id)
      }
      for id in base.artifact_ids {
        match base.artifacts.get(id) {
          Some(value) =>
            self.artifacts.set(id, {
              id: value.id,
              name: value.name,
              uri: value.uri,
              content_hash: value.content_hash,
            })
          None => ()
        }
        self.artifact_ids.push(id)
      }
      for storage_key in base.policies.keys() {
        match base.policies.get(storage_key) {
          Some(value) =>
            self.policies.set(storage_key, {
              scope: value.scope,
              key: value.key,
              value: value.value,
              enabled: value.enabled,
            })
          None => ()
        }
      }
      for field in base.merge_strategies.keys() {
        match base.merge_strategies.get(field) {
          Some(value) => self.merge_strategies.set(field, value)
          None => ()
        }
      }
      for agent in base.permissions.keys() {
        match base.permissions.get(agent) {
          Some(value) => self.permissions.set(agent, value)
          None => ()
        }
      }
      for key in base.field_visibility.keys() {
        match base.field_visibility.get(key) {
          Some(value) => self.field_visibility.set(key, value)
          None => ()
        }
      }
      for field in base.sensitive_fields.keys() {
        match base.sensitive_fields.get(field) {
          Some(value) => self.sensitive_fields.set(field, value)
          None => ()
        }
      }
      match base.integrity_ledger {
        Some(value) => self.integrity_ledger = Some(value)
        None => ()
      }
      for id in base.action_ids {
        match base.actions.get(id) {
          Some(value) =>
            self.actions.set(id, {
              id: value.id,
              key: value.key,
              description: value.description,
              priority: value.priority,
              depends_on: value.depends_on.copy(),
              requires_approval: value.requires_approval,
              retry_delay: value.retry_delay,
              retry_max: value.retry_max,
              attempts: value.attempts,
              status: value.status,
              observation_id: value.observation_id,
              plan_id: value.plan_id,
            })
          None => ()
        }
        self.action_ids.push(id)
      }
    }
    None => ()
  }
  let ordered = sorted_events(self.events)
  let dependency_links : Array[(String, String)] = []
  for event in ordered {
    match event.kind {
      FactSet(
        subject,
        predicate,
        object,
        valid_from,
        valid_to,
        source,
        confidence,
      ) => {
        let key = subject + "\u{1f}" + predicate
        self.facts.set(key, {
          object,
          event_id: event.id,
          retracted: false,
          valid_from,
          valid_to,
          source,
          confidence,
        })
      }
      DependencyAdded(_, dependency) =>
        self.dependencies.set(dependency, { event_id: event.id, })
      DependencyRemoved(_, dependency) => self.dependencies.remove(dependency)
      FactRetracted(subject, predicate) => {
        let key = subject + "\u{1f}" + predicate
        let previous = self.facts.get(key)
        self.facts.set(key, {
          object: "",
          event_id: event.id,
          retracted: true,
          valid_from: None,
          valid_to: None,
          source: match previous {
            Some(state) => state.source
            None => None
          },
          confidence: match previous {
            Some(state) => state.confidence
            None => None
          },
        })
      }
      TaskFieldSet(task_id, field, value) => {
        let fields = self.tasks.get_or_init(task_id, fn() {
          let inner : Map[String, FieldState] = Map([])
          inner
        })
        let is_counter = match self.merge_strategies.get(field) {
          Some(strategy) => strategy == "counter"
          None => false
        }
        if is_counter {
          let previous = match fields.get(field) {
            Some(state) => parse_int(state.value).unwrap_or(0)
            None => 0
          }
          let increment = parse_int(value).unwrap_or(0)
          fields.set(field, {
            value: (previous + increment).to_string(),
            event_id: event.id,
          })
        } else {
          fields.set(field, { value, event_id: event.id, })
        }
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
          depends_on: [],
        })
      }
      DecisionDepends(decision_id, dependency) =>
        dependency_links.push((decision_id, dependency))
      ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
        if !self.observations.contains(id) {
          self.observation_ids.push(id)
        }
        self.observations.set(id, {
          id,
          tool,
          status,
          summary,
          task_id,
          output_ref,
        })
      }
      ArtifactAdded(id, name, uri, content_hash) =>
        if self.artifact_by_hash(content_hash) is None {
          if !self.artifacts.contains(id) {
            self.artifact_ids.push(id)
          }
          self.artifacts.set(id, { id, name, uri, content_hash, })
        }
      PolicySet(scope, key, value, enabled) =>
        self.policies.set(policy_storage_key(scope, key), {
          scope,
          key,
          value,
          enabled,
        })
      ActionStateSet(
        id,
        key,
        description,
        priority,
        depends_display,
        requires_approval,
        retry_delay,
        retry_max,
        attempts,
        status,
        observation_id,
        plan_id,
      ) => {
        if !self.actions.contains(id) {
          self.action_ids.push(id)
        }
        self.actions.set(id, {
          id,
          key,
          description,
          priority,
          depends_on: action_depends(depends_display),
          requires_approval,
          retry_delay,
          retry_max,
          attempts,
          status,
          observation_id,
          plan_id,
        })
      }
      MergeStrategySet(field, strategy) =>
        self.merge_strategies.set(field, strategy)
      SecuritySet(category, target, detail, value) =>
        if category == "permission" {
          self.permissions.set(target, value)
        } else if category == "visibility" {
          self.field_visibility.set(target + "\u{1f}" + detail, value == "1")
        } else if category == "sensitive" {
          self.sensitive_fields.set(target, value == "1")
        } else if category == "seal" {
          self.integrity_ledger = Some(value)
        }
    }
  }
  for link in dependency_links {
    let (decision_id, dependency) = link
    match self.decisions.get(decision_id) {
      Some(decision) =>
        if !decision.depends_on.contains(dependency) {
          decision.depends_on.push(dependency)
        }
      None => ()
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
  copy.base = match self.base {
    Some(base) => Some(base.copy())
    None => None
  }
  copy.now = self.now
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
  sorted_events(self.events)
}

///|
pub fn Box::event_count(self : Box) -> Int32 {
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  dropped + self.events.length()
}

///|
pub fn Box::stored_event_count(self : Box) -> Int32 {
  self.events.length()
}

///|
fn digit_at(value : String, index : Int32) -> Int32? {
  match value.get_char(index) {
    Some(char) =>
      if char.is_ascii_digit() {
        Some(char.to_int() - '0'.to_int())
      } else {
        None
      }
    None => None
  }
}

///|
fn valid_date(value : String) -> Bool {
  if value.length() != 10 {
    return false
  }
  if value.get_char(4) != Some('-') || value.get_char(7) != Some('-') {
    return false
  }
  let month_high = match digit_at(value, 5) {
    Some(digit) => digit
    None => return false
  }
  let month_low = match digit_at(value, 6) {
    Some(digit) => digit
    None => return false
  }
  let day_high = match digit_at(value, 8) {
    Some(digit) => digit
    None => return false
  }
  let day_low = match digit_at(value, 9) {
    Some(digit) => digit
    None => return false
  }
  for index in [0, 1, 2, 3] {
    match digit_at(value, index) {
      Some(_) => ()
      None => return false
    }
  }
  let month = month_high * 10 + month_low
  let day = day_high * 10 + day_low
  month >= 1 && month <= 12 && day >= 1 && day <= 31
}

///|
fn valid_confidence(confidence : Double?) -> Bool {
  match confidence {
    Some(value) => value.is_finite() && value >= 0.0 && value <= 1.0
    None => true
  }
}

///|
fn valid_fact_range(valid_from : String?, valid_to : String?) -> Bool {
  let start = match valid_from {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  let end = match valid_to {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  if !start || !end {
    return false
  }
  match valid_from {
    Some(from) =>
      match valid_to {
        Some(to) => from <= to
        None => true
      }
    None => true
  }
}

///|
pub fn Box::put_fact(
  self : Box,
  subject : String,
  predicate : String,
  object : String,
  valid_from? : String,
  valid_to? : String,
  source? : String,
  confidence? : Double,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  if object.is_blank() {
    return Err(EmptyObject)
  }
  let from = match valid_from {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  let to = match valid_to {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  match from {
    Some(start) =>
      match to {
        Some(end) => if start > end { return Err(InvalidDate) }
        None => ()
      }
    None => ()
  }
  let effective_source = match source {
    Some(value) => if value.is_blank() { self.agent_id } else { value }
    None => self.agent_id
  }
  let confidence_value = match confidence {
    Some(value) =>
      if !valid_confidence(Some(value)) {
        return Err(InvalidConfidence)
      } else {
        Some(value)
      }
    None => None
  }
  Ok(
    self.append(
      FactSet(
        subject,
        predicate,
        object,
        from,
        to,
        Some(effective_source),
        confidence_value,
      ),
    ),
  )
}

///|
pub fn Box::now(self : Box) -> String {
  self.now
}

///|
pub fn Box::set_now(self : Box, date : String) -> Result[Unit, LoomError] {
  if !valid_date(date) {
    return Err(InvalidDate)
  }
  self.now = date
  Ok(())
}

///|
pub fn Box::retract_fact(
  self : Box,
  subject : String,
  predicate : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  Ok(self.append(FactRetracted(subject, predicate)))
}

///|
pub fn Box::add_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyAdded(task_id, dependency)))
}

///|
pub fn Box::remove_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyRemoved(task_id, dependency)))
}

///|
pub fn Box::dependencies(self : Box) -> Array[String] {
  let result = Array::from_iter(self.dependencies.keys())
  result.sort_by(fn(a, b) { a.compare(b) })
  result
}

///|
pub fn Box::set_task(
  self : Box,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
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
  depends_on? : Array[String],
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if question.is_blank() {
    return Err(EmptyQuestion)
  }
  if choice.is_blank() {
    return Err(EmptyChoice)
  }
  let dependencies : Array[String] = depends_on.unwrap_or([])
  for dependency in dependencies {
    if dependency.is_blank() {
      return Err(EmptyDependency)
    }
  }
  let next_clock = self.clock + 1
  let id = "decision:d" + next_clock.to_string()
  for dependency in dependencies {
    if decision_would_cycle(self, id, dependency) {
      return Err(DecisionCycle)
    }
  }
  let decision = self.append(
    DecisionAdded(id, question, choice, rationale, supersedes),
  )
  for dependency in dependencies {
    let _ = self.append(DecisionDepends(id, dependency))
  }
  Ok(decision)
}

///|
pub fn Box::link_decision(
  self : Box,
  decision_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if !self.decisions.contains(decision_id) {
    return Err(DecisionNotFound)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  if decision_would_cycle(self, decision_id, dependency) {
    return Err(DecisionCycle)
  }
  Ok(self.append(DecisionDepends(decision_id, dependency)))
}

///|
fn normalized_output_ref(output_ref : String?) -> String? {
  match output_ref {
    Some(value) => if value.is_blank() { None } else { Some(value) }
    None => None
  }
}

///|
pub fn Box::add_observation(
  self : Box,
  tool : String,
  status : String,
  summary : String,
  task_id? : String,
  output_ref? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let task = task_id.unwrap_or(self.task_id)
  if task != self.task_id {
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
  Ok(
    self.append(
      ObservationAdded(
        id,
        tool,
        status,
        summary,
        task,
        normalized_output_ref(output_ref),
      ),
    ),
  )
}

///|
pub fn Box::add_observations(
  self : Box,
  observations : Array[ObservationInput],
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  for observation in observations {
    if observation.tool.is_blank() {
      return Err(EmptyTool)
    }
    if observation.status.is_blank() {
      return Err(EmptyStatus)
    }
    if observation.summary.is_blank() {
      return Err(EmptySummary)
    }
    let task = observation.task_ref.unwrap_or(self.task_id)
    if task != self.task_id {
      return Err(TaskMismatch)
    }
  }
  let events : Array[Event] = []
  for observation in observations {
    let task = observation.task_ref.unwrap_or(self.task_id)
    let next_clock = self.clock + 1
    let id = "o" + next_clock.to_string()
    events.push(
      self.append(
        ObservationAdded(
          id,
          observation.tool,
          observation.status,
          observation.summary,
          task,
          normalized_output_ref(observation.output_ref),
        ),
      ),
    )
  }
  Ok(events)
}

///|
fn Box::artifact_by_hash(self : Box, content_hash : String) -> ArtifactState? {
  for id in self.artifact_ids {
    match self.artifacts.get(id) {
      Some(value) =>
        if value.content_hash == content_hash {
          return Some(value)
        }
      None => ()
    }
  }
  None
}

///|
pub fn Box::add_artifact(
  self : Box,
  name : String,
  uri : String,
  content_hash : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if name.is_blank() {
    return Err(EmptyArtifactName)
  }
  if uri.is_blank() {
    return Err(EmptyArtifactUri)
  }
  if content_hash.is_blank() {
    return Err(EmptyContentHash)
  }
  let next_clock = self.clock + 1
  let id = "artifact:a" + next_clock.to_string()
  Ok(self.append(ArtifactAdded(id, name, uri, content_hash)))
}

///|
pub fn Box::set_policy(
  self : Box,
  key : String,
  value : String,
  enabled : Bool,
  scope? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let effective_scope = scope.unwrap_or("box")
  if effective_scope.is_blank() {
    return Err(EmptyPolicyScope)
  }
  if key.is_blank() {
    return Err(EmptyPolicyKey)
  }
  if value.is_blank() {
    return Err(EmptyPolicyValue)
  }
  Ok(self.append(PolicySet(effective_scope, key, value, enabled)))
}

///|
pub fn Box::disable_policy(
  self : Box,
  key : String,
  value : String,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  self.set_policy(key, value, false, scope=effective_scope)
}

///|
fn valid_event(event : Event) -> Bool {
  let kind_valid = match event.kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) =>
      !subject.is_blank() &&
      !predicate.is_blank() &&
      !object.is_blank() &&
      valid_fact_range(valid_from, valid_to) &&
      (match source {
        Some(value) => !value.is_blank()
        None => true
      }) &&
      valid_confidence(confidence)
    FactRetracted(subject, predicate) =>
      !subject.is_blank() && !predicate.is_blank()
    DependencyAdded(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DependencyRemoved(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DecisionDepends(decision_id, dependency) =>
      !decision_id.is_blank() && !dependency.is_blank()
    ArtifactAdded(id, name, uri, content_hash) =>
      !id.is_blank() &&
      !name.is_blank() &&
      !uri.is_blank() &&
      !content_hash.is_blank()
    PolicySet(scope, key, value, _) =>
      !scope.is_blank() && !key.is_blank() && !value.is_blank()
    MergeStrategySet(field, strategy) =>
      !field.is_blank() && !strategy.is_blank()
    SecuritySet(category, target, _, value) =>
      (
        category == "permission" ||
        category == "visibility" ||
        category == "sensitive" ||
        category == "seal"
      ) &&
      (category == "seal" || (!target.is_blank() && !value.is_blank()))
    ActionStateSet(
      id,
      key,
      description,
      priority,
      _,
      _,
      delay,
      maximum,
      attempts,
      status,
      _,
      _,
    ) =>
      !id.is_blank() &&
      !key.is_blank() &&
      !description.is_blank() &&
      !priority.is_blank() &&
      delay >= 0 &&
      maximum >= 0 &&
      attempts >= 0 &&
      (
        status == "pending" ||
        status == "approved" ||
        status == "done" ||
        status == "failed"
      )
    _ => true
  }
  !event.author.is_blank() &&
  event.clock > 0 &&
  event.id == event.author + "#" + event.clock.to_string() &&
  kind_valid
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
  if b.base is Some(_) {
    return Err(CompactedSource)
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
fn rewrite_event_for_task(
  event : Event,
  old_task_id : String,
  new_task_id : String,
) -> Event {
  let kind = match event.kind {
    TaskFieldSet(_, field, value) => TaskFieldSet(new_task_id, field, value)
    ObservationAdded(id, tool, status, summary, _, output_ref) =>
      ObservationAdded(id, tool, status, summary, new_task_id, output_ref)
    DependencyAdded(_, dependency) => DependencyAdded(new_task_id, dependency)
    DependencyRemoved(_, dependency) =>
      DependencyRemoved(new_task_id, dependency)
    PolicySet(scope, key, value, enabled) =>
      PolicySet(
        if scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          scope
        },
        key,
        value,
        enabled,
      )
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
  forked.now = self.now
  forked.base = match self.base {
    Some(base) => Some(base.fork(self.task_id, new_task_id))
    None => None
  }
  let copied : Array[Event] = []
  for event in self.events {
    copied.push(rewrite_event_for_task(event, self.task_id, new_task_id))
  }
  forked.events = copied
  forked.rebuild()
  Ok(forked)
}
