///|
// ③ 回归：合并（产物内容去重导致依赖引用被别名改写）后，
// 依赖的“原始添加编号”仍应可被 remove_dep 删除；对外 dependencies()
// 仍展示当前存在的编号。旧实现会把依赖存储键重写为别名编号，
// 导致用原始编号删除落空。
test "dependency removable by original id after dedup merge" {
  let a = expect(@loomdb.create_box("dep-rm", agent_id="agent:a"))
  // a 的产物先于 b 的产物被应用，故 a 的产物存活（artifact:a1）。
  let _ = expect(a.add_artifact("ax", "x.txt", "sha256:same"))
  let b = expect(@loomdb.create_box("dep-rm", agent_id="agent:b"))
  // 抬高 b 的时钟，使 b 的产物编号与 a 不同（b 为 artifact:a2）。
  let _ = expect(b.add_observation("t", "pass", "b ok"))
  let art_b = expect(b.add_artifact("bx", "x.txt", "sha256:same"))
  let id_b = match art_b.kind {
    ArtifactAdded(id, _, _, _) => id
    _ => abort("expected artifact event")
  }
  // b 的产物会被 a 的同哈希产物去重丢弃，故其原始编号需要别名解析。
  let _ = expect(b.add_dep("dep-rm", "artifact:" + id_b))

  let merged = expect(@loomdb.merge_to_box(a, b))
  // 对外展示仍是现存产物编号（不因去重而悬空）。
  assert_eq(merged.dependencies().length(), 1)

  // 关键：用依赖的原始添加编号删除，必须能命中（旧实现删不到）。
  let _ = expect(merged.remove_dep("dep-rm", "artifact:" + id_b))
  assert_eq(merged.dependencies().length(), 0)
}
