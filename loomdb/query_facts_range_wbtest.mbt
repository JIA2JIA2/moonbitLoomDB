// ──────────────────────────────────────────────────────────────
// P2-11 字段级范围索引等价锁死：Box::query_facts（valid_from 排序索引
// + 四维度过滤）与手工线性扫描（独立实现同语义）结果逐元素一致——
// 四字段双端闭区间 / None 字段语义（valid_from 缺失在有约束端不匹配、
// valid_to None 直通、confidence None=-1.0 值域）/ retracted 排除 /
// 排序（key 序与 confidence 序）。
// ──────────────────────────────────────────────────────────────

///|
fn qr_unwrap_e(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("qr op failed: \{err.code()}")
  }
}

///|
/// 手工线性参照（独立实现）：遍历 fact_views 基线，按 FactRange 语义过滤
/// （valid_from/valid_to 缺失在有约束端不匹配、confidence None=-1.0）。
fn qr_linear_reference(
  views : Array[FactView],
  range : FactRange,
) -> Array[FactView] {
  let out : Array[FactView] = []
  for view in views {
    let mut ok = true
    match range.valid_from_from {
      Some(from) =>
        match view.valid_from {
          Some(value) => if value < from { ok = false }
          None => ok = false
        }
      None => ()
    }
    if ok {
      match range.valid_from_to {
        Some(to) =>
          match view.valid_from {
            Some(value) => if value.compare(to) > 0 { ok = false }
            None => ok = false
          }
        None => ()
      }
    }
    if ok {
      match range.valid_to_from {
        Some(from) =>
          match view.valid_to {
            Some(value) => if value.compare(from) < 0 { ok = false }
            None => ok = false
          }
        None => ()
      }
    }
    if ok {
      match range.valid_to_to {
        Some(to) =>
          match view.valid_to {
            Some(value) => if value.compare(to) > 0 { ok = false }
            None => ok = false
          }
        None => ()
      }
    }
    if ok {
      let confidence = match view.confidence {
        Some(value) => value
        None => -1.0
      }
      match range.confidence_min {
        Some(min) => if confidence < min { ok = false }
        None => ()
      }
      if ok {
        match range.confidence_max {
          Some(max) => if confidence > max { ok = false }
          None => ()
        }
      }
    }
    if ok {
      match range.clock_from {
        Some(from) => if view.clock < from { ok = false }
        None => ()
      }
      if ok {
        match range.clock_to {
          Some(to) => if view.clock > to { ok = false }
          None => ()
        }
      }
    }
    if ok {
      out.push(view)
    }
  }
  out
}

///|
fn qr_vf(view : FactView) -> String {
  match view.valid_from {
    Some(v) => v
    None => "<None>"
  }
}

///|
fn qr_same_ids(a : Array[FactView], b : Array[FactView]) -> Bool {
  if a.length() != b.length() {
    return false
  }
  let mut i = 0
  while i < a.length() {
    if a[i].event_id != b[i].event_id {
      return false
    }
    i += 1
  }
  true
}

