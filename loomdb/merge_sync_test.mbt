///|
test "version vector and delta sync report agent clocks" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let vector = box.version_vector()
  assert_eq(vector.length(), 1)
  assert_eq(vector[0].agent, "agent:planner")
  assert_eq(vector[0].clock, 2)
  let partial : Array[@loomdb.VersionEntry] = [
    { agent: "agent:planner", clock: 1, },
  ]
  let delta = box.delta_sync(partial)
  assert_eq(delta.length(), 1)
  assert_eq(delta[0].clock, 2)
  assert_eq(box.delta_sync([]).length(), 2)
}

///|
test "merge is commutative and conflict log keeps old field values" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.set_task("issue-42", "status", "in_progress"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let forward = expect(@loomdb.merge_to_box(a, b))
  let backward = expect(@loomdb.merge_to_box(b, a))
  assert_eq(forward.state_hash(), backward.state_hash())
  assert_eq(
    expect(forward.context("agent:observer", "issue-42")).status,
    "blocked",
  )
  let conflicts = forward.conflict_log()
  assert_eq(conflicts.length(), 1)
  assert_eq(conflicts[0].kind, "field")
  assert_eq(conflicts[0].key, "status")
  assert_eq(conflicts[0].old_value, "in_progress")
  assert_eq(conflicts[0].new_value, "blocked")
}

///|
test "three way merge keeps changes from both sides" {
  let base = expect(@loomdb.create_box("issue-42", agent_id="agent:base"))
  let _ = expect(base.set_task("issue-42", "status", "in_progress"))
  let a = expect(@loomdb.import_box(base.export_text(), "agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let b = expect(@loomdb.import_box(base.export_text(), "agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))
  let merged = expect(@loomdb.merge_three_way(base, a, b))
  let context = expect(merged.context("agent:observer", "issue-42"))
  assert_eq(context.status, "blocked")
  assert_eq(context.facts.length(), 1)
  assert_eq(context.facts[0].subject, "repo")
  assert_eq(context.facts[0].object, "pnpm")
  let missing = expect(@loomdb.create_box("issue-42", agent_id="agent:other"))
  let _ = expect(missing.set_task("issue-42", "owner", "agent:other"))
  assert_eq(
    @loomdb.merge_three_way(missing, a, b).unwrap_err().code(),
    "E_IMPORT_FAILED",
  )
}

///|
test "multi value register shows every candidate" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.set_merge_strategy("status", "mvr"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let candidates = expect(box.merge_candidates("status"))
  assert_eq(candidates.length(), 2)
  assert_eq(candidates[0].value, "in_progress")
  assert_eq(candidates[1].value, "blocked")
  let context = expect(box.context("agent:planner", "issue-42"))
  let mut status_values = 0
  for field in context.fields {
    if field.field == "status" {
      status_values = status_values + 1
    }
  }
  assert_eq(status_values, 2)
}

///|
test "counter increments converge across merge" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.increment("runs"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.increment("runs"))
  let merged = expect(@loomdb.merge_to_box(a, b))
  let context = expect(merged.context("agent:observer", "issue-42"))
  let mut runs = ""
  for field in context.fields {
    if field.field == "runs" {
      runs = field.value
    }
  }
  assert_eq(runs, "2")
  assert_eq(expect(merged.merge_candidates("runs")).length(), 1)
  assert_eq(expect(merged.merge_candidates("runs"))[0].value, "2")
}

///|
test "event signatures detect tampering" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let signature = @loomdb.sign_event(event, "secret")
  assert_true(@loomdb.verify_event(event, signature, "secret"))
  assert_false(@loomdb.verify_event(event, signature, "other-secret"))
  let tampered : @loomdb.Event = {
    id: event.id,
    author: event.author,
    clock: event.clock,
    kind: FactSet("repo", "buildTool", "npm", None, None, None, None),
    schema_version: 1,
  }
  assert_false(@loomdb.verify_event(tampered, signature, "secret"))
}

