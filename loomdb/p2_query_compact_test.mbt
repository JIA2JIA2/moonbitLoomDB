///|
// P2-c：compact 后基座实体（position=0）不应被 query 默认游标跳过。
test "query includes compacted base entities" {
  let b = expect(@loomdb.create_box("p2-cpq", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "hello"))
  let _ = expect(b.add_observation("t", "pass", "hello obs"))
  let before = expect(
    b.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  ).length()
  let _ = expect(b.compact())
  let after = expect(
    b.query({
      kind: None,
      field: None,
      value: None,
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  ).length()
  assert_true(before > 0)
  assert_eq(after, before)
}
