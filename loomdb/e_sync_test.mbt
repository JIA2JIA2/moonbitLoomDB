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

// ── E4 同步协议：版本向量 + delta 消息收敛 ──

///|
/// E4：双向仅交换 delta 即收敛——peer.apply(src.respond([])) 全量首同步 +
/// src.apply(peer.respond(src 向量)) 增量回传，两端 stateHash 逐字节一致；
/// 重复 apply 幂等（added=0、hash 不变）。
test "sync message bidirectional convergence with idempotent replay" {
  let src = expect(@loomdb.create_box("e4-sync", agent_id="agent:src"))
  for i in 1..<=3 {
    let _ = expect(src.put_fact("s\{i}", "p", "v\{i}"))
  }
  let peer = expect(@loomdb.import_box(src.export_text(), "agent:peer"))
  // 各自演化（先记录 peer 独有事件 id——apply 后 events 索引会变化）
  let _ = expect(src.put_fact("s4", "p", "src-only"))
  let _ = expect(peer.put_fact("s5", "p", "peer-only"))
  let peer_own_id = peer.events()[3].id
  // 双向交换：peer 全量收 src，src 按 src 向量收 peer 增量
  let full_msg = src.sync_respond([])
  let report = expect(peer.sync_apply(full_msg))
  assert_true(report.added >= 1)
  let delta_msg = peer.sync_respond(src.version_vector())
  let report_back = expect(src.sync_apply(delta_msg))
  // delta 特性：只含 src 缺失的事件（peer 独有的 s5）
  assert_eq(delta_msg.events.length(), 1)
  assert_eq(delta_msg.events[0].id, peer_own_id)
  // 收敛
  assert_eq(peer.state_hash(), src.state_hash())
  // 幂等重放：同消息重复 apply
  let before = src.state_hash()
  let replay = expect(src.sync_apply(delta_msg))
  assert_eq(replay.added, 0)
  assert_eq(src.state_hash(), before)
}

///|
/// E4：消息 encode/decode 往返一致；篡改事件内容被完整性哈希拦截；
/// compact 目标可 apply（向量含 base clock，delta 全部晚于 base 段）。
test "sync message encode decode roundtrip with tamper detection" {
  let src = expect(@loomdb.create_box("e4-codec", agent_id="agent:src"))
  for i in 1..<=3 {
    let _ = expect(src.put_fact("s\{i}", "p", "v\{i}"))
  }
  let peer = expect(@loomdb.import_box(src.export_text(), "agent:peer"))
  let _ = expect(src.put_fact("s4", "p", "more"))
  // encode/decode 往返
  let msg = src.sync_respond([])
  let decoded = expect(@loomdb.sync_message_decode(msg.encode()))
  assert_eq(decoded.task_id, msg.task_id)
  assert_eq(decoded.hash, msg.hash)
  assert_eq(decoded.events.length(), msg.events.length())
  assert_eq(decoded.vector.length(), msg.vector.length())
  // 往返后可应用且收敛
  let _ = expect(peer.sync_apply(decoded))
  let _ = expect(src.sync_apply(peer.sync_respond(src.version_vector())))
  assert_eq(peer.state_hash(), src.state_hash())
  // 篡改检测：改事件值 → hash 不匹配 → 拒绝
  let tampered : @loomdb.SyncMessage = {
    task_id: msg.task_id,
    vector: msg.vector,
    events: msg.events,
    hash: "sha256:0000000000000000000000000000000000000000000000000000000000000000",
  }
  match peer.sync_apply(tampered) {
    Ok(_) => abort("expected E_IMPORT_FAILED on tampered sync message")
    Err(error) => assert_eq(error.code(), "E_IMPORT_FAILED")
  }
  // decode 非法输入：未知行类型
  match @loomdb.sync_message_decode("LOOMSYNC1|e4-codec\njunk|line\n") {
    Ok(_) => abort("expected E_IMPORT_FAILED on malformed sync message")
    Err(error) => assert_eq(error.code(), "E_IMPORT_FAILED")
  }
}

