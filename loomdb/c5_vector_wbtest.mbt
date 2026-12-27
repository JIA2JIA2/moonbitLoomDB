// ──────────────────────────────────────────────────────────────
// C5 向量检索升级验证：
// 1) 纯函数 search_by_vector 小顶堆 top-k（O(N log k) 替代全量排序
//    O(N log N)）——以复刻 C5 前的全量排序实现为基准逐元素对照（含同分
//    tie-break 构造：堆选择「同分且 id 更小则替换」与排序 tie-break
//    「id 升序」同序，遍历顺序无关）；
// 2) IVF 近似检索（opt-in nprobe）：确定性（同数据同结果，k-means 全
//    路径无随机源）、召回率 vs 暴力解、nprobe ≥ 簇数退化精确、VectorSet
//    写后失效重建一致、维度/参数边界。
// ──────────────────────────────────────────────────────────────

///|
/// 复刻 C5 前的全量排序实现（对照基准——独立于被测实现）
fn search_by_vector_via_sort(
  query : Array[Double],
  vectors : Array[VectorEntry],
  limit : Int32?,
) -> Result[Array[VectorHit], LoomError] {
  let hits : Array[VectorHit] = []
  for entry in vectors {
    let mut score = 0.0
    for index in 0..<query.length() {
      score = score + query[index] * entry.vector[index]
    }
    hits.push({ id: entry.id, score, })
  }
  hits.sort_by(fn(a, b) {
    if a.score > b.score {
      -1
    } else if a.score < b.score {
      1
    } else {
      a.id.compare(b.id)
    }
  })
  let result : Array[VectorHit] = []
  for index in 0..<hits.length() {
    match limit {
      Some(maximum) => if index >= maximum { break }
      None => ()
    }
    result.push(hits[index])
  }
  Ok(result)
}

///|
fn assert_hits_eq(a : Array[VectorHit], b : Array[VectorHit]) -> Unit raise {
  assert_eq(a.length(), b.length())
  for i in 0..<a.length() {
    assert_eq(a[i].id, b[i].id)
    assert_true(a[i].score == b[i].score)
  }
}

///|
/// 确定性 LCG 伪随机 [0,1)（固定种子——wbtest 可复现）
fn lcg_next(state : Ref[UInt64]) -> Double {
  state.val = state.val * 6364136223846793005UL + 1442695040888963407UL
  let fraction = (state.val >> 40).to_int64().to_double()
  fraction / 16777216.0
}

///|
fn lcg_vector(state : Ref[UInt64], dim : Int32) -> Array[Double] {
  let vec = Array::make(dim, 0.0)
  for i in 0..<dim {
    vec[i] = lcg_next(state) * 2.0 - 1.0
  }
  vec
}

///|
test "c5: heap top-k identical to sort baseline (random)" {
  // LCG 随机向量集 + limit 各档——堆选择与全量排序截断逐元素一致
  let state : Ref[UInt64] = Ref(12345UL)
  let dim = 8
  let vectors : Array[VectorEntry] = []
  for i in 0..<500 {
    vectors.push({ id: "v\{i}", vector: lcg_vector(state, dim), })
  }
  let query = lcg_vector(state, dim)
  for limit_value in [1, 7, 50, 499, 500] {
    let actual = match search_by_vector(query, vectors, limit=limit_value) {
      Ok(hits) => hits
      Err(err) => abort("search failed: \{err.code()}")
    }
    let expected = match
      search_by_vector_via_sort(query, vectors, Some(limit_value)) {
      Ok(hits) => hits
      Err(err) => abort("baseline failed: \{err.code()}")
    }
    assert_hits_eq(actual, expected)
  }
  // limit 缺省（返回全部）——两路径一致
  assert_hits_eq(
    match search_by_vector(query, vectors) {
      Ok(hits) => hits
      Err(err) => abort("search failed: \{err.code()}")
    },
    match search_by_vector_via_sort(query, vectors, None) {
      Ok(hits) => hits
      Err(err) => abort("baseline failed: \{err.code()}")
    },
  )
}

///|
test "c5: heap top-k tie-break identical to baseline (same-score)" {
  // 同分构造：多条 id 不同但分量完全相同的向量（点积同分）——堆同分
  // 替换语义（id 更小者替换 id 更大者）与全量排序 tie-break（id 升序）
  // 一致，且遍历顺序无关
  let state : Ref[UInt64] = Ref(777UL)
  let dim = 4
  let vectors : Array[VectorEntry] = []
  let tied = lcg_vector(state, dim)
  for i in 0..<30 {
    vectors.push({ id: "tied-\{i}", vector: tied, }) // 全同分
  }
  for i in 0..<70 {
    vectors.push({ id: "rand-\{i}", vector: lcg_vector(state, dim), })
  }
  let query = lcg_vector(state, dim)
  for limit_value in [1, 15, 35, 100] {
    let actual = match search_by_vector(query, vectors, limit=limit_value) {
      Ok(hits) => hits
      Err(err) => abort("search failed: \{err.code()}")
    }
    let expected = match
      search_by_vector_via_sort(query, vectors, Some(limit_value)) {
      Ok(hits) => hits
      Err(err) => abort("baseline failed: \{err.code()}")
    }
    assert_hits_eq(actual, expected)
  }
}