///|
test "query_facts range index == linear reference (4 fields + None semantics)" {
  let box = match create_box("qr-range", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 事件集：valid_from/confidence 变体（valid_to 由 retract 产生）
  qr_unwrap_e(
    box.put_fact(
      "repo",
      "f1",
      "v1",
      valid_from="2026-01-01",
      valid_to="2026-06-30",
      confidence=0.9,
    ),
  )
  qr_unwrap_e(
    box.put_fact(
      "repo",
      "f2",
      "v2",
      valid_from="2026-03-01",
      valid_to="2026-12-31",
      confidence=0.5,
    ),
  )
  qr_unwrap_e(
    box.put_fact("repo", "f3", "v3", valid_from="2026-05-01", confidence=0.2),
  )
  // f4：无 valid_from/valid_to/confidence（None 语义三连）
  qr_unwrap_e(box.put_fact("repo", "f4", "v4"))
  // retract f2 产生 retracted 状态（不入索引）
  qr_unwrap_e(box.retract_fact("repo", "f2"))
  // f1 的 valid_at 直断（fact_views 外的独立检查——定位丢条根因）
  let f1_state = match box.facts.get("repo\u{1f}f1") {
    Some(state) => state
    None => abort("f1 state missing from facts map")
  }
  if !f1_state.valid_at("2026-06-30") {
    let vf_text = match f1_state.valid_from {
      Some(v) => v
      None => "<None>"
    }
    let vt_text = match f1_state.valid_to {
      Some(v) => v
      None => "<None>"
    }
    abort(
      "f1 valid_at false: vf=" +
      vf_text +
      " vt=" +
      vt_text +
      " retracted=" +
      f1_state.retracted.to_string(),
    )
  }
  let baseline = box.fact_views("2026-06-30", "key") // f1 valid_to=06-30 当天仍有效（valid_at 含端点）
  if baseline.length() != 3 {
    let detail : Array[String] = []
    for view in baseline {
      let to_text = match view.valid_to {
        Some(v) => v
        None => "<None>"
      }
      detail.push(
        "pred=" + view.predicate + " vf=" + qr_vf(view) + " vt=" + to_text,
      )
    }
    abort("baseline mismatch: " + detail.join(" ;; "))
  }
  assert_eq(baseline.length(), 3) // f2 retracted 排除

  // 形态 1：全 None range = 基线全集（retracted 排除后）
  let all = box.query_facts(
    {
      valid_from_from: None,
      valid_from_to: None,
      valid_to_from: None,
      valid_to_to: None,
      clock_from: None,
      clock_to: None,
      confidence_min: None,
      confidence_max: None,
    },
    "key",
  )
  assert_eq(all.length(), baseline.length())
  assert_true(qr_same_ids(all, baseline))

  // 形态 2：valid_from 窗口 [2026-01-01, 2026-04-01] → f1（f3=2026-05 出窗）
  let range_from = {
    valid_from_from: Some("2026-01-01"),
    valid_from_to: Some("2026-04-01"),
    valid_to_from: None,
    valid_to_to: None,
    clock_from: None,
    clock_to: None,
    confidence_min: None,
    confidence_max: None,
  }
  let by_from = box.query_facts(range_from, "key")
  let ref_from = qr_linear_reference(baseline, range_from)
  if by_from.length() != ref_from.length() {
    let detail : Array[String] = []
    for view in by_from {
      detail.push("BY pred=" + view.predicate + " vf=" + qr_vf(view))
    }
    for view in ref_from {
      detail.push("REF pred=" + view.predicate + " vf=" + qr_vf(view))
    }
    abort("by_from/ref_from mismatch: " + detail.join(" ;; "))
  }
  assert_true(qr_same_ids(by_from, ref_from))
  assert_eq(by_from.length(), 1)
  assert_eq(by_from[0].predicate, "f1")

  // 形态 3：valid_to 窗口 [2026-06-01, 2026-12-31] → f1（valid_to=06-30）
  let range_to = {
    valid_from_from: None,
    valid_from_to: None,
    valid_to_from: Some("2026-06-01"),
    valid_to_to: Some("2026-12-31"),
    clock_from: None,
    clock_to: None,
    confidence_min: None,
    confidence_max: None,
  }
  let by_to = box.query_facts(range_to, "key")
  let ref_to = qr_linear_reference(baseline, range_to)
  assert_eq(by_to.length(), ref_to.length())
  assert_true(qr_same_ids(by_to, ref_to))
  assert_eq(by_to.length(), 1)
  assert_eq(by_from[0].predicate, "f1")

  // 形态 4：confidence ≥ 0.5 → f1（0.9）；f3（0.2）不命中；f4（None=-1）不命中
  let range_conf = {
    valid_from_from: None,
    valid_from_to: None,
    valid_to_from: None,
    valid_to_to: None,
    clock_from: None,
    clock_to: None,
    confidence_min: Some(0.5),
    confidence_max: None,
  }
  let by_conf = box.query_facts(range_conf, "key")
  let ref_conf = qr_linear_reference(baseline, range_conf)
  assert_eq(by_conf.length(), ref_conf.length())
  assert_true(qr_same_ids(by_conf, ref_conf))
  assert_eq(by_conf.length(), 1)
  assert_eq(by_conf[0].predicate, "f1")

  // 形态 5：clock 窗口 [1, 3] → f1(clock1)/f3(clock3)
  let range_clock = {
    valid_from_from: None,
    valid_from_to: None,
    valid_to_from: None,
    valid_to_to: None,
    clock_from: Some(1),
    clock_to: Some(3),
    confidence_min: None,
    confidence_max: None,
  }
  let by_clock = box.query_facts(range_clock, "key")
  let ref_clock = qr_linear_reference(baseline, range_clock)
  assert_eq(by_clock.length(), ref_clock.length())
  assert_true(qr_same_ids(by_clock, ref_clock))
  assert_eq(by_clock.length(), 2)

  // 形态 6：组合（valid_from 窗口 + confidence_min）→ 交集
  let range_combo = {
    valid_from_from: Some("2026-01-01"),
    valid_from_to: None,
    valid_to_from: None,
    valid_to_to: None,
    clock_from: None,
    clock_to: None,
    confidence_min: Some(0.8),
    confidence_max: None,
  }
  let by_combo = box.query_facts(range_combo, "key")
  let ref_combo = qr_linear_reference(baseline, range_combo)
  assert_eq(by_combo.length(), ref_combo.length())
  assert_true(qr_same_ids(by_combo, ref_combo))
  assert_eq(by_combo.length(), 1)

  // 形态 7：confidence 序
  let by_conf_order = box.query_facts(
    {
      valid_from_from: None,
      valid_from_to: None,
      valid_to_from: None,
      valid_to_to: None,
      clock_from: None,
      clock_to: None,
      confidence_min: None,
      confidence_max: None,
    },
    "confidence",
  )
  assert_eq(by_conf_order.length(), 3)
  assert_eq(by_conf_order[0].predicate, "f1") // 0.9 最高
  assert_eq(by_conf_order[1].predicate, "f3") // 0.2 次高
  assert_eq(by_conf_order[2].predicate, "f4") // None=-1.0 最低
}
