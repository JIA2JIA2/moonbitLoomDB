///|
test "add artifact records name uri and content hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let id = match event.kind {
    ArtifactAdded(id, name, uri, content_hash) => {
      assert_eq(id, "artifact:a1")
      assert_eq(name, "test-log")
      assert_eq(uri, "logs/test.log")
      assert_eq(content_hash, "sha256:ab")
      id
    }
    _ => abort("expected artifact event")
  }
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.artifacts.length(), 1)
  assert_eq(context.artifacts[0].id, id)
  assert_eq(context.artifacts[0].name, "test-log")
  assert_eq(context.artifacts[0].uri, "logs/test.log")
  assert_eq(context.artifacts[0].content_hash, "sha256:ab")
}

///|
test "artifacts with the same content hash are deduplicated" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_artifact("test-log", "logs/test.log", "sha256:ab"))
  let first_id = match first.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(
    box.add_artifact("test-log-copy", "logs/test2.log", "sha256:ab"),
  )
  assert_eq(box.event_count(), 2)
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.artifacts.length(), 1)
  assert_eq(context.artifacts[0].id, first_id)
  assert_eq(context.artifacts[0].name, "test-log")
  let _ = expect(box.add_artifact("coverage", "logs/coverage.log", "sha256:cd"))
  assert_eq(
    expect(box.context("agent:planner", "issue-42")).artifacts.length(),
    2,
  )
}

///|
test "add artifact validates name uri and content hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.add_artifact(" ", "logs/test.log", "sha256:ab").unwrap_err().code(),
    "E_EMPTY_ARTIFACT_NAME",
  )
  assert_eq(
    box.add_artifact("test-log", "", "sha256:ab").unwrap_err().code(),
    "E_EMPTY_ARTIFACT_URI",
  )
  assert_eq(
    box.add_artifact("test-log", "logs/test.log", " ").unwrap_err().code(),
    "E_EMPTY_CONTENT_HASH",
  )
  assert_eq(box.event_count(), 0)
}

///|
test "observations reference artifacts through output refs" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let artifact = expect(
    box.add_artifact("test-log", "logs/test.log", "sha256:ab"),
  )
  let artifact_id = match artifact.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(
    box.add_observation(
      "pnpm test",
      "passed",
      "all green",
      output_ref=artifact_id,
    ),
  )
  let context = expect(box.context("agent:planner", "issue-42"))
  assert_eq(context.artifacts.length(), 1)
  assert_eq(context.artifacts[0].uri, "logs/test.log")
  assert_eq(context.observations.length(), 1)
  assert_eq(context.observations[0].output_ref, Some(artifact_id))
  let explanation = expect(box.why("issue-42", "status"))
  let mut artifact_ref_seen = false
  let mut observation_seen = false
  for step in explanation.chain {
    if step.kind == "observation" {
      observation_seen = true
      assert_eq(step.text, "all green (output: " + artifact_id + ")")
    }
    if step.kind == "artifact" {
      artifact_ref_seen = true
    }
  }
  assert_true(observation_seen)
  assert_false(artifact_ref_seen)
}

///|
test "decisions can depend on artifacts" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let artifact = expect(
    box.add_artifact("test-log", "logs/test.log", "sha256:ab"),
  )
  let artifact_id = match artifact.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let decision = expect(
    box.add_decision("how to fix", "add regression test", "lock the failure", depends_on=[
      artifact_id,
    ]),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let explanation = expect(box.why_decision(decision_id))
  let mut artifact_seen = false
  for step in explanation.chain {
    if step.kind == "artifact" && step.id == artifact_id {
      artifact_seen = true
      assert_eq(step.text, "test-log (logs/test.log)")
    }
  }
  assert_true(artifact_seen)
}

///|
test "artifact deduplication survives merge" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.add_artifact("test-log", "logs/a.log", "sha256:ab"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.add_artifact("test-log", "logs/b.log", "sha256:ab"))
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  for merged in [forward, backward] {
    let context = expect(merged.context("agent:observer", "issue-42"))
    assert_eq(context.artifacts.length(), 1)
    assert_eq(context.artifacts[0].content_hash, "sha256:ab")
  }
}

///|
test "artifacts survive export compaction jsonl and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let artifact = expect(
    box.add_artifact("test-log", "logs/test.log", "sha256:ab"),
  )
  let artifact_id = match artifact.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let _ = expect(box.add_artifact("duplicate", "logs/copy.log", "sha256:ab"))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let restored_context = expect(restored.context("agent:copy", "issue-42"))
  assert_eq(restored_context.artifacts.length(), 1)
  assert_eq(restored_context.artifacts[0].id, artifact_id)
  assert_eq(restored_context.artifacts[0].uri, "logs/test.log")
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  assert_eq(
    expect(jsonl.context("agent:copy", "issue-42")).artifacts.length(),
    1,
  )
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.state_hash(), before_hash)
  assert_eq(
    expect(compacted.context("agent:copy", "issue-42")).artifacts[0].uri,
    "logs/test.log",
  )
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(
    expect(packed.context("agent:copy", "issue-42")).artifacts[0].id,
    artifact_id,
  )
}

///|
test "store artifact writes cover listing and missing boxes" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(
    store.add_artifact("issue-42", "test-log", "logs/test.log", "sha256:ab"),
  )
  let id = match event.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  let artifacts = expect(store.artifacts("issue-42"))
  assert_eq(artifacts.length(), 1)
  assert_eq(artifacts[0].id, id)
  assert_eq(artifacts[0].content_hash, "sha256:ab")
  assert_eq(
    store
    .add_artifact("issue-404", "test-log", "logs/test.log", "sha256:ab")
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.artifacts("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
