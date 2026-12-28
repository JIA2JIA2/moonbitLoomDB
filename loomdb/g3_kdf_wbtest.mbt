// ──────────────────────────────────────────────────────────────
// G3 KDF 成本可调锁死：
// ① 推荐值 = 100_000（与 SDK 一致）
// ② 最低值 = 1_000（低于此拒绝）
// ③ 最高值 = 10_000_000（高于此拒绝，防 DoS）
// ④ 边界值通过：min / max
// ⑤ 中间值派生成功
// ──────────────────────────────────────────────────────────────

///|
test "g3: 推荐值/最低值/最高值常量正确" {
  assert_eq(default_kdf_iterations(), 100_000)
  assert_eq(min_kdf_iterations(), 1_000)
  assert_eq(max_kdf_iterations(), 10_000_000)
}

///|
test "g3: 边界值通过——min / max" {
  // min 边界
  let min_key = derive_key_hex(
    "pass",
    "00112233445566778899aabbccddeeff",
    min_kdf_iterations(),
  )
  match min_key {
    Ok(value) => assert_eq(value.length(), 64)
    Err(err) => abort("min iterations rejected: \{err.code()}")
  }
  // max 边界
  let max_key = derive_key_hex(
    "pass",
    "00112233445566778899aabbccddeeff",
    max_kdf_iterations(),
  )
  match max_key {
    Ok(value) => assert_eq(value.length(), 64)
    Err(err) => abort("max iterations rejected: \{err.code()}")
  }
}

///|
test "g3: 低于 min 拒绝 / 高于 max 拒绝" {
  // 低于 min
  let below = derive_key_hex(
    "pass",
    "00112233445566778899aabbccddeeff",
    min_kdf_iterations() - 1,
  )
  assert_eq(below.unwrap_err().code(), "E_CRYPTO_FAILED")
  // 高于 max
  let above = derive_key_hex(
    "pass",
    "00112233445566778899aabbccddeeff",
    max_kdf_iterations() + 1,
  )
  assert_eq(above.unwrap_err().code(), "E_CRYPTO_FAILED")
  // 0 也拒绝
  let zero = derive_key_hex("pass", "00112233445566778899aabbccddeeff", 0)
  assert_eq(zero.unwrap_err().code(), "E_CRYPTO_FAILED")
}

///|
test "g3: 中间值派生成功（推荐值）" {
  let key = derive_key_hex(
    "passphrase",
    "00112233445566778899aabbccddeeff",
    default_kdf_iterations(),
  )
  match key {
    Ok(value) => assert_eq(value.length(), 64)
    Err(err) => abort("default iterations rejected: \{err.code()}")
  }
}