///|
/// E4：compact 目标 sync_apply——peer 全量 compact 后向量含 base clock，
/// src 后续 delta 全部晚于 base 段（协议防护通过）且收敛一致。
test "sync apply on compacted target converges" {
  let src = expect(@loomdb.create_box("e4-compact", agent_id="agent:src"))
  for i in 1..<=3 {
    let _ = expect(src.put_fact("s\{i}", "p", "v\{i}"))
  }
  let peer = expect(@loomdb.import_box(src.export_text(), "agent:peer"))
  let _ = expect(src.put_fact("s4", "p", "after-compact"))
  let _ = expect(peer.compact())
  // peer 向量（含 base 段并入的 base clock）→ src 只回传晚于基线的 delta
  let delta_msg = src.sync_respond(peer.version_vector())
  assert_eq(delta_msg.events.length(), 1)
  let _ = expect(peer.sync_apply(delta_msg))
  // src 也吸收 peer 的空增量后两侧一致
  let _ = expect(src.sync_apply(peer.sync_respond(src.version_vector())))
  assert_eq(peer.state_hash(), src.state_hash())
}

// ── E6 合并策略扩展：max 单调极值 + counter 减量 ──

///|
/// E6 max：双向 merge 序无关收敛（5/3 任意顺序 → 5）、幂等重放 hash 不变。
test "max strategy converges order-independently" {
  let a = expect(@loomdb.create_box("e6-max", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("e6-max", agent_id="agent:b"))
  for pair in [a, b] {
    let _ = expect(pair.set_merge_strategy("metric", "max"))
  }
  let _ = expect(a.set_task("e6-max", "metric", "5"))
  let _ = expect(b.set_task("e6-max", "metric", "3"))
  // 双向收敛
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  assert_eq(ab.state_hash(), ba.state_hash())
  let ctx_a = expect(ab.context("agent:observer", "e6-max"))
  let ctx_b = expect(ba.context("agent:observer", "e6-max"))
  assert_eq(ctx_a.fields[0].value, "5")
  assert_eq(ctx_b.fields[0].value, "5")
  // 幂等：重复 merge 同源 → hash 不变
  let again = expect(@loomdb.merge_to_box(ab, b))
  assert_eq(again.state_hash(), ab.state_hash())
}

///|
/// E6 counter 减量（PN-Counter）：increment 3 + decrement 1 → 2，
/// 双向 merge 序无关收敛。
test "counter decrement converges like PN-Counter" {
  let a = expect(@loomdb.create_box("e6-pnc", agent_id="agent:a"))
  let b = expect(@loomdb.create_box("e6-pnc", agent_id="agent:b"))
  let _ = expect(a.increment("runs", amount=3))
  let _ = expect(b.decrement("runs", amount=1))
  let ab = expect(@loomdb.merge_to_box(a, b))
  let ba = expect(@loomdb.merge_to_box(b, a))
  assert_eq(ab.state_hash(), ba.state_hash())
  let ctx_a = expect(ab.context("agent:observer", "e6-pnc"))
  let ctx_b = expect(ba.context("agent:observer", "e6-pnc"))
  assert_eq(ctx_a.fields[0].value, "2")
  assert_eq(ctx_b.fields[0].value, "2")
}

///|
/// E6 monotonic 豁免：max/counter 策略下的同 key 多值写入不构成冲突
/// （conflict_log 与 conflict_stats 均不含条目）。
test "monotonic strategies are exempt from conflict log" {
  let box = expect(@loomdb.create_box("e6-mono", agent_id="agent:a"))
  let _ = expect(box.set_merge_strategy("metric", "max"))
  let _ = expect(box.set_task("e6-mono", "metric", "5"))
  let _ = expect(box.set_task("e6-mono", "metric", "3"))
  let _ = expect(box.set_task("e6-mono", "metric", "4"))
  let _ = expect(box.increment("runs", amount=2))
  let _ = expect(box.increment("runs", amount=5))
  let stats = box.conflict_stats()
  assert_eq(stats.total, 0)
  assert_eq(stats.field_conflicts, 0)
  let log = box.conflict_log()
  assert_eq(log.length(), 0)
}

///|
// H2 乐观并发：写前版本向量校验。基线后若有别的进程抢先写，check_version_conflict
// 返回 true（冲突）；无新写则 false。纯只读校验，不改 stateHash。
test "H2 check_version_conflict detects lost update" {
  let b = expect(@loomdb.create_box("h2-conflict", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  // 快照基线向量（agent:a clock=1）。
  let baseline = b.version_vector()
  // 基线后无新写 → 无冲突。
  assert_false(b.check_version_conflict(baseline))
  // 基线后别的进程抢先写（agent:a clock 推进到 2）。
  let _ = expect(b.put_fact("s2", "p", "v2"))
  assert_true(b.check_version_conflict(baseline))
}

///|
// H2：新作者首次写不判冲突（基线缺失的 agent 视为 0，当前 clock>0 但基线
// 里没有该 agent——属于首次写，不算 lost update）。
test "H2 new author first write is not a conflict" {
  let b = expect(@loomdb.create_box("h2-new", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  // 基线只含 agent:a。
  let baseline = b.version_vector()
  // 新作者 agent:b 首次写——基线里没有 b，但当前向量新增 b。
  // 这不算 lost update（基线快照时 b 还不存在）。
  let _ = expect(b.fork("h2-fork", agent_id="agent:b"))
  assert_false(b.check_version_conflict(baseline))
}

///|
// H2：check_version_conflict 是纯只读校验，不改 stateHash。
test "H2 check_version_conflict is read-only" {
  let b = expect(@loomdb.create_box("h2-ro", agent_id="agent:a"))
  let _ = expect(b.put_fact("s", "p", "v1"))
  let baseline = b.version_vector()
  let before = b.state_hash()
  let _ = b.check_version_conflict(baseline)
  assert_eq(b.state_hash(), before)
}

///|
// H3 多写者合并式写入：两个写者各 fork 分支写不同事实，再 merge_writer_branches
// 统一合并回主盒——主盒应含两方事件，报告聚合 added 数。
test "H3 merge_writer_branches aggregates multiple writers" {
  let store = @loomdb.new_store()
  let main = expect(store.create_box("h3-main", agent_id="agent:main"))
  // 写者 A fork 分支。
  let branch_a = expect(
    store.fork_box("h3-main", "h3-writer-a", agent_id="agent:a"),
  )
  let _ = expect(branch_a.put_fact("a", "p", "from-a"))
  // 写者 B fork 分支。
  let branch_b = expect(
    store.fork_box("h3-main", "h3-writer-b", agent_id="agent:b"),
  )
  let _ = expect(branch_b.put_fact("b", "p", "from-b"))
  // 合并两个分支回主盒。
  let report = expect(
    store.merge_writer_branches("h3-main", ["h3-writer-a", "h3-writer-b"]),
  )
  // 两方各贡献 1 个新事实事件 → added >= 2。
  assert_true(report.added >= 2)
  // 主盒应能查到两方的事实（export_events_jsonl 含 from-a / from-b 字符串）。
  let events_text = main.export_events_jsonl()
  assert_true(events_text.contains("from-a"))
  assert_true(events_text.contains("from-b"))
}

///|
// H3：主盒不存在时返回 TaskNotFound；分支不存在时跳过不中断。
test "H3 merge_writer_branches skips missing branches" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("h3-main2", agent_id="agent:main"))
  // 分支 "ghost" 不存在 → 跳过，不报错。
  let report = expect(store.merge_writer_branches("h3-main2", ["ghost"]))
  assert_eq(report.added, 0)
  // 主盒不存在 → TaskNotFound。
  assert_eq(
    store.merge_writer_branches("nonexistent", []).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
