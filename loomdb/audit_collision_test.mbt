///|
test "audit decisions with same local clock survive merge" {
  let a = expect(@loomdb.create_box("issue-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-audit", agent_id="agent:b"))
  let _ = expect(a.add_decision("q1", "A", "r"))
  let _ = expect(b.add_decision("q2", "B", "r"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(merged.list_decisions().length(), 2)
}

///|
test "audit artifacts with same local clock survive merge" {
  let a = expect(@loomdb.create_box("issue-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-audit", agent_id="agent:b"))
  let _ = expect(a.add_artifact("x", "x.txt", "sha256:a"))
  let _ = expect(b.add_artifact("y", "y.txt", "sha256:b"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(
    expect(merged.context("agent:observer", "issue-audit")).artifacts.length(),
    2,
  )
}

///|
test "audit actions with same local clock survive merge" {
  let a = expect(@loomdb.create_box("issue-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-audit", agent_id="agent:b"))
  let _ = expect(a.add_action("k1", "d1", "P0"))
  let _ = expect(b.add_action("k2", "d2", "P0"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let mut persisted = 0
  for action in merged.actions() {
    if action.key == "k1" || action.key == "k2" {
      persisted = persisted + 1
    }
  }
  assert_eq(persisted, 2)
}

///|
test "audit all entity types converge and survive compact and export" {
  let a = expect(@loomdb.create_box("issue-audit2", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-audit2", agent_id="agent:b"))
  let d1 = expect(a.add_decision("q1", "A", "r"))
  let _ = expect(a.add_artifact("ax", "ax.txt", "sha256:ax"))
  let _ = expect(a.add_action("ka", "da", "P0"))
  let _ = expect(a.add_observation("ta", "pass", "a ok"))
  let _ = expect(b.add_decision("q2", "B", "r"))
  let _ = expect(b.add_artifact("bx", "bx.txt", "sha256:bx"))
  let _ = expect(b.add_action("kb", "db", "P0"))
  let _ = expect(b.add_observation("tb", "fail", "b failed"))

  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  assert_eq(forward.state_hash(), backward.state_hash())
  assert_eq(forward.list_decisions().length(), 2)
  assert_eq(
    expect(forward.context("agent:observer", "issue-audit2")).artifacts.length(),
    2,
  )
  assert_eq(
    expect(forward.context("agent:observer", "issue-audit2")).observations.length(),
    2,
  )
  let mut persisted = 0
  for action in forward.actions() {
    if action.key == "ka" || action.key == "kb" {
      persisted = persisted + 1
    }
  }
  assert_eq(persisted, 2)

  let before_hash = forward.state_hash()
  let _ = expect(forward.compact(at=d1.id))
  assert_eq(forward.state_hash(), before_hash)
  let restored = expect(@loomdb.import_box(forward.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  assert_eq(restored.list_decisions().length(), 2)
  assert_eq(
    expect(restored.context("agent:observer", "issue-audit2")).artifacts.length(),
    2,
  )
  assert_eq(
    expect(restored.context("agent:observer", "issue-audit2")).observations.length(),
    2,
  )
  let packed = expect(
    @loomdb.unpack_box(forward.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.state_hash(), before_hash)
}

///|
test "audit plans from two agents do not merge" {
  let a = expect(@loomdb.create_box("issue-plan-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-plan-audit", agent_id="agent:b"))
  let _ = expect(a.plan("goal a"))
  let _ = expect(b.plan("goal b"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let mut planned = 0
  for action in merged.actions() {
    if action.key.has_prefix("plan:") {
      planned = planned + 1
    }
  }
  assert_eq(planned, 6)
}

///|
test "audit references stay resolvable after collision" {
  let a = expect(@loomdb.create_box("issue-ref-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-ref-audit", agent_id="agent:b"))

  let art_a = expect(a.add_artifact("ax", "ax.txt", "sha256:ax"))
  let art_a_id = match art_a.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let obs_a = expect(
    a.add_observation("ta", "pass", "a ok", output_ref="artifact:" + art_a_id),
  )
  let obs_a_id = match obs_a.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(
    a.add_decision("qa", "A", "r", depends_on=["observation:" + obs_a_id]),
  )
  let act_a1 = expect(a.add_action("ka1", "first", "P0"))
  let act_a1_id = match act_a1.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => abort("expected action event")
  }
  let _ = expect(a.add_action("ka2", "second", "P1", depends_on=[act_a1_id]))

  let art_b = expect(b.add_artifact("bx", "bx.txt", "sha256:bx"))
  let art_b_id = match art_b.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let obs_b = expect(
    b.add_observation(
      "tb",
      "fail",
      "b failed",
      output_ref="artifact:" + art_b_id,
    ),
  )
  let obs_b_id = match obs_b.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let _ = expect(
    b.add_decision("qb", "B", "r", depends_on=["observation:" + obs_b_id]),
  )
  let act_b1 = expect(b.add_action("kb1", "first", "P0"))
  let act_b1_id = match act_b1.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => abort("expected action event")
  }
  let _ = expect(b.add_action("kb2", "second", "P1", depends_on=[act_b1_id]))

  let merged = expect(@loomdb.merge_to_box(a, b))
  let ctx = expect(merged.context("agent:observer", "issue-ref-audit"))
  assert_eq(ctx.artifacts.length(), 2)
  assert_eq(ctx.observations.length(), 2)
  assert_eq(ctx.decisions.length(), 2)
  let artifact_by_name : Map[String, String] = Map([])
  for artifact in ctx.artifacts {
    artifact_by_name.set(artifact.name, artifact.id)
  }
  let observation_by_summary : Map[String, String] = Map([])
  for observation in ctx.observations {
    observation_by_summary.set(observation.summary, observation.id)
  }
  for observation in ctx.observations {
    match observation.output_ref {
      Some(reference) => {
        let expected_name = if observation.summary == "a ok" {
          "ax"
        } else {
          "bx"
        }
        let expected = match artifact_by_name.get(expected_name) {
          Some(value) => value
          None => abort("missing artifact " + expected_name)
        }
        assert_eq(reference, "artifact:" + expected)
      }
      None => abort("expected observation output ref")
    }
  }
  for decision in ctx.decisions {
    let expected_summary = if decision.question == "qa" {
      "a ok"
    } else {
      "b failed"
    }
    let expected = match observation_by_summary.get(expected_summary) {
      Some(value) => value
      None => abort("missing observation " + expected_summary)
    }
    assert_true(decision.depends_on.contains("observation:" + expected))
  }
  let actions = merged.actions()
  let action_by_key : Map[String, String] = Map([])
  for action in actions {
    action_by_key.set(action.key, action.id)
  }
  let mut persisted = 0
  for action in actions {
    if action.key == "ka1" ||
      action.key == "ka2" ||
      action.key == "kb1" ||
      action.key == "kb2" {
      persisted = persisted + 1
    }
  }
  assert_eq(persisted, 4)
  let ka1 = match action_by_key.get("ka1") {
    Some(value) => value
    None => abort("missing action ka1")
  }
  let kb1 = match action_by_key.get("kb1") {
    Some(value) => value
    None => abort("missing action kb1")
  }
  for action in actions {
    if action.key == "ka2" {
      assert_true(action.depends_on.contains(ka1))
    }
    if action.key == "kb2" {
      assert_true(action.depends_on.contains(kb1))
    }
  }

  // compact(base) + 重放 + 导出/导入后引用仍需可解析。
  let before_hash = merged.state_hash()
  let backward = expect(@loomdb.merge_to_box(b, a))
  assert_eq(backward.state_hash(), before_hash)
  let _ = expect(merged.compact(at=art_a.id))
  assert_eq(merged.state_hash(), before_hash)
  let restored = expect(@loomdb.import_box(merged.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let restored_ctx = expect(
    restored.context("agent:observer", "issue-ref-audit"),
  )
  let restored_artifacts : Map[String, Bool] = Map([])
  for artifact in restored_ctx.artifacts {
    restored_artifacts.set(artifact.id, true)
  }
  for observation in restored_ctx.observations {
    match observation.output_ref {
      Some(reference) =>
        if reference.has_prefix("artifact:") {
          assert_true(restored_artifacts.contains(reference[9:].to_owned()))
        }
      None => ()
    }
  }
  let restored_actions = restored.actions()
  let restored_action_ids : Map[String, Bool] = Map([])
  for action in restored_actions {
    restored_action_ids.set(action.id, true)
  }
  for action in restored_actions {
    for dependency in action.depends_on {
      assert_true(restored_action_ids.contains(dependency))
    }
  }
}

///|
test "audit deduplicated artifact reference stays resolvable" {
  let a = expect(@loomdb.create_box("issue-art-audit", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("issue-art-audit", agent_id="agent:b"))
  let _ = expect(a.put_fact("repo", "seed", "1"))
  let art_a = expect(a.add_artifact("ax", "ax.txt", "sha256:same"))
  let art_a_id = match art_a.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(
    a.add_observation("ta", "pass", "ok", output_ref="artifact:" + art_a_id),
  )
  let _ = expect(b.add_artifact("bx", "bx.txt", "sha256:same"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  let ctx = expect(merged.context("agent:observer", "issue-art-audit"))
  assert_eq(ctx.artifacts.length(), 1)
  let survivor = ctx.artifacts[0].id
  let mut found = false
  for observation in ctx.observations {
    if observation.summary == "ok" {
      match observation.output_ref {
        Some(reference) => {
          assert_eq(reference, "artifact:" + survivor)
          found = true
        }
        None => ()
      }
    }
  }
  assert_true(found)
}
