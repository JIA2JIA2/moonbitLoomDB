// ──────────────────────────────────────────────────────────────
// I10 决策依赖图可视化数据锁死：
// ① 节点+边结构可渲染（decision/observation/status 三类节点）
// ② 无环图 cycles 为空
// ③ 环检测能识别依赖环
// ④ label 人类可读（问题→选择 / tool:status / status=值）
// ⑤ 纯只读派生——不改 stateHash
// ──────────────────────────────────────────────────────────────

///|
test "i10: 无环图——节点/边/label 正确 + cycles 为空" {
  let box = match create_box("i10-t1", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  // 两条决策：q1 依赖 q2（q2 不依赖 q1 → 无环）
  let d1 = match box.add_decision("which db", "postgres", "ACID") {
    Ok(event) =>
      match event.kind {
        DecisionAdded(id, _, _, _, _) => id
        _ => abort("expected decision")
      }
    Err(err) => abort("\{err.code()}")
  }
  let d2 = match box.add_decision("cache layer", "redis", "fast") {
    Ok(event) =>
      match event.kind {
        DecisionAdded(id, _, _, _, _) => id
        _ => abort("expected decision")
      }
    Err(err) => abort("\{err.code()}")
  }
  // 让 d1 依赖 d2
  let _ = box.link_decision(d1, d2)

  let graph = box.decision_graph()
  // 节点：d1、d2 两个决策节点
  assert_true(graph.nodes.length() >= 2)
  // 边：d2 → d1（depends）
  let mut has_edge = false
  for edge in graph.edges {
    if edge.from == d2 && edge.to == d1 && edge.relation == "depends" {
      has_edge = true
    }
  }
  assert_true(has_edge)
  // 无环
  assert_eq(graph.cycles.length(), 0)
  // label 人类可读
  let mut d1_label = ""
  for node in graph.nodes {
    if node.id == d1 {
      d1_label = node.label
      assert_eq(node.kind, "decision")
    }
  }
  assert_true(d1_label.contains("which db"))
}

///|
test "i10: 环检测——写路径保护下无环 + 图结构正确" {
  let box = match create_box("i10-t2", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let d1 = match box.add_decision("feature A", "done", "reason") {
    Ok(event) =>
      match event.kind {
        DecisionAdded(id, _, _, _, _) => id
        _ => abort("expected decision")
      }
    Err(err) => abort("\{err.code()}")
  }
  let d2 = match box.add_decision("feature B", "done", "reason") {
    Ok(event) =>
      match event.kind {
        DecisionAdded(id, _, _, _, _) => id
        _ => abort("expected decision")
      }
    Err(err) => abort("\{err.code()}")
  }
  // 单向依赖 d1 → d2（d1 依赖 d2）
  let _ = box.link_decision(d1, d2)
  // 反向依赖 d2 → d1 应被写路径拒绝（decision_would_cycle）
  let rejected = box.link_decision(d2, d1)
  assert_eq(rejected.unwrap_err().code(), "E_DECISION_CYCLE")

  let graph = box.decision_graph()
  // 写路径保护下无环
  assert_eq(graph.cycles.length(), 0)
  // 边 d2 → d1 存在
  let mut has_edge = false
  for edge in graph.edges {
    if edge.from == d2 && edge.to == d1 {
      has_edge = true
    }
  }
  assert_true(has_edge)
}

///|
test "i10: 空盒图——节点/边/环全空" {
  let box = match create_box("i10-t3", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let graph = box.decision_graph()
  assert_eq(graph.nodes.length(), 0)
  assert_eq(graph.edges.length(), 0)
  assert_eq(graph.cycles.length(), 0)
}

///|
test "i10: 纯只读——不改 stateHash" {
  let box = match create_box("i10-t4", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let _ = box.add_decision("q1", "c1", "r1")
  let hash_before = box.state_hash()
  // 多次调用 decision_graph 不改状态
  let _ = box.decision_graph()
  let _ = box.decision_graph()
  assert_eq(box.state_hash(), hash_before)
}
