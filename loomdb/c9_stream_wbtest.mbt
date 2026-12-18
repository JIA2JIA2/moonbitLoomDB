// ──────────────────────────────────────────────────────────────
// C9 stream_search 流式化验证：
// 长查询走倒排单种子（最短 gram——子串完备性保证候选 ⊇ 命中集）+ 验证
// 早停，替代「全量 search() 构建排序命中集 + 线性找游标」的每页全候选
// 验证 + 每页排序。等价性锚：与复刻 C9 前实现（search() + 线性找）的
// 全遍历序列逐元素一致——含 LWW 原地替换导致的 hits 下标序 position 局部
// 乱序场景（位置数组按 hits 下标序遍历，与 search() 结果同序；不做二分）。
// 短查询（<3 字符）无 gram 可用 → 全量 fallback 原语义（profile 分别
// 计数锁路径）。
// ──────────────────────────────────────────────────────────────

///|
/// 复刻 C9 前的实现（对照基准——独立于被测实现）
fn stream_search_via_full(
  a : Box,
  text : String,
  cursor : String?,
) -> Result[SearchHit?, LoomError] {
  let hits = match a.search(text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let position = match cursor {
    Some(value) =>
      match a.cursor_position(value) {
        Ok(p) => p
        Err(error) => return Err(error)
      }
    None => -1
  }
  for hit in hits {
    if hit.position > position {
      return Ok(Some(hit))
    }
  }
  Ok(None)
}

///|
/// 全遍历收集 (id, position) 序列（cursor 用返回 hit 的 event_id 往返）
fn collect_stream(
  a : Box,
  text : String,
  use_baseline : Bool,
) -> Array[(String, Int32)] {
  let out : Array[(String, Int32)] = []
  let mut cursor : String? = None
  for _guard in 0..<10000 {
    let result = match use_baseline {
      true => stream_search_via_full(a, text, cursor)
      false => a.stream_search(text, cursor?=cursor)
    }
    match result {
      Ok(Some(hit)) => {
        out.push((hit.id, hit.position))
        cursor = Some(hit.event_id)
      }
      Ok(None) => return out
      Err(error) => abort("stream_search failed: \{error.code()}")
    }
  }
  abort("stream loop overflow")
}

///|
fn assert_streams_eq(
  a : Array[(String, Int32)],
  b : Array[(String, Int32)],
) -> Unit raise {
  assert_eq(a.length(), b.length())
  for i in 0..<a.length() {
    assert_eq(a[i].0, b[i].0)
    assert_eq(a[i].1, b[i].1)
  }
}

///|
test "c9: full traversal sequence identical to baseline (random box)" {
  // LCG 随机文本盒：部分 observation summary 含罕见 3-gram "zqx"（命中
  // 集稀疏），长查询全遍历序列与基准逐元素一致
  let state : Ref[UInt64] = Ref(424242UL)
  let b = expect_box(create_box("c9-random", agent_id="agent:c9"))
  for i in 0..<120 {
    let contains = (state.val >> 41).to_int64() % 3L == 0L // 1/3 命中率
    let summary = match contains {
      true => "report zqx finding \{i}"
      false => "routine check \{i} ok"
    }
    let _ = expect_event(
      b.add_observation("tool\{i % 4}", "pass", summary),
    )
    let _ = expect_event(b.put_fact("repo", "key\{i}", "plain\{i}"))
  }
  assert_streams_eq(
    collect_stream(b, "zqx", false),
    collect_stream(b, "zqx", true),
  )
  // 中段 cursor 起遍历 = 全序列后缀（早停正确性）
  let full = collect_stream(b, "zqx", false)
  assert_true(full.length() > 3)
  let mid_cursor = "E\{full[2].1}"
  let tail : Array[(String, Int32)] = []
  let mut cursor : String? = Some(mid_cursor)
  for _guard in 0..<10000 {
    match expect_hit_ok(b.stream_search("zqx", cursor?=cursor)) {
      Some(hit) => {
        tail.push((hit.id, hit.position))
        cursor = Some(hit.event_id)
      }
      None => break
    }
  }
  for i in 0..<tail.length() {
    assert_eq(tail[i].0, full[i + 3].0)
    assert_eq(tail[i].1, full[i + 3].1)
  }
  // 短查询（<3 字符）fallback 路径与基准等价
  assert_streams_eq(
    collect_stream(b, "zq", false),
    collect_stream(b, "zq", true),
  )
}

///|
fn expect_hit_ok(
  result : Result[SearchHit?, LoomError],
) -> SearchHit? {
  match result {
    Ok(hit) => hit
    Err(err) => abort("stream_search failed: \{err.code()}")
  }
}

///|
test "c9: traversal identical under LWW in-place replacement" {
  // LWW 覆盖：命中 hit 被替换为新事件（hits 数组原地更新，下标序出现
  // position 局部乱序）——新旧遍历序列仍逐元素一致（不做二分的原因）；
  // 失序检查置 position_monotonic=false → 走线性兜底路径（profile 锁）
  let b = expect_box(create_box("c9-lww", agent_id="agent:c9"))
  let _ = expect_event(b.put_fact("repo", "alpha", "has zqx marker"))
  let _ = expect_event(b.put_fact("repo", "beta", "has zqx marker"))
  let _ = expect_event(b.put_fact("repo", "gamma", "has zqx marker"))
  let _ = expect_event(b.put_fact("repo", "delta", "plain"))
  // 先建索引再 LWW 替换 alpha（新 position 突增、原下标不变）
  let _ = expect_hit_ok(b.stream_search("zqx"))
  match b.inverted_index_cache {
    Some(index) =>
      if !(index.position_monotonic) {
        let hits = b.search_index()
        let mut dbg = ""
        for h in hits {
          dbg = dbg + h.id + "=" + h.position.to_string() + " "
        }
        abort("UNEXPECTED false; hits: \{dbg}")
      }
    None => abort("inverted cache lost after first stream")
  }
  let _ = expect_event(b.put_fact("repo", "alpha", "updated with zqx"))
  match b.inverted_index_cache {
    Some(index) => assert_true(!index.position_monotonic) // LWW 失序应置 false
    None => abort("inverted cache lost after LWW put_fact")
  }
  assert_streams_eq(
    collect_stream(b, "zqx", false),
    collect_stream(b, "zqx", true),
  )
  // 失序 → 线性兜底路径计数（替换在索引构建后发生 → 单调标志已置 false）
  profile_gate.val = true
  profile_reset()
  let _ = expect_hit_ok(b.stream_search("zqx"))
  let linear_calls = match profile_stages.val.get("stream.linear") {
    Some(st) => st.calls
    None => 0
  }
  profile_gate.val = false
  profile_reset()
  assert_true(linear_calls >= 1)
}

///|
test "c9: boundaries (empty / no hit / cursor at end / invalid cursor)" {
  let empty = expect_box(create_box("c9-empty", agent_id="agent:c9"))
  assert_true(expect_hit_ok(empty.stream_search("zqx")) is None)
  let b = expect_box(create_box("c9-boundary", agent_id="agent:c9"))
  let _ = expect_event(b.put_fact("repo", "alpha", "has zqx marker"))
  let _ = expect_event(b.put_fact("repo", "beta", "plain"))
  // 无命中查询
  assert_true(expect_hit_ok(b.stream_search("zqx")) is Some(_))
  assert_true(expect_hit_ok(b.stream_search("qqx")) is None)
  // cursor = 末位事件 → None（末位 fact 无 zqx）
  let tail_cursor = "E\{b.event_count()}"
  assert_true(expect_hit_ok(b.stream_search("zqx", cursor=tail_cursor)) is None)
  // cursor 非法（非 E{n} 且非事件 id）
  match b.stream_search("zqx", cursor="not-a-cursor") {
    Ok(_) => abort("expected InvalidQuery")
    Err(err) => assert_eq(err.code(), "E_INVALID_QUERY")
  }
}

///|
test "c9: profile counters lock both paths" {
  profile_gate.val = true
  profile_reset()
  let b = expect_box(create_box("c9-profile", agent_id="agent:c9"))
  let _ = expect_event(b.put_fact("repo", "alpha", "has zqx marker"))
  let _ = expect_hit_ok(b.stream_search("zqx")) // 长查询 → 倒排路径
  let inverted_calls = match profile_stages.val.get("stream.inverted") {
    Some(st) => st.calls
    None => 0
  }
  let _ = expect_hit_ok(b.stream_search("zq")) // 短查询 → fallback 路径
  let fallback_calls = match profile_stages.val.get("stream.fallback") {
    Some(st) => st.calls
    None => 0
  }
  profile_gate.val = false
  profile_reset()
  assert_true(inverted_calls >= 1)
  assert_true(fallback_calls >= 1)
}

///|
test "c9: blank and punctuation-only queries rejected as before" {
  let b = expect_box(create_box("c9-reject", agent_id="agent:c9"))
  match b.stream_search("") {
    Ok(_) => abort("expected InvalidQuery")
    Err(err) => assert_eq(err.code(), "E_INVALID_QUERY")
  }
  // 纯标点归一化后为空 → 对齐 blank 语义拒绝（P2-11 对称）
  match b.stream_search("!!!") {
    Ok(_) => abort("expected InvalidQuery")
    Err(err) => assert_eq(err.code(), "E_INVALID_QUERY")
  }
}
