///|
fn decision_reaches(
  box : Box,
  current : String,
  target : String,
  visited : Map[String, Bool],
) -> Bool {
  if current == target {
    return true
  }
  if visited.contains(current) {
    return false
  }
  visited.set(current, true)
  match box.decision_by_id(current) {
    Some(decision) => {
      for dependency in decision.depends_on {
        if box.decision_by_id(dependency) is Some(_) &&
          decision_reaches(box, dependency, target, visited) {
          return true
        }
      }
      false
    }
    None => false
  }
}

///|
fn decision_would_cycle(
  box : Box,
  decision_id : String,
  dependency : String,
) -> Bool {
  if decision_id == dependency {
    return true
  }
  if box.decision_by_id(dependency) is None {
    return false
  }
  decision_reaches(box, dependency, decision_id, Map([]))
}

///|
fn decision_rationale(decision : DecisionState) -> String? {
  if decision.rationale.is_blank() {
    None
  } else {
    Some(decision.rationale)
  }
}

///|
fn Box::dependency_step(self : Box, dependency : String) -> ExplanationStep {
  match self.decision_by_id(dependency) {
    Some(decision) =>
      return {
        kind: "decision",
        id: dependency,
        text: decision.question + " -> " + decision.choice,
        rationale: decision_rationale(decision),
      }
    None => ()
  }
  let observation_id = if dependency.has_prefix("observation:") {
    dependency[12:].to_owned()
  } else {
    dependency
  }
  match self.observation_by_id(observation_id) {
    Some(observation) =>
      return {
        kind: "observation",
        id: observation_id,
        text: observation_text(observation.summary, observation.output_ref),
        rationale: None,
      }
    None => ()
  }
  match self.artifact_by_id(dependency) {
    Some(artifact) =>
      return {
        kind: "artifact",
        id: dependency,
        text: artifact.name + " (" + artifact.uri + ")",
        rationale: None,
      }
    None => ()
  }
  if dependency.has_prefix("fact:") {
    let reference = dependency[5:].to_owned()
    let parts = Array::from_iter(reference.split("#"))
    if parts.length() >= 2 {
      let subject = parts[0].to_owned()
      let predicate = parts[1].to_owned()
      let key = subject + "\u{1f}" + predicate
      match self.facts.get(key) {
        Some(fact) => {
          let mut text = subject + "=" + fact.object
          if fact.retracted {
            text = text + " (retracted)"
          }
          return { kind: "fact", id: dependency, text, rationale: None, }
        }
        None => ()
      }
    }
  }
  let mut is_task_dependency = self.dependencies.contains(dependency)
  if !is_task_dependency {
    for view in self.dependency_views() {
      if view.dependency == dependency {
        is_task_dependency = true
      }
    }
  }
  if is_task_dependency {
    return {
      kind: "dependency",
      id: dependency,
      text: "task depends on " + dependency,
      rationale: None,
    }
  }
  {
    kind: "missing",
    id: dependency,
    text: "unresolved reference: " + dependency,
    rationale: None,
  }
}

///|
pub fn Box::list_decisions(self : Box) -> Array[DecisionView] {
  self.decision_views()
}

///|
pub fn Box::why_decision(
  self : Box,
  decision_id : String,
) -> Result[DecisionExplanation, LoomError] {
  let state = match self.decision_by_id(decision_id) {
    Some(decision) => decision
    None => return Err(DecisionNotFound)
  }
  let chain : Array[ExplanationStep] = []
  let rationale = decision_rationale(state)
  let mut text = match rationale {
    Some(value) =>
      state.question + " -> " + state.choice + " (reason: " + value + ")"
    None => state.question + " -> " + state.choice
  }
  if !state.depends_on.is_empty() {
    text = text + " (depends on: "
    for index in 0..<state.depends_on.length() {
      if index > 0 {
        text = text + ", "
      }
      text = text + state.depends_on[index]
    }
    text = text + ")"
  }
  chain.push({ kind: "decision", id: state.id, text, rationale, })
  let visited : Map[String, Bool] = Map([])
  visited.set(state.id, true)
  let mut cursor = state.id
  let mut previous = state.supersedes
  let mut previous_done = false
  while !previous_done {
    match previous {
      Some(previous_id) =>
        if visited.contains(previous_id) {
          previous_done = true
        } else {
          visited.set(previous_id, true)
          match self.decision_by_id(previous_id) {
            Some(old) => {
              chain.push({
                kind: "supersedes",
                id: previous_id,
                text: cursor +
                " supersedes " +
                previous_id +
                " (" +
                old.question +
                " -> " +
                old.choice +
                ")",
                rationale: decision_rationale(old),
              })
              cursor = old.id
              previous = old.supersedes
            }
            None => {
              chain.push({
                kind: "missing",
                id: previous_id,
                text: "missing superseded decision: " + previous_id,
                rationale: None,
              })
              previous_done = true
            }
          }
        }
      None => previous_done = true
    }
  }
  let mut cursor2 = state.id
  let mut next = state.superseded_by
  let mut next_done = false
  while !next_done {
    match next {
      Some(next_id) =>
        if visited.contains(next_id) {
          next_done = true
        } else {
          visited.set(next_id, true)
          match self.decision_by_id(next_id) {
            Some(newer) => {
              chain.push({
                kind: "superseded_by",
                id: next_id,
                text: cursor2 +
                " superseded by " +
                next_id +
                " (" +
                newer.question +
                " -> " +
                newer.choice +
                ")",
                rationale: decision_rationale(newer),
              })
              cursor2 = newer.id
              next = newer.superseded_by
            }
            None => {
              chain.push({
                kind: "missing",
                id: next_id,
                text: "missing superseding decision: " + next_id,
                rationale: None,
              })
              next_done = true
            }
          }
        }
      None => next_done = true
    }
  }
  for dependency in state.depends_on {
    chain.push({
      kind: "dependency",
      id: dependency,
      text: state.id + " -> " + dependency,
      rationale: None,
    })
    chain.push(self.dependency_step(dependency))
  }
  Ok({
    id: state.id,
    question: state.question,
    choice: state.choice,
    rationale: state.rationale,
    supersedes: state.supersedes,
    superseded_by: state.superseded_by,
    depends_on: state.depends_on.copy(),
    chain,
  })
}

///|
pub fn Box::decision_history(
  self : Box,
  question : String,
) -> Result[Array[DecisionView], LoomError] {
  if question.is_blank() {
    return Err(EmptyQuestion)
  }
  let views : Array[DecisionView] = []
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(decision) =>
        if decision.question == question {
          views.push(decision.view())
        }
      None => ()
    }
  }
  if views.is_empty() {
    return Err(DecisionNotFound)
  }
  Ok(views)
}

///|
pub fn Box::stale_decisions(self : Box) -> Array[StaleDecision] {
  let reverse_map : Map[String, Array[String]] = Map([])
  for other_id in self.decision_ids {
    match self.decisions.get(other_id) {
      Some(other) =>
        for dep in other.depends_on {
          let refs = reverse_map.get_or_init(dep, fn() {
            let arr : Array[String] = []
            arr
          })
          refs.push(other.id)
        }
      None => ()
    }
  }
  let stale : Array[StaleDecision] = []
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(decision) =>
        match decision.superseded_by {
          Some(replacement) => {
            let referenced_by = match reverse_map.get(decision.id) {
              Some(refs) => refs.copy()
              None => []
            }
            if !referenced_by.is_empty() {
              stale.push({
                id: decision.id,
                superseded_by: replacement,
                referenced_by,
              })
            }
          }
          None => ()
        }
      None => ()
    }
  }
  stale
}
