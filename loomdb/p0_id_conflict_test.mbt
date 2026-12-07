///|
// P0-3：同 event.id 但内容不同（不同来源冲突）应报错，而非静默丢弃。
test "merge rejects same event id with different content" {
  let a = expect(@loomdb.create_box("p0-idconf", agent_id="agent:local"))
  let _ = expect(a.put_fact("s", "p", "v1"))
  let b = expect(@loomdb.create_box("p0-idconf", agent_id="agent:local"))
  let _ = expect(b.put_fact("s", "p", "v2"))
  match @loomdb.merge_to_box(a, b) {
    Ok(_) => abort("expected conflict on same id different content")
    Err(error) => assert_eq(error.code(), "E_INVALID_EVENT")
  }
}
