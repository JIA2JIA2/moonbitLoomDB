// ── C6 IVF 索引持久化测试：dump/load roundtrip、锚绑定、精准失效 ──

///|
/// 3 维向量构造：簇簇形态（前半 [1,0,0] 附近、后半 [0,1,0] 附近），
/// LCG 伪随机扰动（确定性——复用 C5 wbtest 的种子模式）
fn c6_vec(id_seed : Int32, cluster : Int32, rng_state : Int32) -> Array[Double] {
  let mut state = rng_state
  let vec : Array[Double] = []
  for d in 0..<3 {
    state = (state * 1103515245 + 12345) & 0x7FFFFFFF
    let jitter = (state % 100).to_double() / 1000.0
    let base = if (id_seed + d) % 2 == cluster { 1.0 } else { 0.0 }
    vec.push(base + jitter)
  }
  vec
}

///|
fn c6_unwrap_text(result : Result[String, LoomError]) -> String {
  match result {
    Ok(value) => value
    Err(err) => abort("ivf dump failed: \{err.code()}")
  }
}

///|
fn c6_unwrap_hits(
  result : Result[Array[VectorHit], LoomError],
) -> Array[VectorHit] {
  match result {
    Ok(value) => value
    Err(err) => abort("search_vectors failed: \{err.code()}")
  }
}

///|
test "c6: ivf dump/load roundtrip is byte-identical" {
  let box = unwrap_box(create_box("c6-roundtrip", agent_id="agent:a"))
  let mut state = 42
  for i in 0..<256 {
    state = (state * 1103515245 + 12345) & 0x7FFFFFFF
    unwrap_event(box.set_vector("emb\{i}", c6_vec(i, i % 2, state)))
  }
  let dumped = c6_unwrap_text(box.ivf_index_dump())
  // String 无 startsWith（moonc 0.1.20261218）——split 后比较头 token
  let dump_header = split_tokens(
    Array::from_iter(dumped.split("\n"))[0].to_owned(),
  )
  assert_true(dump_header.length() == 2 && dump_header[0] == "LOOMIVF1")
  // 重开语义：新盒重放同一数据 → dump 逐字节一致（确定性 k-means）
  let box2 = unwrap_box(create_box("c6-roundtrip2", agent_id="agent:a"))
  let mut state2 = 42
  for i in 0..<256 {
    state2 = (state2 * 1103515245 + 12345) & 0x7FFFFFFF
    unwrap_event(box2.set_vector("emb\{i}", c6_vec(i, i % 2, state2)))
  }
  let dumped2 = c6_unwrap_text(box2.ivf_index_dump())
  assert_eq(dumped, dumped2)
  // load → 缓存填充 → 再 dump 逐字节一致（往返无损）
  assert_true(box2.ivf_index_load(dumped))
  let dumped3 = c6_unwrap_text(box2.ivf_index_dump())
  assert_eq(dumped, dumped3)
  // 检索结果一致：load 后 nprobe 检索与重建路径同结果
  let query = [1.0, 0.0, 0.0]
  let hits1 = c6_unwrap_hits(box.search_vectors(query, limit=5, nprobe=2))
  let hits2 = c6_unwrap_hits(box2.search_vectors(query, limit=5, nprobe=2))
  assert_eq(hits1.length(), hits2.length())
  for i in 0..<hits1.length() {
    assert_eq(hits1[i].id, hits2[i].id)
    assert_eq(hits1[i].score, hits2[i].score)
  }
}

///|
/// C6 事件版本绑定：向量集变化 → 锚变 → 旧盘面索引拒绝（惰性重建）；
/// 事实写入/compact 不改向量集 → 锚不变 → 索引复用（精准绑定验收）。
test "c6: anchor binds to vector set precisely" {
  let box = unwrap_box(create_box("c6-anchor", agent_id="agent:a"))
  for i in 0..<130 {
    unwrap_event(box.set_vector("emb\{i}", c6_vec(i, i % 2, 7)))
  }
  let dumped = c6_unwrap_text(box.ivf_index_dump())
  let anchor_before = box.ivf_index_anchor()
  // 事实写入：向量集不变 → 锚不变 → load 命中
  unwrap_event(box.put_fact("repo", "note", "unrelated"))
  assert_eq(box.ivf_index_anchor(), anchor_before)
  assert_true(box.ivf_index_load(dumped))
  // compact：dropped 变但向量集不变 → 锚不变 → 索引仍有效
  let _ = match box.compact() {
    Ok(_) => ()
    Err(err) => abort("compact failed: \{err.code()}")
  }
  assert_eq(box.ivf_index_anchor(), anchor_before)
  assert_true(box.ivf_index_load(dumped))
  // 向量集变化（新增向量）→ 锚变 → 旧盘面索引拒绝
  unwrap_event(box.set_vector("emb-new", [0.5, 0.5, 0.0]))
  assert_true(box.ivf_index_anchor() != anchor_before)
  assert_false(box.ivf_index_load(dumped))
}

///|
/// C6 盘面损坏防御：锚不符/乱文本/成员漂移一律 false（不 panic，K3 风格）。
test "c6: corrupted or stale dump rejected defensively" {
  let box = unwrap_box(create_box("c6-corrupt", agent_id="agent:a"))
  unwrap_event(box.set_vector("emb1", [1.0, 0.0, 0.5]))
  unwrap_event(box.set_vector("emb2", [0.0, 1.0, 0.5]))
  // 锚不符（其他盒的索引）
  assert_false(box.ivf_index_load("LOOMIVF1|sha256:deadbeef\n"))
  // 乱文本
  assert_false(box.ivf_index_load("garbage\nnot an index\n"))
  // 空文本
  assert_false(box.ivf_index_load(""))
  // 头对但成员 vid 不在向量集（漂移）
  let anchor = box.ivf_index_anchor()
  let forged = "LOOMIVF1|" +
    anchor +
    "\ncentroid|3|1.0,0.0,0.0\nmember|0|ghost\n"
  assert_false(box.ivf_index_load(forged))
  // 维度不符（质心 2 维 vs 向量 3 维）
  let forged_dim = "LOOMIVF1|" +
    anchor +
    "\ncentroid|2|1.0,0.0\nmember|0|emb1\n"
  assert_false(box.ivf_index_load(forged_dim))
  // 合法最小索引（1 簇 2 成员）→ 命中
  let valid = "LOOMIVF1|" +
    anchor +
    "\ncentroid|3|1.0,0.0,0.5\nmember|0|emb1\nmember|0|emb2\n"
  assert_true(box.ivf_index_load(valid))
}
