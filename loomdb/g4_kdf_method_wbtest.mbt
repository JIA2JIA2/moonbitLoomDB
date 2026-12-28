// ──────────────────────────────────────────────────────────────
// G4 可选 KDF 评估接口锁死：
// ① Pbkdf2Sha256 方法派生成功（与 derive_key_hex 等价）
// ② Argon2id 占位返回 CryptoFailed
// ③ KdfMethod 枚举可比较（Eq）
// ──────────────────────────────────────────────────────────────

///|
test "g4: Pbkdf2Sha256 方法派生成功且与 derive_key_hex 等价" {
  let key1 = derive_key_with_method(
    "passphrase",
    "00112233445566778899aabbccddeeff",
    1000,
    Pbkdf2Sha256,
  )
  let key2 = derive_key_hex(
    "passphrase", "00112233445566778899aabbccddeeff", 1000,
  )
  match key1 {
    Ok(v1) =>
      match key2 {
        Ok(v2) => assert_eq(v1, v2)
        Err(err) => abort("derive_key_hex failed: \{err.code()}")
      }
    Err(err) => abort("Pbkdf2Sha256 failed: \{err.code()}")
  }
}

///|
test "g4: Argon2id 占位返回 CryptoFailed" {
  let result = derive_key_with_method(
    "passphrase",
    "00112233445566778899aabbccddeeff",
    1000,
    Argon2id,
  )
  match result {
    Ok(_) => abort("Argon2id should not be implemented yet")
    Err(err) => assert_eq(err.code(), "E_CRYPTO_FAILED")
  }
}

///|
test "g4: KdfMethod 枚举可比较" {
  assert_eq(Pbkdf2Sha256 == Pbkdf2Sha256, true)
  assert_eq(Pbkdf2Sha256 == Argon2id, false)
}
