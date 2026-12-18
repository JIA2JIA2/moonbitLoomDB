// ──────────────────────────────────────────────────────────────
// C10 冷启动索引预热验证：
// import_box 反序列化收尾 warm_derived_indexes 顺带内存构建全部读路径
// 索引（event_index / search_index + id_index / 倒排 / fact_range）——
// 四缓存就绪断言 + profile 锁（预热后首查 search 无 index.build 惰性
// 重建；index.warm stage 计数）；rebuild=false（merge 中转盒）不预热；
// warm 后增量写路径 upsert 细粒度维护与预热共存（新 fact 命中）。
// 伴随修复：P0-e 的 JSON 通道索引持久化（dump/load_search_index）实测
// 负优化（10k hits JSON 注入 453ms > 内核惰性重建总和 ~110ms）——SDK
// 侧移除该通道，bridge op 保留向后兼容。
// ──────────────────────────────────────────────────────────────

///|
fn expect_c10_box(result : Result[Box, LoomError]) -> Box {
  match result {
    Ok(box) => box
    Err(err) => abort("box op failed: \{err.code()}")
  }
}

///|
test "c10: import_box warms all derived indexes" {
  let src = expect_c10_box(create_box("c10-src", agent_id="agent:c10"))
  let _ = expect_event(src.put_fact("repo", "alpha", "val1"))
  let _ = expect_event(src.put_fact("repo", "beta", "val2"))
  let _ = expect_event(src.put_fact("repo", "gamma", "val3"))
  let snap = src.snapshot()
  // import_box 收尾 warm：四缓存全部就绪
  let b = expect_c10_box(import_box(snap, "agent:c10"))
  match b.search_index_cache {
    Some(hits) => assert_eq(hits.length(), 3)
    None => abort("search_index_cache not warmed")
  }
  match b.inverted_index_cache {
    Some(_) => ()
    None => abort("inverted_index_cache not warmed")
  }
  match b.event_index_cache {
    Some((ordered, _, _)) => assert_eq(ordered.length(), 3)
    None => abort("event_index_cache not warmed")
  }
  match b.fact_range_index_cache {
    Some(_) => ()
    None => abort("fact_range_index_cache not warmed")
  }
}

///|
test "c10: first query after import has no lazy index rebuild (profile)" {
  let src = expect_c10_box(create_box("c10-prof", agent_id="agent:c10"))
  let _ = expect_event(src.put_fact("repo", "alpha", "val1"))
  let snap = src.snapshot()
  profile_gate.val = true
  profile_reset()
  let b = expect_c10_box(import_box(snap, "agent:c10"))
  // 预热计入 index.warm stage（import 期间 gate 开启）
  let warm_calls = match profile_stages.val.get("index.warm") {
    Some(st) => st.calls
    None => 0
  }
  assert_true(warm_calls >= 1)
  profile_reset()
  // 预热后首查 search：无 index.build 惰性重建（倒排/命中集缓存命中）
  let hits = match b.search("val1") {
    Ok(hits) => hits
    Err(err) => abort("search failed: \{err.code()}")
  }
  assert_eq(hits.length(), 1)
  let build_calls = match profile_stages.val.get("index.build") {
    Some(st) => st.calls
    None => 0
  }
  profile_gate.val = false
  profile_reset()
  assert_true(build_calls == 0)
}

///|
test "c10: rebuild=false (merge relay box) does not warm" {
  let src = expect_c10_box(create_box("c10-merge", agent_id="agent:c10"))
  let _ = expect_event(src.put_fact("repo", "alpha", "val1"))
  let snap = src.snapshot()
  let b = expect_c10_box(import_box(snap, "agent:c10", rebuild=false))
  match b.search_index_cache {
    None => () // merge 中转盒不预热（无归约态）
    Some(_) => abort("unexpected warm on rebuild=false")
  }
}

///|
test "c10: incremental writes coexist with warmed indexes" {
  // warm 后增量写走 upsert 细粒度 patch（新 fact 可命中）——预热与
  // 增量维护共存
  let src = expect_c10_box(create_box("c10-incr", agent_id="agent:c10"))
  let _ = expect_event(src.put_fact("repo", "alpha", "val1"))
  let snap = src.snapshot()
  let b = expect_c10_box(import_box(snap, "agent:c10"))
  let _ = expect_event(b.put_fact("repo", "newkey", "has val9 marker"))
  let hits = match b.search("val9") {
    Ok(hits) => hits
    Err(err) => abort("search failed: \{err.code()}")
  }
  assert_eq(hits.length(), 1)
  assert_eq(hits[0].id, "repo#newkey")
}

///|
test "c10: restore_snapshot warms via import_box shell" {
  let src = expect_c10_box(create_box("c10-restore", agent_id="agent:c10"))
  let _ = expect_event(src.put_fact("repo", "alpha", "val1"))
  let snap = src.snapshot()
  let b = expect_c10_box(restore_snapshot(snap, "agent:c10"))
  match b.inverted_index_cache {
    Some(_) => ()
    None => abort("restore_snapshot did not warm inverted index")
  }
}
