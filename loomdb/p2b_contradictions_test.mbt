///|
// P2-b：同一 owner 覆盖掉的旧值不应参与矛盾；仅比较各 owner 的最后有效值。
test "contradictions ignore overwritten value by same owner" {
  let a = expect(@loomdb.create_box("c-overwrite", agent_id="agent:a"))
  let _ = expect(a.put_fact("s", "p", "pnpm"))
  let _ = expect(a.put_fact("s", "p", "npm"))
  let b = expect(@loomdb.create_box("c-overwrite", agent_id="agent:b"))
  let _ = expect(b.put_fact("s", "p", "yarn"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let conflicts = merged.contradictions()
  assert_eq(conflicts.length(), 1)
  // 旧值 pnpm 已被 agent:a 覆盖为 npm，应只保留 npm vs yarn。
  assert_eq(conflicts[0].values, ["npm", "yarn"])
}
