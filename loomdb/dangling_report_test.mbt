///|
// ② 悬空引用报告：可追踪实体引用（observation/decision/artifact/action）中
// 无法解析到现存实体者应被报告；有效引用与外部引用（task:/fact:）不误报。
test "dangling references report unresolved entity references" {
  let box = expect(@loomdb.create_box("dangling-report", agent_id="agent:a"))
  let _ = expect(box.add_observation("t", "pass", "ok"))
  let _ = expect(
    box.add_decision(
      "q",
      "c",
      "r",
      depends_on=["observation:o1", "observation:o99"],
    ),
  )
  let _ = expect(box.add_action("k", "d", "P0", depends_on=["action:a99"]))
  let _ = expect(
    box.add_observation("t2", "pass", "ok2", output_ref="artifact:artifact:zzz"),
  )
  let _ = expect(box.add_dep("dangling-report", "observation:o99"))
  let _ = expect(box.add_dep("dangling-report", "task:t1"))

  let dangling = box.dangling_references()
  let refs : Map[String, Bool] = Map([])
  for item in dangling {
    refs.set(item.reference, true)
  }
  // 悬空引用应被报告
  assert_true(refs.contains("observation:o99"))
  assert_true(refs.contains("action:a99"))
  assert_true(refs.contains("artifact:artifact:zzz"))
  // 有效引用与外部引用不应被误报
  assert_true(!refs.contains("observation:o1"))
  assert_true(!refs.contains("task:t1"))
}