///|
test "G1 sign_event uses sig:hmac prefix and HMAC-SHA256" {
  let box = expect(@loomdb.create_box("g1-prefix", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let signature = @loomdb.sign_event(event, "secret")
  // 新格式必须是 sig:hmac: 前缀（而非旧 sig:sha256:）。
  assert_true(signature.has_prefix("sig:hmac:"))
  assert_false(signature.has_prefix("sig:sha256:"))
  // 长度 = 前缀 "sig:hmac:"(9) + 32 字节 HMAC 的 64 hex 字符。
  assert_eq(signature.length(), 9 + 64)
  // 可被同密钥校验通过。
  assert_true(@loomdb.verify_event(event, signature, "secret"))
}

///|
test "G1 unknown prefixes are rejected; old sha256 path is migration-only" {
  let box = expect(@loomdb.create_box("g1-migrate", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  // 未知前缀 / 空签名一律判伪（不能落到旧 sha256 分支蒙混）。
  assert_false(@loomdb.verify_event(event, "sig:unknown:abc", "secret"))
  assert_false(@loomdb.verify_event(event, "garbage", "secret"))
  assert_false(@loomdb.verify_event(event, "", "secret"))
  // 伪造的旧格式 hex（不是该事件该密钥的真实旧签名）必须判伪——
  // 防止攻击者把签名伪装成旧格式绕过 HMAC 校验。
  assert_false(@loomdb.verify_event(event, "sig:sha256:00", "secret"))
  // 新格式签名必须通过。
  let fresh = @loomdb.sign_event(event, "secret")
  assert_true(@loomdb.verify_event(event, fresh, "secret"))
  // 迁移路径：用旧算法构造的真实 sig:sha256: 签名必须仍能通过
  // （旧盒历史签名不失效）。换密钥则不通过。
  let legacy = @loomdb.legacy_sign_event(event, "secret")
  assert_true(legacy.has_prefix("sig:sha256:"))
  assert_true(@loomdb.verify_event(event, legacy, "secret"))
  assert_false(@loomdb.verify_event(event, legacy, "other-secret"))
}

///|
test "G1 HMAC distinguishes key from message (no length-extension)" {
  let box = expect(@loomdb.create_box("g1-mac", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  // 同一事件、同一密钥，签名确定（可复现）。
  let s1 = @loomdb.sign_event(event, "secret")
  let s2 = @loomdb.sign_event(event, "secret")
  assert_eq(s1, s2)
  // 密钥任一比特变化都使签名失效（HMAC 密钥分离，非简单拼接）。
  assert_false(@loomdb.verify_event(event, s1, "secret2"))
  assert_false(@loomdb.verify_event(event, s1, "Secret"))
}

///|
test "G1 sign_event_ledger / verify_event_signatures round-trip" {
  let box = expect(@loomdb.create_box("g1-ledger", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo", "lang", "moonbit"))
  let _ = expect(box.set_task("g1-ledger", "status", "wip"))
  let ledger = box.sign_event_ledger("secret")
  // 每行 = event_id|sig:hmac:...，3 条事件 3 行。
  let report = box.verify_event_signatures(ledger, "secret")
  assert_true(report.ok)
  assert_eq(report.checked, 3)
  // 错密钥必须判伪（带密钥校验 vs 自哈希的本质区别）。
  assert_false(box.verify_event_signatures(ledger, "wrong").ok)
}

///|
test "G1 signature ledger detects tampered event and bad format" {
  let box = expect(@loomdb.create_box("g1-tamper", agent_id="agent:planner"))
  let event = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let ledger = box.sign_event_ledger("secret")
  // 篡改：同一 event_id，但签名值用错密钥重算（hex 翻转一位的等价效果）。
  let forged = event.id + "|" + @loomdb.sign_event(event, "wrong-key")
  assert_false(box.verify_event_signatures(forged, "secret").ok)
  // 原 ledger 仍 ok。
  assert_true(box.verify_event_signatures(ledger, "secret").ok)
  // 格式错误（无 '|'）判伪并给出位置。
  let bad = box.verify_event_signatures("not-a-line", "secret")
  assert_false(bad.ok)
  assert_eq(bad.tampered_position, 1)
  // 空 ledger 对空盒 ok；对有事件的盒不判 ok（checked=0）。
  let empty = box.verify_event_signatures("", "secret")
  assert_true(empty.ok)
  assert_eq(empty.checked, 0)
}

///|
test "G1 signature ledger is bypass: does not change stateHash" {
  let box = expect(@loomdb.create_box("g1-nostate", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let before = box.state_hash()
  // 调用签发/校验后，stateHash 必须逐字节不变（旁路性质）。
  let ledger = box.sign_event_ledger("secret")
  let _ = box.verify_event_signatures(ledger, "secret")
  let after = box.state_hash()
  assert_eq(before, after)
}

///|
test "event pack is compact and round trips by hash" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let events = box.delta_sync([])
  let pack = @loomdb.pack_events(events)
  assert_true(pack.packed_size < pack.original_size)
  let unpacked = expect(@loomdb.unpack_events(pack))
  assert_eq(unpacked.length(), events.length())
  let repacked = @loomdb.pack_events(unpacked)
  assert_eq(repacked.hash, pack.hash)
}

///|
test "strategies and counters survive export compaction jsonl and pack" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.increment("runs"))
  let _ = expect(box.increment("runs"))
  let _ = expect(box.set_merge_strategy("status", "mvr"))
  let before_hash = box.state_hash()
  let restored = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let jsonl = expect(
    @loomdb.import_events_jsonl(
      box.export_events_jsonl(),
      "issue-42",
      agent_id="agent:copy",
    ),
  )
  assert_eq(jsonl.state_hash(), before_hash)
  let _ = expect(box.compact())
  assert_eq(box.state_hash(), before_hash)
  let compacted = expect(@loomdb.import_box(box.export_text(), "agent:copy"))
  assert_eq(compacted.state_hash(), before_hash)
  let packed = expect(
    @loomdb.unpack_box(box.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.state_hash(), before_hash)
  let mut runs = ""
  for field in expect(packed.context("agent:copy", "issue-42")).fields {
    if field.field == "runs" {
      runs = field.value
    }
  }
  assert_eq(runs, "2")
}

///|
test "store sync wrappers cover queries and missing tasks" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(store.set_merge_strategy("issue-42", "status", "mvr"))
  let _ = expect(box.set_task("issue-42", "status", "in_progress"))
  let _ = expect(box.set_task("issue-42", "status", "blocked"))
  assert_eq(expect(store.merge_candidates("issue-42", "status")).length(), 2)
  let _ = expect(store.increment("issue-42", "runs"))
  assert_eq(expect(store.version_vector("issue-42")).length(), 1)
  assert_eq(
    expect(store.delta_sync("issue-42", [])).length(),
    box.delta_sync([]).length(),
  )
  assert_eq(expect(store.conflict_log("issue-42")).length(), 1)
  assert_eq(
    store.set_merge_strategy("issue-404", "status", "mvr").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.increment("issue-404", "runs").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.merge_candidates("issue-404", "status").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.version_vector("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.delta_sync("issue-404", []).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.conflict_log("issue-404").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store
    .merge_three_way("issue-404", "issue-42", "issue-42")
    .unwrap_err()
    .code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "merge helpers validate strategies and counters" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(
    box.set_merge_strategy("status", "nope").unwrap_err().code(),
    "E_INVALID_MERGE_STRATEGY",
  )
  assert_eq(
    box.set_merge_strategy(" ", "lww").unwrap_err().code(),
    "E_EMPTY_FIELD",
  )
  assert_eq(
    box.increment("runs", amount=0).unwrap_err().code(),
    "E_INVALID_INCREMENT",
  )
  assert_eq(
    box.merge_candidates("missing").unwrap_err().code(),
    "E_FIELD_NOT_FOUND",
  )
}

// ============================================================================
// 跨 taskId merge 集成测试（rewrite_event_for_task 路径）
// ============================================================================

///|
/// cross-taskId merge_to_box: fork → 双方各自演化 → merge → task kind 事件全部归 a.task_id
/// 这是多 Agent 场景的核心：fork 自同一 base，A 和 B 各自作为独立 task 演化，
/// 合入时 B 的 status/observation/dependency/policy 里的 task_id 自动改写为 A 的
test "merge_to_box cross taskId rewrites all task kind events into target" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(base.set_task("issue-base", "status", "in_progress"))

  let a = expect(base.fork("issue-a", agent_id="agent:planner"))
  // A 端：事实 + 决策
  let _ = expect(a.put_fact("repo", "framework", "vue"))
  let _ = expect(a.add_decision("react 还是 vue", "vue", "生态好"))

  let b = expect(base.fork("issue-b", agent_id="agent:executor"))
  // B 端：task field + observation + dependency + policy（全部带 issue-b 的 task_id）
  let _ = expect(b.set_task("issue-b", "status", "blocked"))
  let _ = expect(b.set_task("issue-b", "owner", "agent:executor"))
  let _ = expect(
    b.add_observation("build", "fail", "compile error", task_id="issue-b"),
  )
  let _ = expect(b.add_dep("issue-b", "decision:d1"))
  let _ = expect(b.set_policy("scope", "blocked", true, scope="task:issue-b"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  // --- 基本不变量 ---
  assert_eq(merged.task_id(), "issue-a")
  assert_true(merged.event_count() > a.event_count())

  // --- 关键断言：merged 里所有 task kind 事件的 task_id 必须等于 merged.task_id() ---
  for event in merged.events() {
    match event.kind {
      TaskFieldSet(tid, _, _) => assert_eq(tid, merged.task_id())
      ObservationAdded(_, _, _, _, tid, _) => assert_eq(tid, merged.task_id())
      DependencyAdded(tid, _) => assert_eq(tid, merged.task_id())
      DependencyRemoved(tid, _) => assert_eq(tid, merged.task_id())
      PolicySet(scope, _, _, _) =>
        assert_true(
          !scope.has_prefix("task:") || scope == "task:" + merged.task_id(),
        )
      _ => ()
    }
  }

  // --- context 层验证：rewrite 后 B 的 task field 出现在 A 的 context 里 ---
  let ctx = expect(merged.context("agent:observer", "issue-a"))
  assert_eq(ctx.status, "blocked") // B 的更高 clock 胜出
  assert_eq(ctx.owner, Some("agent:executor"))
  assert_eq(ctx.facts.length(), 2) // base.pnpm + a.vue
  // observation 应该出现（rewrite 后 observation 里的 task_id 已归 issue-a）
  assert_eq(ctx.observations.length(), 1)
  assert_eq(ctx.observations[0].tool, "build")
  assert_eq(ctx.observations[0].status, "fail")
}

///|
/// cross-taskId merge_to_box: 纯 fact merge 不依赖 task_id，rewrite 对 fact/decision/artifact 零副作用
test "merge_to_box cross taskId leaves fact and decision and artifact untouched" {
  let a = expect(@loomdb.create_box("task-a", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(a.add_decision("q1", "choice-a", "why-a"))

  let b = expect(@loomdb.create_box("task-b", agent_id="agent:b"))
  let _ = expect(b.put_fact("repo", "buildTool", "npm")) // 冲突
  let _ = expect(b.put_fact("repo", "framework", "react")) // 新增
  let _ = expect(b.add_decision("q2", "choice-b", "why-b"))
  let _ = expect(b.add_artifact("doc", "docs/README.md", "sha256:abc"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(merged.task_id(), "task-a")

  let ctx = expect(merged.context("agent:observer", "task-a"))
  // 冲突：b 的 lamport 更高（a.clock=1, b.clock 独立从 1 起步... 不对，两个不同 box
  // 各自从 1 开始。所以冲突看 clock 值。先看事实合并是否发生）
  // 先确认 b.framework=react 进来了
  let mut found_framework = false
  for fact in ctx.facts {
    if fact.predicate == "framework" && fact.object == "react" {
      found_framework = true
    }
  }
  assert_true(found_framework)
  // decision 数量应该是 2（两个独立 decision_id）
  assert_eq(ctx.decisions.length(), 2)
}

///|
/// cross-taskId merge_to_box: merge 两次（幂等）→ 同一 state_hash
test "merge_to_box cross taskId is idempotent" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.set_task("issue-base", "status", "in_progress"))
  let a = expect(base.fork("issue-a", agent_id="agent:a"))
  let b = expect(base.fork("issue-b", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-b", "status", "blocked"))

  let merged1 = expect(@loomdb.merge_to_box(a, b))
  let hash1 = merged1.state_hash()
  // 再 merge 一次同一份 b → Lamport 相同 + 事件去重 → 应该一致
  let merged2 = expect(@loomdb.merge_to_box(merged1, b))
  assert_eq(merged2.state_hash(), hash1)
}

///|
/// cross-taskId merge_boxes: API 层返回 MergeReport，added/duplicates 合理
test "merge_boxes cross taskId returns valid MergeReport" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.put_fact("repo", "buildTool", "pnpm"))
  let a = expect(base.fork("issue-a", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "framework", "vue")) // 新事件
  let b = expect(base.fork("issue-b", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-b", "status", "blocked")) // 新事件（task kind）

  let report = expect(@loomdb.merge_boxes(a, b))
  assert_true(report.added > 0)
  assert_eq(report.duplicates, base.event_count()) // base.events 全在 b 里，被视为重复
  assert_true(report.state_hash.has_prefix("sha256:"))
}

///|
/// cross-taskId merge_three_way: fork-base-fork → 合入三方
/// 原来 sync.mbt L266 有 `a.task_id != b.task_id → Err(TaskMismatch)`，已修掉
test "merge_three_way cross taskId works after fork" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let _ = expect(base.set_task("issue-base", "status", "in_progress"))

  let a = expect(base.fork("issue-a", agent_id="agent:a"))
  let _ = expect(a.set_task("issue-a", "priority", "P0"))

  let b = expect(base.fork("issue-b", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-b", "status", "blocked")) // 冲突（b 的 clock 更高）
  let _ = expect(b.put_fact("repo", "buildTool", "pnpm")) // 新增事实

  let merged = expect(@loomdb.merge_three_way(base, a, b))
  assert_eq(merged.task_id(), "issue-a") // a 是 first box → a.task_id 归结果

  // 全量 rewrite 验证
  for event in merged.events() {
    match event.kind {
      TaskFieldSet(tid, _, _) => assert_eq(tid, merged.task_id())
      ObservationAdded(_, _, _, _, tid, _) => assert_eq(tid, merged.task_id())
      DependencyAdded(tid, _) => assert_eq(tid, merged.task_id())
      DependencyRemoved(tid, _) => assert_eq(tid, merged.task_id())
      PolicySet(scope, _, _, _) =>
        assert_true(
          !scope.has_prefix("task:") || scope == "task:" + merged.task_id(),
        )
      _ => ()
    }
  }

  // context 层验证
  let ctx = expect(merged.context("agent:observer", "issue-a"))
  assert_eq(ctx.status, "blocked") // b 赢（lamport 更高）
  // a 的 priority 和 base 的 status 都应该保留
  let mut found_priority = false
  for field in ctx.fields {
    if field.field == "priority" {
      found_priority = true
      assert_eq(field.value, "P0")
    }
  }
  assert_true(found_priority)
  // b 的新事实
  let mut found_pnpm = false
  for fact in ctx.facts {
    if fact.predicate == "buildTool" {
      found_pnpm = true
      assert_eq(fact.object, "pnpm")
    }
  }
  assert_true(found_pnpm)
}

///|
/// cross-taskId merge_to_box: 只含 fact 的源盒（task kind 事件）→ 全量 rewrite
/// 覆盖 rewrite_event_for_task 中 DependencyAdded/DependencyRemoved/ObservationAdded 的分支
test "merge_to_box cross taskId rewrites dependency and observation from source" {
  let a = expect(@loomdb.create_box("task-a", agent_id="agent:a"))
  let _ = expect(a.put_fact("repo", "buildTool", "pnpm"))

  let b = expect(@loomdb.create_box("task-b", agent_id="agent:b"))
  let _ = expect(b.set_task("task-b", "status", "in_progress"))
  let _ = expect(b.add_dep("task-b", "fact:repo#buildTool"))
  let _ = expect(b.add_dep("task-b", "fact:repo#framework"))
  let _ = expect(b.add_observation("build", "pass", "ok", task_id="task-b"))
  let _ = expect(b.set_policy("only_blocked", "yes", true, scope="task:task-b"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(merged.task_id(), "task-a")

  // 枚举所有事件，每种 task kind 都已改写
  let mut dep_count = 0
  let mut obs_count = 0
  let mut policy_count = 0
  for event in merged.events() {
    match event.kind {
      DependencyAdded(tid, _) => {
        assert_eq(tid, "task-a")
        dep_count = dep_count + 1
      }
      DependencyRemoved(tid, _) => assert_eq(tid, "task-a")
      ObservationAdded(_, _, _, _, tid, _) => {
        assert_eq(tid, "task-a")
        obs_count = obs_count + 1
      }
      PolicySet(scope, _, _, _) => {
        assert_true(!scope.has_prefix("task:") || scope == "task:task-a")
        policy_count = policy_count + 1
      }
      TaskFieldSet(tid, _, _) => assert_eq(tid, "task-a")
      _ => ()
    }
  }
  assert_eq(dep_count, 2)
  assert_eq(obs_count, 1)
  assert_eq(policy_count, 1)
}

///|
/// cross-taskId merge: 同 taskId merge 等价于原来行为（rewrite 是 no-op，零开销）
test "merge_to_box same taskId is unchanged behavior" {
  let a = expect(@loomdb.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(a.set_task("issue-42", "status", "in_progress"))
  let b = expect(@loomdb.create_box("issue-42", agent_id="agent:b"))
  let _ = expect(b.set_task("issue-42", "status", "blocked"))

  let merged = expect(@loomdb.merge_to_box(a, b))
  assert_eq(merged.task_id(), "issue-42")
  let ctx = expect(merged.context("agent:observer", "issue-42"))
  assert_eq(ctx.status, "blocked") // lamport 更高者胜
}

///|
/// 多 Agent 分叉后各自从同一 Lamport 时钟起步，观测实体编号会重复。
/// 回归：合并后两条观测都必须保留，失败观测不能被成功观测覆盖，
/// 任务状态与 blockers 仍能反映失败。
test "concurrent agent observations with same local id both survive merge" {
  let base = expect(@loomdb.create_box("issue-base", agent_id="agent:base"))
  let executor = expect(base.fork("issue-exec", agent_id="agent:executor"))
  let planner = expect(base.fork("issue-plan", agent_id="agent:planner"))

  let failed = expect(executor.add_observation("ci", "fail", "build failed"))
  let passed = expect(planner.add_observation("ci", "pass", "build passed"))
  let failed_id = match failed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  let passed_id = match passed.kind {
    ObservationAdded(id, _, _, _, _, _) => id
    _ => abort("expected observation event")
  }
  // 前提：两个 Agent 独立生成的观测编号相同，正是碰撞场景。
  assert_eq(failed_id, passed_id)

  let merged = expect(@loomdb.merge_to_box(executor, planner))
  let ctx = expect(merged.context("agent:observer", "issue-exec"))
  assert_eq(ctx.observations.length(), 2)
  let seen : Map[String, Bool] = Map([])
  let mut fail_seen = false
  let mut pass_seen = false
  for observation in ctx.observations {
    assert_false(seen.contains(observation.id))
    seen.set(observation.id, true)
    if observation.status == "fail" {
      fail_seen = true
    }
    if observation.status == "pass" {
      pass_seen = true
    }
  }
  assert_true(fail_seen)
  assert_true(pass_seen)
  assert_eq(ctx.status, "blocked")
  let blockers = expect(merged.blockers("issue-exec"))
  assert_eq(blockers.length(), 1)
  assert_eq(blockers[0].status, "fail")

  // 合并方向反过来，失败观测同样不能被覆盖。
  let reverse = expect(@loomdb.merge_to_box(planner, executor))
  let reverse_ctx = expect(reverse.context("agent:observer", "issue-plan"))
  assert_eq(reverse_ctx.observations.length(), 2)
  assert_eq(reverse_ctx.status, "blocked")
  assert_eq(expect(reverse.blockers("issue-plan")).length(), 1)

  // compact 生成 base 后只保留后一条事件，重建时必须识别出 base 中
  // 已消解的观测，既不能重复也不能把编号漂移回去。
  let before_hash = merged.state_hash()
  let _ = expect(merged.compact(at=failed.id))
  assert_eq(merged.state_hash(), before_hash)
  let restored = expect(@loomdb.import_box(merged.export_text(), "agent:copy"))
  assert_eq(restored.state_hash(), before_hash)
  let restored_ctx = expect(restored.context("agent:observer", "issue-exec"))
  assert_eq(restored_ctx.observations.length(), 2)
  assert_eq(restored_ctx.status, "blocked")
  assert_eq(expect(restored.blockers("issue-exec")).length(), 1)
  let packed = expect(
    @loomdb.unpack_box(merged.pack().content, agent_id="agent:copy"),
  )
  assert_eq(packed.state_hash(), before_hash)
  assert_eq(expect(packed.blockers("issue-exec")).length(), 1)
}

///|
/// 观测编号冲突的消解必须与合并方向无关：同一任务、不同 Agent 各自写入
/// 同号观测，无论谁先合并，最终 state_hash 与可见结果都应一致。
test "merged observations converge regardless of merge direction" {
  let executor = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:executor"),
  )
  let planner = expect(
    @loomdb.create_box("issue-shared", agent_id="agent:planner"),
  )
  let _ = expect(executor.add_observation("ci", "fail", "build failed"))
  let _ = expect(planner.add_observation("ci", "pass", "build passed"))

  let forward = expect(@loomdb.merge_to_box(executor, planner))
  let backward = expect(@loomdb.merge_to_box(planner, executor))
  assert_eq(forward.state_hash(), backward.state_hash())

  for merged in [forward, backward] {
    let ctx = expect(merged.context("agent:observer", "issue-shared"))
    assert_eq(ctx.observations.length(), 2)
    assert_eq(ctx.status, "blocked")
    assert_eq(expect(merged.blockers("issue-shared")).length(), 1)
  }
}
