///|
// P1-12：依赖字符串含逗号时不应被拆成多个依赖，且可经快照往返。
test "action dependency containing comma survives roundtrip" {
  let b = expect(@loomdb.create_box("p1-dep-csv", agent_id="agent:a"))
  let _ = expect(b.add_action("k", "d", "P0", depends_on=["obs:a,b", "plain"]))
  let mut ok = false
  for action in b.actions() {
    if action.key == "k" {
      assert_eq(action.depends_on, ["obs:a,b", "plain"])
      ok = true
    }
  }
  assert_true(ok)
  let r = expect(@loomdb.import_box(b.export_text(), "agent:r"))
  assert_eq(r.state_hash(), b.state_hash())
}
