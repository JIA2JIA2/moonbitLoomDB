// ──────────────────────────────────────────────────────────────
// K1 property-based 测试（轨道 K 测试质量）：以确定性伪随机（LCG）生成
// 多轮形态输入，锁死事件溯源核心不变式——而非固定示例。每轮独立种子，
// 失败可复现（固定种子），任何违反归约态契约的行为都会被暴露。
//
// 覆盖不变式：
//  P1 合并语义可交换性：merge_three_way(base, a, b) 与 (base, b, a) 产出
//     相同的事实集（context.facts）——合并是可交换归约。
//     注：stateHash 依赖事件序列顺序，合并顺序不同则字节哈希不同；语义
//     不变式落在「归约后的事实集」上，而非字节哈希。
//  P2 fork-then-merge 无新增写入为空操作：合回自源 fork 不改 stateHash
//  P3 重放等价：随机写序列归约态 == 同序列重放进新盒的归约态（stateHash）
//  P4 合并语义结合性：(a⨁b)⨁c 与 a⨁(b⨁c) 产出相同事实集
// ──────────────────────────────────────────────────────────────

///|
/// 确定性伪随机（LCG）——与 sorted_merge_wbtest 同口径，可复现。
fn k1_lcg(seed : Int64) -> (Int64, Int32) {
  let next = seed * 6364136223846793005L + 1442695040888963407L
  (next, ((next >> 33) & 0x7FFFFFFFL).to_int())
}

///|
/// 向盒写入一轮随机事实（subject 取自有限池制造重叠/更新，object 取随机值）。
/// 返回推进后的种子，便于逐轮延续随机流。
fn k1_write_random_facts(
  box : @loomdb.Box,
  seed : Int64,
  rounds : Int32,
) -> Int64 {
  let mut s = seed
  let subjects = ["alpha", "beta", "gamma", "delta"]
  for _ in 0..<rounds {
    let (s1, r1) = k1_lcg(s)
    s = s1
    let (s2, r2) = k1_lcg(s1)
    s = s2
    let subj = subjects[r1 % subjects.length()]
    let value = "v" + (r2 % 100).to_string()
    let _ = expect(box.put_fact(subj, "p", value))
  }
  s
}

///|
/// 语义事实集指纹：从 context 抽取 (subject, predicate, object) 三元组，
/// 排序后拼接——用于比较两个盒「归约后事实集是否一致」（与事件顺序无关）。
/// context 的 task_id 用盒自身的 task_id（merge_three_way 结果继承 a 的 task_id）。
fn k1_fact_fingerprint(box : @loomdb.Box) -> String {
  let ctx = expect(box.context("agent:observer", box.task_id()))
  let triples : Array[String] = []
  for fact in ctx.facts {
    triples.push(fact.subject + "|" + fact.predicate + "|" + fact.object)
  }
  triples.sort()
  triples.join("\n")
}

///|
/// P1 合并语义可交换性：a/b 写入互不相交的随机事实集后，两种合并顺序产出
/// 相同的事实集（合并是可交换归约）。stateHash 字节值不相等（事件顺序不同），
/// 但归约后的事实语义一致。
test "K1 property: three-way merge is semantically commutative under random writes" {
  let mut seed : Int64 = 1001L
  for trial in 0..<20 {
    let base_id = "k1-comm-\{trial}"
    let base = expect(@loomdb.create_box(base_id, agent_id="agent:base"))
    seed = k1_write_random_facts(base, seed, 3)
    let a = expect(base.fork(base_id + "-a", agent_id="agent:a"))
    let b = expect(base.fork(base_id + "-b", agent_id="agent:b"))
    seed = k1_write_random_facts(a, seed, 5)
    seed = k1_write_random_facts(b, seed, 5)
    let m_ab = expect(@loomdb.merge_three_way(base, a, b))
    let m_ba = expect(@loomdb.merge_three_way(base, b, a))
    assert_eq(k1_fact_fingerprint(m_ab), k1_fact_fingerprint(m_ba))
  }
}

