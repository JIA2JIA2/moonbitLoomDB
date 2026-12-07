///|
// P2-3：多跳 supersede 链文本应使用每跳“当前节点”id，而非固定初始 decision id。
test "why_decision multi-hop supersede text uses per-hop ids" {
  let b = expect(@loomdb.create_box("p2-why", agent_id="agent:a"))
  let _ = expect(b.add_decision("qC", "cC", "rC"))
  let _ = expect(b.add_decision("qB", "cB", "rB", supersedes="decision:d1"))
  let _ = expect(b.add_decision("qA", "cA", "rA", supersedes="decision:d2"))
  let ex = expect(b.why_decision("decision:d3"))
  let mut ok = false
  for step in ex.chain {
    if step.kind == "supersedes" && step.id == "decision:d1" {
      if step.text.has_prefix("decision:d2 supersedes decision:d1") {
        ok = true
      }
    }
  }
  assert_true(ok)
}
