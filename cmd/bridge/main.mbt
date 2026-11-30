///|
fn jstr(value : String) -> @json.Json {
  @json.Json::string(value)
}

///|
fn jbool(value : Bool) -> @json.Json {
  @json.Json::boolean(value)
}

///|
fn jnum(value : Int32) -> @json.Json {
  @json.Json::number(value.to_double())
}

///|
fn jobj(pairs : Array[(String, @json.Json)]) -> @json.Json {
  let map : Map[String, @json.Json] = Map([])
  for pair in pairs {
    map.set(pair.0, pair.1)
  }
  @json.Json::object(map)
}

///|
fn jarr(items : Array[@json.Json]) -> @json.Json {
  @json.Json::array(items)
}

///|
fn jopt(value : String?) -> @json.Json {
  match value {
    Some(text) => jstr(text)
    None => @json.Json::null()
  }
}

///|
fn field_string(input : @json.Json, key : String) -> String {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
fn field_bool(input : @json.Json, key : String) -> Bool {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(True) => true
        Some(False) => false
        _ => false
      }
    _ => false
  }
}

///|
fn field_int(input : @json.Json, key : String) -> Int32 {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Number(number, ..)) => number.to_int()
        _ => 0
      }
    _ => 0
  }
}

///|
fn field_strings(input : @json.Json, key : String) -> Array[String] {
  let result : Array[String] = []
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Array(items)) =>
          for item in items {
            match item {
              String(text) => result.push(text)
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  result
}

///|
fn field_optional(input : @json.Json, key : String) -> String? {
  let value = field_string(input, key)
  if value.is_blank() {
    None
  } else {
    Some(value)
  }
}

///|
fn error_json(code : String) -> String {
  jobj([("ok", jbool(false)), ("code", jstr(code))]).stringify()
}

///|
fn open_box(
  task_id : String,
  agent_id : String,
  data : String,
) -> Result[@loomdb.Box, @loomdb.LoomError] {
  if data.is_blank() {
    @loomdb.create_box(task_id, agent_id~)
  } else {
    @loomdb.import_events_jsonl(data, task_id, agent_id~)
  }
}

///|
fn apply_ops(
  box : @loomdb.Box,
  task_id : String,
  ops : @json.Json,
) -> Result[Unit, @loomdb.LoomError] {
  let items = match ops {
    Array(value) => value
    _ => []
  }
  for item in items {
    let op = field_string(item, "op")
    if op == "set_task" {
      match
        box.set_task(
          task_id,
          field_string(item, "field"),
          field_string(item, "value"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "put_fact" {
      let source = field_optional(item, "source")
      match
        box.put_fact(
          field_string(item, "subject"),
          field_string(item, "predicate"),
          field_string(item, "object"),
          source?,
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "retract_fact" {
      match
        box.retract_fact(
          field_string(item, "subject"),
          field_string(item, "predicate"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_observation" {
      match
        box.add_observation(
          field_string(item, "tool"),
          field_string(item, "status"),
          field_string(item, "summary"),
          output_ref=field_string(item, "outputRef"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_decision" {
      let supersedes = field_optional(item, "supersedes")
      match
        box.add_decision(
          field_string(item, "question"),
          field_string(item, "choice"),
          field_string(item, "rationale"),
          supersedes?,
          depends_on=field_strings(item, "dependsOn"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_artifact" {
      match
        box.add_artifact(
          field_string(item, "name"),
          field_string(item, "uri"),
          field_string(item, "contentHash"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_policy" {
      match
        box.set_policy(
          field_string(item, "key"),
          field_string(item, "value"),
          field_bool(item, "enabled"),
          scope=if field_string(item, "scope").is_blank() {
            "box"
          } else {
            field_string(item, "scope")
          },
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_permission" {
      match
        box.set_permission(
          field_string(item, "agent"),
          field_string(item, "access"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_sensitive" {
      match
        box.set_sensitive(
          field_string(item, "field"),
          field_bool(item, "sensitive"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "increment" {
      let amount = field_int(item, "amount")
      let result = if amount > 0 {
        box.increment(field_string(item, "counter"), amount~)
      } else {
        box.increment(field_string(item, "counter"))
      }
      match result {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else {
      return Err(@loomdb.InvalidEvent)
    }
  }
  Ok(())
}

///|
fn fact_json(fact : @loomdb.FactView) -> @json.Json {
  jobj([
    ("subject", jstr(fact.subject)),
    ("predicate", jstr(fact.predicate)),
    ("object", jstr(fact.object)),
    ("eventId", jstr(fact.event_id)),
    ("source", jopt(fact.source)),
    ("confidence", jopt(fact.confidence_display)),
  ])
}

///|
fn decision_json(decision : @loomdb.DecisionView) -> @json.Json {
  let dependencies = decision.depends_on.map(fn(value) { jstr(value) })
  jobj([
    ("id", jstr(decision.id)),
    ("question", jstr(decision.question)),
    ("choice", jstr(decision.choice)),
    ("rationale", jstr(decision.rationale)),
    ("supersedes", jopt(decision.supersedes)),
    ("supersededBy", jopt(decision.superseded_by)),
    ("dependsOn", jarr(dependencies)),
  ])
}

///|
fn observation_json(observation : @loomdb.ObservationView) -> @json.Json {
  jobj([
    ("id", jstr(observation.id)),
    ("tool", jstr(observation.tool)),
    ("status", jstr(observation.status)),
    ("summary", jstr(observation.summary)),
    ("taskId", jstr(observation.task_id)),
    ("outputRef", jopt(observation.output_ref)),
  ])
}

///|
fn artifact_json(artifact : @loomdb.ArtifactView) -> @json.Json {
  jobj([
    ("id", jstr(artifact.id)),
    ("name", jstr(artifact.name)),
    ("uri", jstr(artifact.uri)),
    ("contentHash", jstr(artifact.content_hash)),
  ])
}

///|
fn policy_json(policy : @loomdb.PolicyView) -> @json.Json {
  jobj([
    ("scope", jstr(policy.scope)),
    ("key", jstr(policy.key)),
    ("value", jstr(policy.value)),
    ("enabled", jbool(policy.enabled)),
  ])
}

///|
fn field_json(field : @loomdb.FieldView) -> @json.Json {
  jobj([
    ("field", jstr(field.field)),
    ("value", jstr(field.value)),
    ("eventId", jstr(field.event_id)),
  ])
}

///|
fn context_json(pack : @loomdb.ContextPack) -> @json.Json {
  jobj([
    ("taskId", jstr(pack.task_id)),
    ("agentId", jstr(pack.agent_id)),
    ("asOf", jstr(pack.as_of)),
    ("sort", jstr(pack.sort)),
    ("template", jopt(pack.template)),
    ("status", jstr(pack.status)),
    ("owner", jopt(pack.owner)),
    ("priority", jopt(pack.priority)),
    (
      "slots",
      jarr(
        pack.slots.map(fn(slot) {
          jobj([("kind", jstr(slot.kind)), ("name", jstr(slot.name))])
        }),
      ),
    ),
    ("fields", jarr(pack.fields.map(field_json))),
    ("facts", jarr(pack.facts.map(fact_json))),
    (
      "currentDecision",
      match pack.current_decision {
        Some(decision) => decision_json(decision)
        None => @json.Json::null()
      },
    ),
    ("decisions", jarr(pack.decisions.map(decision_json))),
    ("observations", jarr(pack.observations.map(observation_json))),
    ("artifacts", jarr(pack.artifacts.map(artifact_json))),
    ("policies", jarr(pack.policies.map(policy_json))),
    ("blockedReasons", jarr(pack.blocked_reasons.map(jstr))),
  ])
}

///|
fn action_json(action : @loomdb.Action) -> @json.Json {
  jobj([
    ("id", jstr(action.id)),
    ("description", jstr(action.description)),
    ("reason", jstr(action.reason)),
    ("assignee", jopt(action.assignee)),
    ("key", jstr(action.key)),
    ("priority", jstr(action.priority)),
    ("status", jstr(action.status)),
    ("dependsOn", jarr(action.depends_on.map(jstr))),
    ("requiresApproval", jbool(action.requires_approval)),
    ("retryPlan", jarr(action.retry_plan.map(jstr))),
  ])
}

///|
fn chain_json(chain : Array[@loomdb.ExplanationStep]) -> @json.Json {
  jarr(
    chain.map(fn(step) {
      jobj([
        ("kind", jstr(step.kind)),
        ("id", jstr(step.id)),
        ("text", jstr(step.text)),
        ("rationale", jopt(step.rationale)),
      ])
    }),
  )
}

///|
fn explanation_json(explanation : @loomdb.Explanation) -> @json.Json {
  jobj([
    ("taskId", jstr(explanation.task_id)),
    ("field", jstr(explanation.field)),
    ("value", jopt(explanation.value)),
    ("chain", chain_json(explanation.chain)),
  ])
}

///|
fn health_json(report : @loomdb.HealthReport) -> @json.Json {
  jobj([
    ("contradictions", jnum(report.contradictions)),
    ("staleDecisions", jnum(report.stale_decisions)),
    ("unlinkedObservations", jnum(report.unlinked_observations)),
  ])
}

///|
fn timeline_json(entry : @loomdb.TimelineEntry) -> @json.Json {
  jobj([
    ("position", jnum(entry.position)),
    ("eventId", jstr(entry.event_id)),
    ("clock", jnum(entry.clock)),
    ("author", jstr(entry.author)),
    ("kind", jstr(entry.kind)),
    ("summary", jstr(entry.summary)),
  ])
}

///|
fn edge_json(edge : @loomdb.CausalEdge) -> @json.Json {
  jobj([
    ("from", jstr(edge.from)),
    ("to", jstr(edge.to)),
    ("relation", jstr(edge.relation)),
  ])
}

///|
fn run(input : @json.Json) -> Result[@json.Json, @loomdb.LoomError] {
  let op = field_string(input, "op")
  let task_id = field_string(input, "taskId")
  let agent_id = field_string(input, "agentId")
  let data = field_string(input, "data")
  let box = match open_box(task_id, agent_id, data) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if op == "apply" {
    let ops = match input {
      Object(map) =>
        match map.get("ops") {
          Some(value) => value
          None => @json.Json::array([])
        }
      _ => @json.Json::array([])
    }
    match apply_ops(box, task_id, ops) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    Ok(
      jobj([
        ("ok", jbool(true)),
        ("stateHash", jstr(box.state_hash())),
        ("events", jstr(box.export_events_jsonl())),
      ]),
    )
  } else if op == "events" {
    Ok(
      jobj([
        ("ok", jbool(true)),
        ("stateHash", jstr(box.state_hash())),
        ("events", jstr(box.export_events_jsonl())),
      ]),
    )
  } else if op == "context" {
    let as_of = field_optional(input, "asOf")
    let view = field_optional(input, "view")
    let sort = field_optional(input, "sort")
    match box.context(agent_id, task_id, as_of?, view?, sort?) {
      Ok(pack) =>
        Ok(jobj([("ok", jbool(true)), ("context", context_json(pack))]))
      Err(error) => Err(error)
    }
  } else if op == "why" {
    match box.why(task_id, field_string(input, "field")) {
      Ok(explanation) =>
        Ok(jobj([("ok", jbool(true)), ("why", explanation_json(explanation))]))
      Err(error) => Err(error)
    }
  } else if op == "next" {
    match box.next(agent_id, task_id) {
      Ok(actions) =>
        Ok(
          jobj([
            ("ok", jbool(true)),
            ("actions", jarr(actions.map(action_json))),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "health" {
    Ok(jobj([("ok", jbool(true)), ("health", health_json(box.health()))]))
  } else if op == "timeline" {
    Ok(
      jobj([
        ("ok", jbool(true)),
        ("timeline", jarr(box.timeline().map(timeline_json))),
      ]),
    )
  } else if op == "causal" {
    Ok(
      jobj([
        ("ok", jbool(true)),
        ("edges", jarr(box.causal_graph().map(edge_json))),
      ]),
    )
  } else if op == "audit" {
    Ok(jobj([("ok", jbool(true)), ("audit", jstr(box.export_audit()))]))
  } else if op == "merge" {
    let other_data = field_string(input, "otherData")
    let other = match open_box(task_id, agent_id, other_data) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    match @loomdb.merge_to_box(box, other) {
      Ok(merged) =>
        Ok(
          jobj([
            ("ok", jbool(true)),
            ("stateHash", jstr(merged.state_hash())),
            ("events", jstr(merged.export_events_jsonl())),
          ]),
        )
      Err(error) => Err(error)
    }
  } else {
    Err(@loomdb.InvalidEvent)
  }
}

///|
fn main {
  let args = @env.args()
  if args.length() <= 1 {
    println(error_json("E_MISSING_COMMAND"))
    return
  }
  let input = @json.parse(args[1]) catch {
    _ => {
      println(error_json("E_INVALID_JSON"))
      return
    }
  }
  match run(input) {
    Ok(value) => println(value.stringify())
    Err(error) => println(error_json(error.code()))
  }
}
