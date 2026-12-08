///|
test "retract observations artifacts decisions and clear task fields" {
  let box = expect(@loomdb.create_box("retract-test", agent_id="agent:planner"))
  let _ = expect(box.set_task("retract-test", "status", "blocked"))
  let blocked = expect(box.context("agent:planner", "retract-test"))
  assert_eq(blocked.status, "blocked")
  let _ = expect(box.clear_task_field("retract-test", "status"))
  let cleared = expect(box.context("agent:planner", "retract-test"))
  assert_eq(cleared.status, "open")

  let observation = expect(box.add_observation("pytest", "pass", "ok"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation")
  }
  assert_eq(
    expect(box.context("agent:planner", "retract-test")).observations.length(),
    1,
  )
  let _ = expect(box.retract_observation(observation_id))
  assert_eq(
    expect(box.context("agent:planner", "retract-test")).observations.length(),
    0,
  )

  let artifact = expect(box.add_artifact("lock", "pnpm-lock.yaml", "sha256:x"))
  let artifact_id = match artifact.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact")
  }
  let _ = expect(box.retract_artifact(artifact_id))
  assert_eq(
    expect(box.context("agent:planner", "retract-test")).artifacts.length(),
    0,
  )

  let decision = expect(box.add_decision("q", "A", "r"))
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision")
  }
  assert_eq(box.list_decisions().length(), 1)
  let _ = expect(box.retract_decision(decision_id))
  assert_eq(box.list_decisions().length(), 0)
}

///|
test "retracted memories survive export and import" {
  let box = expect(
    @loomdb.create_box("retract-export", agent_id="agent:planner"),
  )
  let _ = expect(box.put_fact("repo", "tool", "pnpm"))
  let observation = expect(box.add_observation("pytest", "pass", "ok"))
  let observation_id = match observation.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation")
  }
  let artifact = expect(box.add_artifact("lock", "pnpm-lock.yaml", "sha256:x"))
  let artifact_id = match artifact.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact")
  }
  let decision = expect(box.add_decision("q", "A", "r"))
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision")
  }
  let _ = expect(box.retract_fact("repo", "tool"))
  let _ = expect(box.retract_observation(observation_id))
  let _ = expect(box.retract_artifact(artifact_id))
  let _ = expect(box.retract_decision(decision_id))
  let jsonl = box.export_events_jsonl()
  let restored = expect(
    @loomdb.import_events_jsonl(jsonl, "retract-export", agent_id="agent:copy"),
  )
  assert_eq(restored.state_hash(), box.state_hash())
  assert_eq(restored.list_decisions().length(), 0)
  let context = expect(restored.context("agent:copy", "retract-export"))
  assert_eq(context.observations.length(), 0)
  assert_eq(context.artifacts.length(), 0)
  assert_eq(context.facts.length(), 0)
}

///|
test "merge honors retractions from one agent" {
  let a = expect(@loomdb.create_box("retract-merge", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("retract-merge", agent_id="agent:b"))
  let first = expect(a.add_observation("ci", "fail", "a failed"))
  let first_id = match first.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation")
  }
  let _ = expect(a.retract_observation(first_id))
  let _ = expect(b.add_observation("ci", "pass", "b passed"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let context = expect(merged.context("agent:observer", "retract-merge"))
  assert_eq(context.observations.length(), 1)
  assert_eq(context.observations[0].summary, "b passed")
}
