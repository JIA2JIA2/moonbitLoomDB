// ──────────────────────────────────────────────────────────────
// P1-a 倒排索引等价属性测试：随机文本形态下，倒排 search/query 与
// 全量扫描逐元素一致（确定性 LCG 生成，多轮对照）。
// ──────────────────────────────────────────────────────────────

///|
fn unwrap_event_result(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("event op failed: \{err.code()}")
  }
}

///|
fn unwrap_box_result(result : Result[Box, LoomError]) -> Box {
  match result {
    Ok(box) => box
    Err(err) => abort("box op failed: \{err.code()}")
  }
}

///|
fn unwrap_hits(
  result : Result[Array[SearchHit], LoomError],
) -> Array[SearchHit] {
  match result {
    Ok(hits) => hits
    Err(err) => abort("query failed: \{err.code()}")
  }
}

///|
fn inv_lcg(seed : Int64) -> (Int64, Int32) {
  let next = seed * 6364136223846793005L + 1442695040888963407L
  (next, ((next >> 33) & 0x7FFFFFFFL).to_int().abs())
}

///|
test "inverted search equals full scan across random text shapes" {
  let box = unwrap_box_result(create_box("inv-equiv", agent_id="agent:p"))
  let mut seed : Int64 = 7L
  let words : Array[String] = [
    "pnpm", "build", "deploy", "test", "release", "lockfile", "ci", "cache", "matrix",
    "pipeline",
  ]
  // 20 条 fact，文本由随机词拼接（含重复词制造 gram 重复场景）
  for i in 0..<20 {
    let (s1, w1) = inv_lcg(seed)
    let (s2, w2) = inv_lcg(s1)
    seed = s2
    let text = words[w1 % words.length()] +
      " step" +
      i.to_string() +
      " " +
      words[w2 % words.length()]
    let _ = unwrap_event_result(box.put_fact("k" + i.to_string(), "note", text))
  }
  // 对照查询：随机挑词/子串，倒排 search vs 全量扫描逐元素一致
  for round in 0..<30 {
    let (next_seed, raw) = inv_lcg(seed)
    seed = next_seed
    let word = words[raw % words.length()]
    // 单词 / 单词前缀 / 含词的长串 三类查询形态
    let query_text = match round % 3 {
      0 => word
      1 => word[:3].to_owned()
      _ => word + " extra"
    }
    let inverted = unwrap_hits(box.search(query_text))
    // 全量扫描对照（旧实现语义）
    let all = unwrap_hits(
      box.query({
        kind: None,
        field: None,
        value: None,
        limit: None,
        cursor: None,
        range: None,
        bool_expr: None,
      }),
    )
    let scanned : Array[SearchHit] = []
    for hit in all {
      if hit.text.contains(query_text) {
        scanned.push(hit)
      }
    }
    assert_eq(inverted.length(), scanned.length())
    for i in 0..<scanned.length() {
      assert_eq(inverted[i].id, scanned[i].id)
      assert_eq(inverted[i].kind, scanned[i].kind)
      assert_eq(inverted[i].position, scanned[i].position)
    }
  }
}

///|
test "inverted field query equals full scan with kind filter" {
  let box = unwrap_box_result(create_box("inv-field", agent_id="agent:p"))
  let _ = unwrap_event_result(box.put_fact("repo", "tool", "pnpm"))
  let _ = unwrap_event_result(box.put_fact("repo", "lang", "moonbit"))
  let _ = unwrap_event_result(
    box.add_observation("pnpm test", "fail", "1 failed"),
  )
  // field+value（无 kind）
  let no_kind = unwrap_hits(
    box.query({
      kind: None,
      field: Some("tool"),
      value: Some("pnpm test"),
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  assert_eq(no_kind.length(), 1)
  assert_eq(no_kind[0].kind, "observation")
  // kind+field+value
  let with_kind = unwrap_hits(
    box.query({
      kind: Some("fact"),
      field: Some("tool"),
      value: Some("pnpm test"),
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  assert_eq(with_kind.length(), 0)
  // 全量扫描对照
  let scanned = unwrap_hits(
    box.query({
      kind: Some("observation"),
      field: Some("tool"),
      value: Some("pnpm test"),
      limit: None,
      cursor: None,
      range: None,
      bool_expr: None,
    }),
  )
  assert_eq(no_kind.length(), scanned.length())
  assert_eq(no_kind[0].id, scanned[0].id)
}
