// ── E 轨测试：E1 compact 三方合并 / E2 版本向量缓存 / E5 冲突可观测 / E7 合并 dry-run
// ── 等价性主线：compact 路径与全量路径 stateHash 逐字节一致；dry-run 与实际合并一致

///|
/// E1：compact 后的三方合并与全量三方合并 stateHash/context 逐字节一致。
/// compact 路径用 import_box 复制同源盒（事件 id 与全量路径完全一致——
/// hash 可比的前提）；a 侧全量 compact（独有增量吸收进 base 合法），b 侧
/// 只吸收公共段（独有增量必须显式可合并）。
test "merge_three_way compacted sources match full merge stateHash" {
  let base = expect(@loomdb.create_box("e1-merge", agent_id="agent:base"))
  for i in 1..<=5 {
    let _ = expect(base.put_fact("s\{i}", "p", "v\{i}"))
  }
  let a = expect(base.fork("e1-a", agent_id="agent:a"))
  let b = expect(base.fork("e1-b", agent_id="agent:b"))
  let _ = expect(a.put_fact("s1", "p", "a1"))
  let _ = expect(a.set_task("e1-a", "status", "in_progress"))
  let _ = expect(b.put_fact("s2", "p", "b1"))
  let _ = expect(b.add_decision("q1", "c1", "r1"))
  // 全量路径（a/b 不变异）
  let full = expect(@loomdb.merge_three_way(base, a, b))
  // compact 路径：同源复制（事件 id 一致）
  let a_cmp = expect(@loomdb.import_box(a.export_text(), "agent:a"))
  let b_cmp = expect(@loomdb.import_box(b.export_text(), "agent:b"))
  assert_eq(a_cmp.state_hash(), a.state_hash())
  assert_eq(b_cmp.state_hash(), b.state_hash())
  let _ = expect(a_cmp.compact())
  let _ = expect(b_cmp.compact(at="E5"))
  let merged = expect(@loomdb.merge_three_way(base, a_cmp, b_cmp))
  assert_eq(merged.state_hash(), full.state_hash())
  let full_ctx = expect(full.context("agent:observer", "e1-a"))
  let merged_ctx = expect(merged.context("agent:observer", "e1-a"))
  assert_eq(merged_ctx.facts.length(), full_ctx.facts.length())
  assert_eq(merged_ctx.status, full_ctx.status)
  assert_eq(merged_ctx.decisions.length(), full_ctx.decisions.length())
}

///|
/// E1：单向 compact（仅 a 有 base，b 全量）同样与全量合并等价。
test "merge_three_way single-sided compact matches full merge" {
  let base = expect(@loomdb.create_box("e1-single", agent_id="agent:base"))
  for i in 1..<=4 {
    let _ = expect(base.put_fact("s\{i}", "p", "v\{i}"))
  }
  let a = expect(base.fork("e1-sa", agent_id="agent:a"))
  let b = expect(base.fork("e1-sb", agent_id="agent:b"))
  let _ = expect(a.put_fact("s1", "p", "a1"))
  let _ = expect(b.add_observation("ci", "pass", "ok"))
  let full = expect(@loomdb.merge_three_way(base, a, b))
  let a_cmp = expect(@loomdb.import_box(a.export_text(), "agent:a"))
  let b_cmp = expect(@loomdb.import_box(b.export_text(), "agent:b"))
  let _ = expect(a_cmp.compact())
  let _ = expect(b_cmp.compact(at="E4"))
  let merged = expect(@loomdb.merge_three_way(base, a_cmp, b_cmp))
  assert_eq(merged.state_hash(), full.state_hash())
}

///|
/// E1 关键防护：counter 累加字段不得因 base 段事件重放而双计——
/// a increment 后全量 compact（事件被吸收进 base），b increment 后合并，
/// 总计数 = 2（若 base 段过滤失效，a 的 increment 重放会双计 = 3）。
test "merge_three_way compacted counter is not double-counted" {
  let base = expect(@loomdb.create_box("e1-counter", agent_id="agent:base"))
  for i in 1..<=3 {
    let _ = expect(base.put_fact("s\{i}", "p", "v\{i}"))
  }
  let a = expect(base.fork("e1-ca", agent_id="agent:a"))
  let b = expect(base.fork("e1-cb", agent_id="agent:b"))
  let _ = expect(a.increment("runs"))
  let _ = expect(b.increment("runs"))
  let full = expect(@loomdb.merge_three_way(base, a, b))
  let a_cmp = expect(@loomdb.import_box(a.export_text(), "agent:a"))
  let b_cmp = expect(@loomdb.import_box(b.export_text(), "agent:b"))
  let _ = expect(a_cmp.compact())
  let _ = expect(b_cmp.compact(at="E3"))
  let merged = expect(@loomdb.merge_three_way(base, a_cmp, b_cmp))
  assert_eq(merged.state_hash(), full.state_hash())
  let full_ctx = expect(full.context("agent:observer", "e1-ca"))
  let merged_ctx = expect(merged.context("agent:observer", "e1-ca"))
  assert_eq(merged_ctx.fields.length(), full_ctx.fields.length())
}