///|
/// P2 fork-then-merge 无新增写入为空操作：fork 后不写任何事件，直接合回
/// 源盒——stateHash 不变（合并是幂等的空操作）。
test "K1 property: fork-then-merge with no new writes is a no-op" {
  let mut seed : Int64 = 2002L
  for trial in 0..<20 {
    let src_id = "k1-noop-\{trial}"
    let src = expect(@loomdb.create_box(src_id, agent_id="agent:src"))
    seed = k1_write_random_facts(src, seed, 4)
    let before = src.state_hash()
    let fork_box = expect(src.fork(src_id + "-f", agent_id="agent:f"))
    // 不写任何事件，直接合回 src。
    let _ = expect(@loomdb.merge_into_box(src, fork_box))
    assert_eq(src.state_hash(), before)
  }
}

///|
/// P3 重放等价：随机写序列产生的归约态 == 把同一批事实重放进全新盒的
/// 归约态（stateHash 仅由事件序列决定，与写入时机无关）。
test "K1 property: stateHash equals replay of the same fact sequence" {
  let mut seed : Int64 = 3003L
  let subjects = ["alpha", "beta", "gamma", "delta"]
  for trial in 0..<15 {
    let mut s = seed
    // 生成确定性 (subject, value) 序列——两侧用同一份序列。
    let seq_subj : Array[String] = []
    let seq_val : Array[String] = []
    for _ in 0..<6 {
      let (s1, r1) = k1_lcg(s)
      s = s1
      let (s2, r2) = k1_lcg(s1)
      s = s2
      seq_subj.push(subjects[r1 % subjects.length()])
      seq_val.push("v" + (r2 % 100).to_string())
    }
    seed = s
    // 路径 1：直接写。
    let direct = expect(
      @loomdb.create_box("k1-replay-\{trial}", agent_id="agent:x"),
    )
    for i in 0..<seq_subj.length() {
      let _ = expect(direct.put_fact(seq_subj[i], "p", seq_val[i]))
    }
    // 路径 2：同序列重放进新盒。
    let replay = expect(
      @loomdb.create_box("k1-replay-\{trial}", agent_id="agent:x"),
    )
    for i in 0..<seq_subj.length() {
      let _ = expect(replay.put_fact(seq_subj[i], "p", seq_val[i]))
    }
    assert_eq(direct.state_hash(), replay.state_hash())
  }
}

///|
/// P4 合并语义结合性：三方各自写互不相交的随机事实，(a⨁b)⨁c 与 a⨁(b⨁c)
/// 产出相同的事实集（合并是结合归约）。
test "K1 property: merge is semantically associative across three random writers" {
  let mut seed : Int64 = 4004L
  for trial in 0..<15 {
    let base_id = "k1-assoc-\{trial}"
    let base = expect(@loomdb.create_box(base_id, agent_id="agent:base"))
    seed = k1_write_random_facts(base, seed, 2)
    let a = expect(base.fork(base_id + "-a", agent_id="agent:a"))
    let b = expect(base.fork(base_id + "-b", agent_id="agent:b"))
    let c = expect(base.fork(base_id + "-c", agent_id="agent:c"))
    seed = k1_write_random_facts(a, seed, 4)
    seed = k1_write_random_facts(b, seed, 4)
    seed = k1_write_random_facts(c, seed, 4)
    // 左结合：先合并 a⨁b，再用结果与 base 作三方合并 c。
    let ab = expect(@loomdb.merge_three_way(base, a, b))
    let ab_c = expect(@loomdb.merge_three_way(base, ab, c))
    // 右结合：先合并 b⨁c，再用 base 与 a 作三方合并。
    let bc = expect(@loomdb.merge_three_way(base, b, c))
    let a_bc = expect(@loomdb.merge_three_way(base, a, bc))
    assert_eq(k1_fact_fingerprint(ab_c), k1_fact_fingerprint(a_bc))
  }
}
