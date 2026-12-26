// ── F2 Store LRU 淘汰测试：容量上限、创建/访问序、statuses 对齐、语义 ──

///|
/// F2 容量淘汰（创建序）：capacity=3 → create A/B/C/D → 最旧 A 淘汰，
/// B/C/D 保留；淘汰后重新 create 允许（BoxExists 不再触发）。
test "f2: capacity evicts oldest by creation order" {
  let store = @loomdb.new_store()
  store.set_capacity(3)
  let _ = expect(store.create_box("f2-a"))
  let _ = expect(store.create_box("f2-b"))
  let _ = expect(store.create_box("f2-c"))
  let _ = expect(store.create_box("f2-d"))
  // A 最旧（创建序 clock 1）→ 淘汰
  assert_true(store.box("f2-a") is None)
  assert_true(store.box("f2-b") is Some(_))
  assert_true(store.box("f2-c") is Some(_))
  assert_true(store.box("f2-d") is Some(_))
  // statuses 对齐：淘汰盒的状态一并移除
  assert_true(store.status("f2-a") is None)
  assert_true(store.status("f2-b") is Some("active"))
  // 淘汰后重新 create 允许（索引已移除）
  let recreated = store.create_box("f2-a")
  assert_true(recreated is Ok(_))
}

///|
/// F2 LRU 访问续约：box() 显式访问刷新时钟——访问过的盒不被淘汰，
/// 淘汰未续约的最旧盒。
test "f2: access renews lru clock" {
  let store = @loomdb.new_store()
  store.set_capacity(3)
  let _ = expect(store.create_box("f2-l-a"))
  let _ = expect(store.create_box("f2-l-b"))
  let _ = expect(store.create_box("f2-l-c"))
  // 显式访问 A（续约——clock 推进至 B/C 之后）
  let _ = store.box("f2-l-a")
  let _ = expect(store.create_box("f2-l-d"))
  // 未续约的最旧 = B（创建序 2 < C 的 3）
  assert_true(store.box("f2-l-a") is Some(_))
  assert_true(store.box("f2-l-b") is None)
  assert_true(store.box("f2-l-c") is Some(_))
  assert_true(store.box("f2-l-d") is Some(_))
}

///|
/// F2 set_capacity 立即淘汰：超限部分按 LRU 即时移除。
test "f2: set_capacity evicts immediately" {
  let store = @loomdb.new_store()
  for i in 1..<=5 {
    let _ = expect(store.create_box("f2-cap\{i}"))
  }
  assert_true(store.has_box("f2-cap1"))
  store.set_capacity(2)
  assert_true(store.box("f2-cap1") is None)
  assert_true(store.box("f2-cap2") is None)
  assert_true(store.box("f2-cap3") is None)
  assert_true(store.box("f2-cap4") is Some(_))
  assert_true(store.box("f2-cap5") is Some(_))
}

///|
/// F2 fork 触发淘汰：fork_box 写入也计入容量与 LRU（fork 序）。
test "f2: fork participates in lru eviction" {
  let store = @loomdb.new_store()
  store.set_capacity(2)
  let _ = expect(store.create_box("f2-fk-src"))
  let _ = expect(store.fork_box("f2-fk-src", "f2-fk-1"))
  let _ = expect(store.fork_box("f2-fk-1", "f2-fk-2"))
  // src 最旧（创建序 1）→ 淘汰；fork 序 1/2 保留
  assert_true(store.box("f2-fk-src") is None)
  assert_true(store.box("f2-fk-1") is Some(_))
  assert_true(store.box("f2-fk-2") is Some(_))
  // 对已淘汰盒操作（Store 层）→ TaskNotFound
  match store.put_fact("f2-fk-src", "s", "p", "v") {
    Ok(_) => abort("expected TaskNotFound on evicted box ops")
    Err(error) => assert_eq(error.code(), "E_TASK_NOT_FOUND")
  }
}

///|
/// F2 默认容量对齐 F1（64）：65 个盒 → 1 个淘汰（首个），64 个保留。
test "f2: default capacity aligned with F1 (64)" {
  let store = @loomdb.new_store()
  for i in 1..<=65 {
    let _ = expect(store.create_box("f2-def\{i}"))
  }
  assert_true(store.box("f2-def1") is None)
  assert_true(store.box("f2-def2") is Some(_))
  assert_true(store.box("f2-def65") is Some(_))
}
