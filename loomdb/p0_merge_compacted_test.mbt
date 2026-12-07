///|
// P0-2：已 compact（有 base）的源盒参与合并应被拒绝，避免 base 覆盖事件被重复 apply。
test "merge_to_box rejects already-compacted source a" {
  let a = expect(@loomdb.create_box("p0-merge-base", agent_id="agent:a"))
  let _ = expect(a.put_fact("s", "p", "v1"))
  let _ = expect(a.compact())
  let b = expect(@loomdb.create_box("p0-merge-base", agent_id="agent:b"))
  let _ = expect(b.put_fact("s", "p", "v2"))
  match @loomdb.merge_to_box(a, b) {
    Ok(_) => abort("expected E_COMPACTED_SOURCE")
    Err(error) => assert_eq(error.code(), "E_COMPACTED_SOURCE")
  }
}

///|
test "merge_boxes rejects already-compacted source a" {
  let a = expect(@loomdb.create_box("p0-merge-base2", agent_id="agent:a"))
  let _ = expect(a.put_fact("s", "p", "v1"))
  let _ = expect(a.compact())
  let b = expect(@loomdb.create_box("p0-merge-base2", agent_id="agent:b"))
  let _ = expect(b.put_fact("s", "p", "v2"))
  match @loomdb.merge_boxes(a, b) {
    Ok(_) => abort("expected E_COMPACTED_SOURCE")
    Err(error) => assert_eq(error.code(), "E_COMPACTED_SOURCE")
  }
}
