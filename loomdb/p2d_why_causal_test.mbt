///|
/// P2-d：why 从目标字段的当前决策出发构建因果子图，而不是罗列全部决策与
/// 全部任务观测；无关决策与无关观测不应出现在链中。
test "why builds causal subgraph from current decision and dependencies" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let noise = expect(box.add_observation("noise", "pass", "unrelated"))
  let noise_id = match noise.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let noise_decision = expect(box.add_decision("unrelated", "skip", ""))
  let noise_decision_id = match noise_decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let evidence = expect(
    box.add_observation("pnpm test", "pass", "green"),
  )
  let evidence_id = match evidence.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let status = expect(box.set_task("issue-42", "status", "blocked"))
  let decision = expect(
    box.add_decision(
      "how to fix",
      "add regression test",
      "lock the failure first",
      depends_on=["observation:" + evidence_id, "fact:repo#buildTool"],
    ),
  )
  let decision_id = match decision.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let explanation = expect(box.why("issue-42", "status"))
  let mut decision_seen = false
  let mut evidence_seen = false
  let mut fact_seen = false
  let mut event_seen = false
  let mut noise_seen = false
  let mut noise_decision_seen = false
  for step in explanation.chain {
    if step.kind == "decision" && step.id == decision_id {
      decision_seen = true
    }
    if step.kind == "observation" && step.id == evidence_id {
      evidence_seen = true
    }
    if step.kind == "fact" && step.id == "fact:repo#buildTool" {
      fact_seen = true
    }
    if step.kind == "event" && step.id == status.id {
      event_seen = true
    }
    if step.kind == "observation" && step.id == noise_id {
      noise_seen = true
    }
    if step.kind == "decision" && step.id == noise_decision_id {
      noise_decision_seen = true
    }
  }
  assert_true(decision_seen)
  assert_true(evidence_seen)
  assert_true(fact_seen)
  assert_true(event_seen)
  assert_false(noise_seen)
  assert_false(noise_decision_seen)
}