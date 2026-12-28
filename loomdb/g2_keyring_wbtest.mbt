// ──────────────────────────────────────────────────────────────
// G2 密钥轮换与多密钥并存锁死：
// ① add_key 添加版本密钥
// ② rotate 轮换——新增版本设为当前，旧版本保留
// ③ get_key(None) 取当前版本，get_key(Some(v)) 取指定版本
// ④ 非法 key_hex 被拒
// ⑤ 版本冲突被拒
// ⑥ versions() 返回排序版本列表
// ──────────────────────────────────────────────────────────────

///|
/// 生成合法 64 字符 hex 密钥
fn g2_test_key(suffix : String) -> String {
  // 60 字符固定前缀 + 4 字符 suffix = 64
  "00112233445566778899aabbccddeeff00112233445566778899aabbccdd" + suffix
}

///|
test "g2: add_key + get_key + versions" {
  let ring = KeyRing::new()
  assert_eq(ring.current_version(), 0)

  // 添加 v1 密钥
  match ring.add_key(1, g2_test_key("0001")) {
    Ok(_) => ()
    Err(err) => abort("add_key v1 failed: \{err.code()}")
  }
  // 添加 v2 密钥
  match ring.add_key(2, g2_test_key("0002")) {
    Ok(_) => ()
    Err(err) => abort("add_key v2 failed: \{err.code()}")
  }

  // get_key(Some(v)) 取指定版本
  assert_eq(ring.get_key(Some(1)), Some(g2_test_key("0001")))
  assert_eq(ring.get_key(Some(2)), Some(g2_test_key("0002")))

  // versions() 排序
  assert_eq(ring.versions(), [1, 2])
}

///|
test "g2: rotate——新增版本设为当前，旧版本保留" {
  let ring = KeyRing::new()
  // 初始添加 v1
  match ring.add_key(1, g2_test_key("0001")) {
    Ok(_) => ()
    Err(err) => abort("add_key v1 failed: \{err.code()}")
  }
  // 轮换到 v2
  let v2 = match ring.rotate(g2_test_key("0002")) {
    Ok(v) => v
    Err(err) => abort("rotate failed: \{err.code()}")
  }
  assert_eq(v2, 2)
  assert_eq(ring.current_version(), 2)

  // 当前版本取 v2
  assert_eq(ring.get_key(None), Some(g2_test_key("0002")))
  // 旧版本 v1 仍保留（解密历史密文）
  assert_eq(ring.get_key(Some(1)), Some(g2_test_key("0001")))

  // 再轮换到 v3
  let v3 = match ring.rotate(g2_test_key("0003")) {
    Ok(v) => v
    Err(err) => abort("rotate v3 failed: \{err.code()}")
  }
  assert_eq(v3, 3)
  assert_eq(ring.current_version(), 3)
  assert_eq(ring.get_key(None), Some(g2_test_key("0003")))
  // v1、v2 都保留
  assert_eq(ring.versions(), [1, 2, 3])
}

///|
test "g2: 非法 key_hex 被拒" {
  let ring = KeyRing::new()
  // 太短
  match ring.add_key(1, "abc") {
    Ok(_) => abort("short key accepted")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
  // 非法字符
  match
    ring.add_key(
      1, "ZZ112233445566778899aabbccddeeff00112233445566778899aabbccddeeff",
    ) {
    Ok(_) => abort("bad hex accepted")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
  // rotate 非法 key
  match ring.rotate("too short") {
    Ok(_) => abort("rotate bad key accepted")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
}

///|
test "g2: 版本冲突被拒 + 版本号校验" {
  let ring = KeyRing::new()
  match ring.add_key(1, g2_test_key("0001")) {
    Ok(_) => ()
    Err(err) => abort("add_key v1 failed: \{err.code()}")
  }
  // 重复版本
  match ring.add_key(1, g2_test_key("0001")) {
    Ok(_) => abort("duplicate version accepted")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
  // 版本号 < 1
  match ring.add_key(0, g2_test_key("0000")) {
    Ok(_) => abort("version 0 accepted")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
}

///|
test "g2: get_key 未知版本返回 None" {
  let ring = KeyRing::new()
  match ring.add_key(1, g2_test_key("0001")) {
    Ok(_) => ()
    Err(err) => abort("add_key v1 failed: \{err.code()}")
  }
  // 未知版本
  assert_eq(ring.get_key(Some(99)), None)
  // 空 ring 取当前
  let empty = KeyRing::new()
  assert_eq(empty.get_key(None), None)
}