///|
fn expect_hits(
  result : Result[Array[VectorHit], LoomError],
) -> Array[VectorHit] {
  match result {
    Ok(hits) => hits
    Err(err) => abort("vector search failed: \{err.code()}")
  }
}

///|
/// 聚类分布向量盒（c 簇中心 + 每簇 LCG 扰动成员——IVF 索引的典型语料）
fn clustered_vector_box(
  task_id : String,
  clusters : Int32,
  per_cluster : Int32,
  dim : Int32,
  state : Ref[UInt64],
) -> Box {
  let b = expect_box(create_box(task_id, agent_id="agent:c5"))
  for c in 0..<clusters {
    let center = lcg_vector(state, dim)
    for j in 0..<per_cluster {
      let vec = Array::make(dim, 0.0)
      for d in 0..<dim {
        vec[d] = center[d] + (lcg_next(state) * 2.0 - 1.0) * 0.2
      }
      let _ = expect_event(b.set_vector("v\{c}_\{j}", vec))
    }
  }
  b
}

///|
test "c5: ivf deterministic same data same result" {
  // 跨盒确定性：两盒重放**同一数据序列**（种子重置）+ 同 query——
  // Map 迭代序无关、k-means 无随机源 → 结果逐元素一致
  let seed : UInt64 = 20250101UL
  let state : Ref[UInt64] = Ref(seed)
  let b = clustered_vector_box("c5-det", 16, 50, 16, state) // 800 向量
  let query_state = state.val
  let query = lcg_vector(state, 16)
  let first = expect_hits(b.search_vectors(query, limit=10, nprobe=4))
  let second = expect_hits(b.search_vectors(query, limit=10, nprobe=4))
  assert_hits_eq(first, second)
  // 重放同数据同 query
  state.val = seed
  let b2 = clustered_vector_box("c5-det2", 16, 50, 16, state)
  state.val = query_state
  let query2 = lcg_vector(state, 16)
  // 数据一致性硬校验（防测试自身构造漂移）
  for d in 0..<16 {
    assert_true(query[d] == query2[d])
  }
  let cross = expect_hits(b2.search_vectors(query2, limit=10, nprobe=4))
  assert_hits_eq(first, cross)
}

///|
test "c5: ivf recall vs brute force on clustered data" {
  let state : Ref[UInt64] = Ref(987654UL)
  let b = clustered_vector_box("c5-recall", 32, 60, 16, state) // 1920 向量
  let total = 1920
  let mut matched = 0
  let mut probed = 0
  for q in 0..<10 {
    let query = lcg_vector(state, 16)
    let exact = expect_hits(b.search_vectors(query, limit=10))
    let approx = expect_hits(b.search_vectors(query, limit=10, nprobe=8))
    let exact_ids : Map[String, Bool] = Map([])
    for hit in exact {
      exact_ids.set(hit.id, true)
    }
    for hit in approx {
      match exact_ids.get(hit.id) {
        Some(_) => matched = matched + 1
        None => ()
      }
    }
    probed = probed + 10
  }
  let recall = matched.to_double() / probed.to_double()
  // 32 簇 nprobe=8（25% 簇）的召回率下界——确定性数据 + 确定性算法 →
  // 数值固定可写死；阈值取实测余量（本数据实测 0.99+，取 0.85 防未来
  // k-means 轮数/簇数微调波动）
  assert_true(recall >= 0.85)
}

///|
test "c5: nprobe >= clusters degrades to exact result" {
  let state : Ref[UInt64] = Ref(555UL)
  let b = clustered_vector_box("c5-degrade", 8, 40, 12, state) // 320 向量 → 3 簇
  let query = lcg_vector(state, 12)
  let exact = expect_hits(b.search_vectors(query, limit=15))
  let full_probe = expect_hits(b.search_vectors(query, limit=15, nprobe=64))
  assert_hits_eq(exact, full_probe)
}

