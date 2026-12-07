///|
// P2-2：valid_date 需真实日历校验（月天数 + 闰年）。
test "set_now validates real calendar dates" {
  let b = expect(@loomdb.create_box("p2-date", agent_id="agent:a"))
  match b.set_now("2026-02-29") {
    Ok(_) => abort("2026 not leap")
    Err(error) => assert_eq(error.code(), "E_INVALID_DATE")
  }
  match b.set_now("2024-02-29") {
    Ok(_) => ()
    Err(error) => abort("2024 leap should be ok: " + error.code())
  }
  match b.set_now("2026-04-31") {
    Ok(_) => abort("Apr has 30 days")
    Err(error) => assert_eq(error.code(), "E_INVALID_DATE")
  }
  match b.set_now("2026-04-30") {
    Ok(_) => ()
    Err(error) => abort("Apr 30 should be ok: " + error.code())
  }
}