///|
/// E2：版本向量缓存与 base 段并入——多 author、compact 后仍含 base 段
/// author 的 max clock；缓存命中与增量维护结果一致。
test "version_vector cache includes base segment and tracks appends" {
  let base = expect(@loomdb.create_box("e2-vv", agent_id="agent:base"))
  for i in 1..<=3 {
    let _ = expect(base.put_fact("s\{i}", "p", "v\{i}"))
  }
  let a = expect(base.fork("e2-a", agent_id="agent:a"))
  let _ = expect(a.put_fact("s1", "p", "a1"))
  // 切点 compact（at=E3）：仅吸收 base 段 3 事件（agent:base），a 的事件
  // 保留显式——version_vector = base 段 author（base.last_event_id 推导）
  // + delta 段 author
  let _ = expect(a.compact(at="E3"))
  let vv = a.version_vector()
  // agent:base 来自 base 段（base.clock=3）、agent:a 来自显式事件（clock=4）
  assert_eq(vv.length(), 2)
  assert_eq(vv[0].agent, "agent:a")
  assert_eq(vv[0].clock, 4)
  assert_eq(vv[1].agent, "agent:base")
  assert_eq(vv[1].clock, 3)
  // 缓存命中：重复调用一致
  let vv_again = a.version_vector()
  assert_eq(vv_again.length(), vv.length())
  // 增量维护：append 后 agent:a 推进
  let _ = expect(a.put_fact("s4", "p", "a2"))
  let vv_after = a.version_vector()
  assert_eq(vv_after[0].clock, 5)
}

///|
/// E5：冲突统计聚合 + 确定性建议（fact 覆盖与 field 多值两类）。
test "conflict_stats aggregates counts with deterministic suggestions" {
  let a = expect(@loomdb.create_box("e5-stats", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "tool", "npm"))
  let b = expect(@loomdb.create_box("e5-stats", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "tool", "pnpm"))
  let _ = expect(b.set_task("e5-stats", "status", "open"))
  let _ = expect(a.set_task("e5-stats", "status", "closed"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let stats = merged.conflict_stats()
  assert_eq(stats.total, stats.field_conflicts + stats.fact_conflicts)
  assert_true(stats.total >= 2)
  assert_true(stats.fact_conflicts >= 1)
  assert_true(stats.field_conflicts >= 1)
  // 建议确定性：重复调用一致
  let stats_again = merged.conflict_stats()
  assert_eq(stats_again.total, stats.total)
  assert_eq(stats_again.suggestions.length(), stats.suggestions.length())
  // fact 建议文案
  let mut has_fact_tip = false
  let mut has_field_tip = false
  for tip in stats.suggestions {
    if tip.contains("fact 'repo#tool'") {
      has_fact_tip = true
    }
    if tip.contains("field 'status'") && tip.contains("set_merge_strategy") {
      has_field_tip = true
    }
  }
  assert_true(has_fact_tip)
  assert_true(has_field_tip)
}

///|
/// E7：三方合并 dry-run 与实际合并一致（stateHash/合入事件数/冲突），
/// 且 a/b 不变异。
test "merge_three_way_dry_run matches actual merge without mutation" {
  let base = expect(@loomdb.create_box("e7-three", agent_id="agent:base"))
  for i in 1..<=3 {
    let _ = expect(base.put_fact("s\{i}", "p", "v\{i}"))
  }
  let a = expect(base.fork("e7-a", agent_id="agent:a"))
  let b = expect(base.fork("e7-b", agent_id="agent:b"))
  let _ = expect(a.put_fact("s1", "p", "a1"))
  let _ = expect(b.put_fact("s1", "p", "b1"))
  let _ = expect(b.add_decision("q1", "c1", "r1"))
  let a_hash = a.state_hash()
  let b_hash = b.state_hash()
  let dry = expect(@loomdb.merge_three_way_dry_run(base, a, b))
  // dry-run 不变异
  assert_eq(a.state_hash(), a_hash)
  assert_eq(b.state_hash(), b_hash)
  let actual = expect(@loomdb.merge_three_way(base, a, b))
  // 预览与实际一致：stateHash 逐字节、合入事件数、事件 id 归属
  assert_eq(dry.state_hash_after, actual.state_hash())
  let expected_new = actual.event_count() - a.event_count()
  assert_eq(dry.new_event_count, expected_new)
  assert_eq(dry.new_event_ids.length(), expected_new)
  // 冲突预览：actual 后冲突表中 new_event_id ∈ dry.new_event_ids 的条目
  let new_set : Map[String, Bool] = Map([])
  for id in dry.new_event_ids {
    new_set.set(id, true)
  }
  let actual_new_conflicts : Array[@loomdb.ConflictEntry] = []
  for entry in actual.conflict_log() {
    if new_set.contains(entry.new_event_id) {
      actual_new_conflicts.push(entry)
    }
  }
  assert_eq(dry.new_conflicts.length(), actual_new_conflicts.length())
}

///|
/// E7：二元合并 dry-run 与 merge_boxes 实际结果一致（含跨 taskId rewrite）。
test "merge_dry_run matches merge_boxes report" {
  let a = expect(@loomdb.create_box("e7-two", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "tool", "npm"))
  let b = expect(@loomdb.create_box("e7-two", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "tool", "pnpm"))
  let _ = expect(b.set_task("e7-two", "status", "open"))
  let a_hash = a.state_hash()
  let dry = expect(a.merge_dry_run(b))
  // dry-run 不变异
  assert_eq(a.state_hash(), a_hash)
  let actual = expect(@loomdb.merge_boxes(a, b))
  assert_eq(actual.state_hash, dry.state_hash_after)
  assert_eq(actual.added, dry.new_event_count)
  assert_eq(actual.new_events.length(), dry.new_event_ids.length())
  // compact 源拒绝（与 merge_boxes 同语义）
  let _ = expect(a.compact())
  match a.merge_dry_run(b) {
    Ok(_) => abort("expected E_COMPACTED_SOURCE on compacted dry-run")
    Err(error) => assert_eq(error.code(), "E_COMPACTED_SOURCE")
  }
}
