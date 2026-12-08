///|
// P0-1：含 retract / clear 事件的盒子，经 export_text / snapshot / pack 往返应可恢复。
// 修复前 decode_kind 缺这四类 tag，import_box 直接 ImportFailed。
test "retract/clear events survive text/snapshot/pack roundtrip" {
  let b = expect(@loomdb.create_box("p0-retract", agent_id="agent:a"))
  let de = expect(b.add_decision("q", "c", "r"))
  let dec_id = match de.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision")
  }
  let _ = expect(b.retract_decision(dec_id))
  let oe = expect(b.add_observation("t", "pass", "ok"))
  let obs_id = match oe.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation")
  }
  let _ = expect(b.retract_observation(obs_id))
  let ae = expect(b.add_artifact("n", "u", "sha:1"))
  let art_id = match ae.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact")
  }
  let _ = expect(b.retract_artifact(art_id))
  let _ = expect(b.set_task("p0-retract", "status", "open"))
  let _ = expect(b.clear_task_field("p0-retract", "status"))

  let original_hash = b.state_hash()
  // 1) export_text → import_box
  let restored = expect(@loomdb.import_box(b.export_text(), "agent:r1"))
  assert_eq(restored.state_hash(), original_hash)
  // 2) snapshot → restore_snapshot
  let restored2 = expect(@loomdb.restore_snapshot(b.snapshot(), "agent:r2"))
  assert_eq(restored2.state_hash(), original_hash)
  // 3) pack → unpack_box
  let packed = b.pack()
  let restored3 = expect(
    @loomdb.unpack_box(packed.content, agent_id="agent:r3"),
  )
  assert_eq(restored3.state_hash(), original_hash)
}
