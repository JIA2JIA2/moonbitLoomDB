// ──────────────────────────────────────────────────────────────
// C8 aggregate kind 分组倒排直取验证：
// kind_positions[k] 的位置数组与 search_index 严格同步（upsert 细粒度
// patch / remove 惰性重建），数组长度即该 kind 命中数——O(kind 数) 替代
// O(命中数) 全量遍历。等价性以复刻 C8 前的全量遍历实现为基准逐组对照
// （键集 + 计数 + sorted_keys 确定性排序）；field 分组维持全量遍历路径
// （field_positions 是 "field|value" 拼接键，高基数字段前缀枚举反慢），
// 回归锁死。写路径增量 patch 后（缓存命中）与全量重建口径一致。
// ──────────────────────────────────────────────────────────────

///|
/// 复刻 C8 前的全量遍历实现（对照基准——独立于被测实现）
fn aggregate_via_scan(
  a : Box,
  group_by : String,
) -> Result[Array[AggregateGroup], LoomError] {
  let allowed = group_by == "kind" ||
    group_by == "tool" ||
    group_by == "status" ||
    group_by == "predicate" ||
    group_by == "subject" ||
    group_by == "choice" ||
    group_by == "dependency" ||
    group_by == "uri"
  if !allowed {
    return Err(InvalidQuery)
  }
  let counts : Map[String, Int32] = Map([])
  for hit in a.search_index() {
    let key = if group_by == "kind" {
      hit.kind
    } else {
      match hit.fields.get(group_by) {
        Some(value) => value
        None => continue
      }
    }
    let current = match counts.get(key) {
      Some(value) => value
      None => 0
    }
    counts.set(key, current + 1)
  }
  let groups : Array[AggregateGroup] = []
  for key in sorted_keys(counts) {
    match counts.get(key) {
      Some(count) => groups.push({ key, count, })
      None => ()
    }
  }
  Ok(groups)
}

///|
fn assert_groups_eq(
  a : Array[AggregateGroup],
  b : Array[AggregateGroup],
) -> Unit raise {
  assert_eq(a.length(), b.length())
  for i in 0..<a.length() {
    assert_eq(a[i].key, b[i].key)
    assert_eq(a[i].count, b[i].count)
  }
}

///|
fn expect_group(
  result : Result[Array[AggregateGroup], LoomError],
) -> Array[AggregateGroup] {
  match result {
    Ok(groups) => groups
    Err(err) => abort("aggregate failed: \{err.code()}")
  }
}

///|
test "c8: kind aggregate identical to scan baseline on mixed box" {
  let b = expect_box(create_box("c8-mixed", agent_id="agent:c8"))
  let _ = expect_event(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect_event(b.put_fact("repo", "state", "green"))
  let _ = expect_event(b.put_fact("repo", "state", "red")) // LWW 覆盖同键
  let _ = expect_event(b.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect_event(b.add_observation("lint", "pass", "lint clean"))
  let _ = expect_event(b.add_decision("db?", "sqlite", "embedded ok"))
  let _ = expect_event(b.add_artifact("report", "file:///r.md", "sha256:aa"))
  let _ = expect_event(b.add_dep("c8-mixed", "dep-a"))
  // 全部 allowed 分组新旧对照（kind 走新路径，field 回归同路径）
  for
    group_by in [
      "kind", "tool", "status", "predicate", "subject", "choice", "dependency", "uri",
    ] {
    assert_groups_eq(
      expect_group(b.aggregate(group_by)),
      expect_group(aggregate_via_scan(b, group_by)),
    )
  }
}

///|
test "c8: kind aggregate identical to baseline on empty box" {
  let b = expect_box(create_box("c8-empty", agent_id="agent:c8"))
  assert_groups_eq(expect_group(b.aggregate("kind")), [])
  assert_groups_eq(
    expect_group(b.aggregate("kind")),
    expect_group(aggregate_via_scan(b, "kind")),
  )
}

///|
test "c8: kind aggregate identical after incremental cache patch" {
  // 写路径缓存命中 → 细粒度 patch（upsert/insert）→ 倒排计数必须与
  // 全量重建口径一致
  let b = expect_box(create_box("c8-incremental", agent_id="agent:c8"))
  let _ = expect_event(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect_group(b.aggregate("kind")) // 触发索引构建
  let _ = expect_event(b.put_fact("repo", "state", "green")) // 增量 patch
  let _ = expect_event(b.add_observation("lint", "pass", "ok")) // 新 hit
  assert_groups_eq(
    expect_group(b.aggregate("kind")),
    expect_group(aggregate_via_scan(b, "kind")),
  )
}

///|
test "c8: kind aggregate hits inverted path (profile counter)" {
  profile_gate.val = true
  profile_reset()
  let b = expect_box(create_box("c8-profile", agent_id="agent:c8"))
  let _ = expect_event(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect_group(b.aggregate("kind"))
  let calls = match profile_stages.val.get("aggregate.kind_inverted") {
    Some(st) => st.calls
    None => 0
  }
  profile_gate.val = false
  profile_reset()
  assert_true(calls >= 1)
}

///|
test "c8: disallowed group_by rejected as before" {
  let b = expect_box(create_box("c8-reject", agent_id="agent:c8"))
  match b.aggregate("object") {
    Ok(_) => abort("expected InvalidQuery")
    Err(err) => assert_eq(err.code(), "E_INVALID_QUERY")
  }
  assert_groups_eq(
    expect_group(b.aggregate("tool")),
    expect_group(aggregate_via_scan(b, "tool")),
  )
}

///|
test "c8: single-kind box identical to baseline" {
  let b = expect_box(create_box("c8-single", agent_id="agent:c8"))
  let _ = expect_event(b.put_fact("s", "p1", "v1"))
  let _ = expect_event(b.put_fact("s", "p2", "v2"))
  assert_groups_eq(
    expect_group(b.aggregate("kind")),
    expect_group(aggregate_via_scan(b, "kind")),
  )
}
