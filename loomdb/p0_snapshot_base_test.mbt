///|
// P0-5 前提：已 compact（base 非空）的盒子，经完整快照 export_text / snapshot / pack
// 往返应保持 state_hash（即 base 段能被正确重建）。
test "compacted box roundtrips via full snapshot" {
  let b = expect(@loomdb.create_box("p0-snap-base", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let _ = expect(b.add_observation("t", "pass", "ok"))
  let _ = expect(b.add_decision("q", "c", "r"))
  let _ = expect(b.compact())
  let h = b.state_hash()
  let r1 = expect(@loomdb.import_box(b.export_text(), "agent:r1"))
  assert_eq(r1.state_hash(), h)
  let r2 = expect(@loomdb.restore_snapshot(b.snapshot(), "agent:r2"))
  assert_eq(r2.state_hash(), h)
  let r3 = expect(@loomdb.unpack_box(b.pack().content, agent_id="agent:r3"))
  assert_eq(r3.state_hash(), h)
}
