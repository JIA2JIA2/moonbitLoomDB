///|
// P1-14：篡改已 seal 的完整快照后，import 出的盒 verify_integrity 应失败。
test "tampered sealed snapshot fails integrity verification" {
  let b = expect(@loomdb.create_box("p1-seal", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let _ = expect(b.seal_integrity())
  let text = b.snapshot()
  let tampered = text.replace_all(old="v1", new="v2")
  match @loomdb.import_box(tampered, "agent:a") {
    Ok(box) => assert_true(!box.verify_integrity().ok)
    Err(_) => ()
  }
}