///|
test "c5: ivf invalidation on set_vector rebuilds consistent index" {
  let state : Ref[UInt64] = Ref(321UL)
  let b = clustered_vector_box("c5-invalidate", 8, 30, 12, state) // 240 → 2 簇
  let query = lcg_vector(state, 12)
  let _ = expect_hits(b.search_vectors(query, limit=5, nprobe=2)) // 建索引
  // 写路径：新增向量（缓存失效）+ 覆盖已有向量（缓存失效）
  let new_vec = lcg_vector(state, 12)
  let _ = expect_event(b.set_vector("brand-new", new_vec))
  let _ = expect_event(b.set_vector("v0_0", new_vec)) // 覆盖
  // 全簇探测（nprobe 足够大 = 精确等价）必须包含新 id 且与精确路径一致
  let approx = expect_hits(b.search_vectors(query, limit=242, nprobe=999))
  let exact = expect_hits(b.search_vectors(query, limit=242))
  assert_hits_eq(approx, exact)
  let found : Map[String, Bool] = Map([])
  for hit in approx {
    found.set(hit.id, true)
  }
  assert_true(found.get("brand-new") is Some(_))
}

///|
test "c5: vector event jsonl roundtrip (P2-13 encode/decode symmetry)" {
  // P2-13 对称修复：encode_events_jsonl 有 "kind":"vector" 行但 decode
  // 缺失（导出事件流重导入报 ImportFailed 且丢向量归约态）。往返锁死：
  // 混合事件流解码 → 重放 → 向量归约态逐分量一致。
  let b = expect_box(create_box("c5-roundtrip", agent_id="agent:c5"))
  let _ = expect_event(b.set_vector("v1", [1.5, -2.25, 3.0]))
  let _ = expect_event(b.set_vector("v2", [0.25, 0.5, 0.75]))
  let _ = expect_event(b.put_fact("repo", "state", "green")) // 混合流
  let jsonl = b.export_events_jsonl()
  let events = match decode_events_jsonl(jsonl) {
    Ok(events) => events
    Err(err) => abort("decode failed: \{err.code()}")
  }
  assert_true(events.length() == 3)
  // replay 返回新盒（不 mutate self）——用返回盒对比向量归约态
  let restored = match
    expect_box(create_box("c5-roundtrip2", agent_id="agent:c5")).replay(events) {
    Ok(box) => box
    Err(err) => abort("replay failed: \{err.code()}")
  }
  for vid in ["v1", "v2"] {
    let origin = match b.vectors.get(vid) {
      Some(vec) => vec
      None => abort("origin missing \{vid}")
    }
    let copied = match restored.vectors.get(vid) {
      Some(vec) => vec
      None => abort("restored missing \{vid}")
    }
    assert_eq(origin.length(), copied.length())
    for d in 0..<origin.length() {
      assert_true(origin[d] == copied[d])
    }
  }
  // dim 与分量数不符 → 格式损坏拒绝
  let bad_line = "{\"id\":\"x\",\"author\":\"agent:c5\",\"clock\":9,\"kind\":\"vector\",\"vectorId\":\"bad\",\"dim\":3,\"components\":[1.0,2.0]}"
  match decode_events_jsonl(bad_line) {
    Ok(_) => abort("expected ImportFailed")
    Err(err) => assert_eq(err.code(), "E_IMPORT_FAILED")
  }
}

///|
test "c5: ivf boundaries (empty box / N<k / dim mismatch / invalid args)" {
  let state : Ref[UInt64] = Ref(9UL)
  // 空盒
  let empty = expect_box(create_box("c5-empty", agent_id="agent:c5"))
  assert_true(expect_hits(empty.search_vectors([1.0], nprobe=1)).length() == 0)
  // N < k（8 向量 → 1 簇）：近似模式可查且与精确一致
  let tiny = clustered_vector_box("c5-tiny", 2, 4, 6, state)
  let query = lcg_vector(state, 6)
  assert_hits_eq(
    expect_hits(tiny.search_vectors(query, limit=8, nprobe=1)),
    expect_hits(tiny.search_vectors(query, limit=8)),
  )
  // 近似模式维度不匹配（对质心校验）
  match tiny.search_vectors([1.0, 2.0], nprobe=1) {
    Ok(_) => abort("expected InvalidVector")
    Err(err) => assert_eq(err.code(), "E_INVALID_VECTOR")
  }
  // 参数校验
  match tiny.search_vectors(query, limit=0) {
    Ok(_) => abort("expected InvalidVector")
    Err(err) => assert_eq(err.code(), "E_INVALID_VECTOR")
  }
  match tiny.search_vectors(query, nprobe=0) {
    Ok(_) => abort("expected InvalidVector")
    Err(err) => assert_eq(err.code(), "E_INVALID_VECTOR")
  }
  match tiny.search_vectors([], limit=1) {
    Ok(_) => abort("expected InvalidVector")
    Err(err) => assert_eq(err.code(), "E_INVALID_VECTOR")
  }
}
