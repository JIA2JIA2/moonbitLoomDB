///|
// P1-8c：why 对被隐藏/敏感的字段应拒绝（FieldNotFound），正常字段仍可解释。
test "why_for denies restricted task fields" {
  let b = expect(@loomdb.create_box("p1-why", agent_id="agent:a"))
  let _ = expect(b.set_task("p1-why", "status", "blocked"))
  let _ = expect(b.set_sensitive("status", true))
  match b.why_for("agent:x", "p1-why", "status") {
    Ok(_) => abort("expected deny for sensitive status")
    Err(error) => assert_eq(error.code(), "E_FIELD_NOT_FOUND")
  }
  let _ = expect(b.set_task("p1-why", "owner", "alice"))
  match b.why_for("agent:x", "p1-why", "owner") {
    Ok(_) => ()
    Err(error) => abort("expected ok for owner but got " + error.code())
  }
}
