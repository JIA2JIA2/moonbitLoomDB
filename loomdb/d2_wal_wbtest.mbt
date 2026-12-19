// ──────────────────────────────────────────────────────────────
// D2 WAL 语义验证（decode_events_jsonl 尾部截断容忍）：
// 追加日志（events.jsonl O(增量)）+ 定期快照（v4 节流）形态下，断电撕裂
// 只会发生在追加写文件尾——尾部半行（JSON 不可解析 + 无尾换行）跳过，
// 保留完整前缀恢复；中间行损坏 / 完整 JSON 的语义错误硬失败（数据损坏
// 不得静默跳过）；截断在 JSON 闭合后（完整行缺尾换行）正常解析。
// 加密层撕裂容错在 bridge decrypt_lines（同款判定，CryptoFailed）——
// 内核 wbtest 锁明文语义，加密层由 d2_wal_probe.py 撕裂注入场景实证。
// ──────────────────────────────────────────────────────────────

///|
test "d2: tail torn line skipped, full prefix preserved" {
  let line_a =
    "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o1\"}"
  let line_b =
    "{\"id\":\"a#2\",\"author\":\"a\",\"clock\":2,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"q\",\"object\":\"o2\"}"
  // 完整两行 + 尾部半行（JSON 截断在闭合前，无尾换行）
  let torn = line_a + "\n" + line_b + "\n{\"id\":\"a#3\",\"author\":\"a\",\"clock\":3"
  let events = match decode_events_jsonl(torn) {
    Ok(events) => events
    Err(err) => abort("torn tail should be tolerated: \{err.code()}")
  }
  assert_eq(events.length(), 2)
  assert_eq(events[0].id, "a#1")
  assert_eq(events[1].id, "a#2")
  // 截断流解码 == 完整前缀流解码（逐事件等价——恢复 = 前缀重放）
  let prefix = match decode_events_jsonl(line_a + "\n" + line_b) {
    Ok(events) => events
    Err(err) => abort("prefix decode failed: \{err.code()}")
  }
  assert_eq(events.length(), prefix.length())
  for i in 0..<events.length() {
    assert_eq(events[i].id, prefix[i].id)
    assert_eq(events[i].clock, prefix[i].clock)
  }
}

///|
test "d2: complete final line without trailing newline parses normally" {
  // 截断恰在 JSON 闭合后（整行完整、仅缺尾换行）→ 合法事件正常解析
  let line =
    "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o1\"}"
  let events = match decode_events_jsonl(line) {
    Ok(events) => events
    Err(err) => abort("complete line should parse: \{err.code()}")
  }
  assert_eq(events.length(), 1)
}

///|
test "d2: mid-stream corruption still rejected" {
  let line_a =
    "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"p\",\"object\":\"o1\"}"
  let line_b =
    "{\"id\":\"a#2\",\"author\":\"a\",\"clock\":2,\"kind\":\"fact\",\"subject\":\"s\",\"predicate\":\"q\",\"object\":\"o2\"}"
  // 中间行损坏（有尾换行/非末行）——数据损坏不得静默跳过
  let torn_mid = line_a + "\nbroken\n" + line_b
  match decode_events_jsonl(torn_mid) {
    Ok(_) => abort("mid-stream corruption should be rejected")
    Err(err) => assert_eq(err.code(), "E_IMPORT_FAILED")
  }
  // 尾部带尾换行的破损行（非写入中断特征）——拒绝
  let torn_end = line_a + "\n{\"id\":\"broken"
  match decode_events_jsonl(torn_end + "\n") {
    Ok(_) => abort("torn line with trailing newline should be rejected")
    Err(err) => assert_eq(err.code(), "E_IMPORT_FAILED")
  }
}

///|
test "d2: semantic errors at tail still rejected (not torn)" {
  // 完整 JSON 但语义校验失败（缺字段）——数据损坏而非撕裂，尾部也拒绝
  let missing =
    "{\"id\":\"a#1\",\"author\":\"a\",\"clock\":1,\"kind\":\"fact\"}"
  match decode_events_jsonl(missing) {
    Ok(_) => abort("semantic error at tail should be rejected")
    Err(err) => assert_eq(err.code(), "E_IMPORT_FAILED")
  }
}

///|
test "d2: torn events.jsonl restores box with full prefix via import" {
  // 端到端：撕裂事件流经 import_events_jsonl → 盒可打开，事件数 = 完整
  // 前缀，stateHash 与前缀重放一致
  let box = expect_box(create_box("d2-restore", agent_id="agent:d2"))
  let _ = expect_event(box.put_fact("repo", "alpha", "v1"))
  let _ = expect_event(box.put_fact("repo", "beta", "v2"))
  let good = box.export_events_jsonl()
  let torn = good + "{\"id\":\"agent:d2#3\",\"author\":\"agent:d2\",\"clock\":3"
  let restored = expect_box(
    import_events_jsonl(torn, "d2-restore"),
  )
  assert_eq(restored.event_count(), 2)
  let expected = expect_box(import_events_jsonl(good, "d2-restore"))
  assert_eq(restored.state_hash(), expected.state_hash())
}


///|
test "d2: snapshot+delta path equivalent to direct import (state hash)" {
  // 内核复现组合恢复等价性：前缀快照（import_box）+ delta 增量
  // （apply_delta_events）的 stateHash 必须与全量直载一致——bridge 组合
  // 恢复实测 eventCount 相同但 hash 不同（d2_wal_probe），内核层复现定位
  let box = expect_box(create_box("d2-equiv-src", agent_id="agent:d2"))
  for i in 1..=100 {
    let _ = expect_event(box.put_fact("repo", "k\{i}", "val\{i}"))
  }
  // 原始行切片（零重编码——export 的行即 import 的合法输入）
  let raw_lines : Array[String] = []
  for line in box.export_events_jsonl().split("\n") {
    let owned = line.to_owned()
    if !owned.is_blank() {
      raw_lines.push(owned)
    }
  }
  assert_eq(raw_lines.length(), 100)
  // 前缀快照盒：前 50 事件直载 → export_text（LOOMDB1）
  let head_parts : Array[String] = []
  for i in 0..<50 {
    head_parts.push(raw_lines[i])
  }
  let snap_box = expect_box(
    import_events_jsonl(head_parts.join("\n"), "d2-equiv"),
  )
  let snap_text = snap_box.export_text()
  // 组合恢复：import_box(snap_text) + delta（后 50 事件）增量应用
  let combined = expect_box(import_box(snap_text, "agent:d2"))
  let tail_text_parts : Array[String] = []
  for i in 50..<100 {
    tail_text_parts.push(raw_lines[i])
  }
  let tail = match decode_events_jsonl(tail_text_parts.join("\n")) {
    Ok(events) => events
    Err(err) => abort("tail decode failed: \{err.code()}")
  }
  let applied = combined.apply_delta_events(tail)
  assert_eq(applied, 50)
  // 直载：100 事件全量
  let direct = expect_box(
    import_events_jsonl(raw_lines.join("\n"), "d2-equiv"),
  )
  assert_eq(combined.event_count(), direct.event_count())
  // 事件数组逐事件对比（归约前的事件流一致性——events 同则 hash 异 =
  // 归约非确定；events 异 = 组合路径的事件序/集问题）
  assert_eq(combined.events.length(), direct.events.length())
  for i in 0..<combined.events.length() {
    assert_eq(combined.events[i].id, direct.events[i].id)
    assert_eq(combined.events[i].clock, direct.events[i].clock)
  }
  assert_eq(combined.state_hash(), direct.state_hash())
}
