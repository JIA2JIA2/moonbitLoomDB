// 内核 profiler 单测：直接操作 gate 状态（不依赖进程 env）验证记录/报告/清零。

///|
test "profile record/report/reset 往返与降序" {
  profile_reset()
  profile_record("canonical", 8UL)
  profile_record("canonical", 8UL)
  profile_record("rebuild", 20UL)
  profile_record("index.upsert", 0UL)
  let json = profile_report_json()
  // 降序：rebuild(20) 在 canonical(8) 前；零耗时 upsert 只出 calls
  assert_true(json.contains("\"rebuild\": {\"calls\": 1, \"elapsedMs\": 20}"))
  assert_true(json.contains("\"canonical\": {\"calls\": 2, \"elapsedMs\": 16}"))
  assert_true(
    json.contains("\"index.upsert\": {\"calls\": 1, \"elapsedMs\": 0}"),
  )
  // 降序：rebuild(20ms) 行在 canonical(8ms) 行之前
  let lines : Array[String] = []
  for line in json.split("\n") {
    lines.push(line.to_string())
  }
  let mut rebuild_idx = -1
  let mut canonical_idx = -1
  for i, line in lines {
    if line.contains("\"rebuild\"") {
      rebuild_idx = i
    }
    if line.contains("\"canonical\"") {
      canonical_idx = i
    }
  }
  assert_true(rebuild_idx >= 0)
  assert_true(canonical_idx > rebuild_idx)
  profile_reset()
  assert_true(profile_report_json() == "{}")
}

///|
test "profile_stage 返回闭包值；gate 强制关闭时不记录" {
  profile_gate.val = false
  profile_probed.val = true
  profile_reset()
  let v = profile_stage("x", () => 42)
  assert_true(v == 42)
  assert_true(profile_report_json() == "{}")
  profile_hit("y")
  assert_true(profile_report_json() == "{}")
}

///|
test "profile gate 强制开启时 stage/hit 记录" {
  profile_gate.val = true
  profile_probed.val = true
  profile_reset()
  let v = profile_stage("stage_a", () => "ok")
  profile_hit("hit_a")
  assert_true(v == "ok")
  let json = profile_report_json()
  assert_true(json.contains("\"stage_a\": {\"calls\": 1"))
  assert_true(json.contains("\"hit_a\": {\"calls\": 1, \"elapsedMs\": 0}"))
  // 恢复关闭态，避免污染同进程后续测试
  profile_gate.val = false
  profile_reset()
}
