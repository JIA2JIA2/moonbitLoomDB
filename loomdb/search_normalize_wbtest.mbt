// ──────────────────────────────────────────────────────────────
// P2-11 搜索归一化（索引/查询两侧对称）等价锁死：
// 大小写折叠（Hello/HELLO→hello）、空白剥除（多词连续查询）、标点剥除
// （Hello, World!）、CJK 恒等（中文 n-gram 天然覆盖）、emoji 短查询
// fallback、纯标点查询对齐 blank 语义拒绝。
// ──────────────────────────────────────────────────────────────

///|
test "search normalization: case/whitespace/punctuation/CJK/emoji symmetric" {
  let box = match create_box("norm-search", agent_id="agent:a") {
    Ok(b) => b
    Err(err) => abort("\{err.code()}")
  }
  let _ = box.put_fact("repo", "k1", "Hello, World!")
  let _ = box.put_fact("repo", "k2", "中文搜索 测试")
  let _ = box.put_fact("repo", "k3", "emoji 🚀 rocket")
  // 大小写折叠 + 标点/空白剥除：「hello world」≈「Hello, World!」
  assert_eq(box.search("hello world").unwrap().length(), 1)
  assert_eq(box.search("HELLO").unwrap().length(), 1)
  // CJK 恒等 + 空白剥除对称（多词连续查询）
  assert_eq(box.search("中文搜索").unwrap().length(), 1)
  assert_eq(box.search("中文搜索 测试").unwrap().length(), 1)
  // emoji 短查询走 fallback（归一化对称）
  assert_eq(box.search("🚀").unwrap().length(), 1)
  // 纯标点查询：normalize 后为空，对齐 blank 语义拒绝
  assert_eq(box.search("!!!").unwrap_err().code(), "E_INVALID_QUERY")
  // 无命中（gram 全 miss 短路）
  assert_eq(box.search("missingword").unwrap().length(), 0)
  // 命中序确定：同一查询两次结果一致
  let first = box.search("hello world").unwrap()
  let again = box.search("hello world").unwrap()
  assert_eq(first.length(), again.length())
  let mut same = true
  let mut i = 0
  while i < first.length() {
    if first[i].id != again[i].id {
      same = false
      i = first.length()
    }
    i += 1
  }
  assert_true(same)
}
