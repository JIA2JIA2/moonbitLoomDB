// ──────────────────────────────────────────────────────────────
// 存储加密原语测试：RFC 8439 / RFC 4231 / RFC 7914 标准向量 +
// roundtrip / 篡改 / 错 key / AAD / 边界。向量值经 Python hashlib
// 与 cryptography 独立交叉验证，不来自记忆。
// ──────────────────────────────────────────────────────────────

///|
/// 断言 Result 为 E_CRYPTO_FAILED（LoomError 未派生 Eq，用 code() 比较）
fn expect_crypto_failed(
  result : Result[String, LoomError],
  context : String,
) -> Unit {
  match result {
    Err(CryptoFailed) => ()
    Err(_) =>
      abort(
        "expected E_CRYPTO_FAILED but got other LoomError (" + context + ")",
      )
    Ok(value) =>
      abort("expected E_CRYPTO_FAILED but got: " + value + " (" + context + ")")
  }
}

///|
test "chacha20_block matches RFC 8439 §2.3.2" {
  let key = Array::makei(32, fn(i : Int32) { as_uint(i) })
  let nonce = hex_decode("000000090000004a00000000").unwrap()
  let keystream = chacha20_block(key, 1U, nonce)
  assert_eq(
    hex_encode(keystream),
    "10f1e7e4d13b5915500fdd1fa32071c4c7d1f4c733c068030422aa9ac3d46c4ed2826446079faa0914c2d705d98b02a2b5129cd1de164eb9cbd083e8a2503c4e",
  )
}

///|
test "chacha20_xor matches RFC 8439 §2.4.2" {
  let key = Array::makei(32, fn(i : Int32) { as_uint(i) })
  let nonce = hex_decode("000000000000004a00000000").unwrap()
  let plaintext = utf8_encode(
    "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
  )
  let ciphertext = chacha20_xor(key, nonce, 1U, plaintext)
  assert_eq(
    hex_encode(ciphertext),
    "6e2e359a2568f98041ba0728dd0d6981e97e7aec1d4360c20a27afccfd9fae0bf91b65c5524733ab8f593dabcd62b3571639d624e65152ab8f530c359f0861d807ca0dbf500d6a6156a38e088a22b65e52bc514d16ccf806818ce91ab77937365af90bbf74a35be6b40b8eedf2785e42874d",
  )
  // 反向还原
  assert_eq(
    utf8_decode(chacha20_xor(key, nonce, 1U, ciphertext)).unwrap(),
    "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
  )
}

///|
test "poly1305_tag matches RFC 8439 §2.5.2" {
  let key = hex_decode(
    "85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b",
  ).unwrap()
  let tag = poly1305_tag(key, utf8_encode("Cryptographic Forum Research Group"))
  assert_eq(hex_encode(tag), "a8061dc1305136c6c22b8baf0c0127a9")
}

///|
test "aead matches RFC 8439 §2.8.2" {
  let key = hex_decode(
    "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f",
  ).unwrap()
  let nonce = hex_decode("070000004041424344454647").unwrap()
  let aad = hex_decode("50515253c0c1c2c3c4c5c6c7").unwrap()
  let plaintext = utf8_encode(
    "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
  )
  let encrypted = aead_encrypt(key, nonce, aad, plaintext)
  assert_eq(
    hex_encode(encrypted),
    "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b61161ae10b594f09e26a7e902ecbd0600691",
  )
  // 解密还原
  assert_eq(
    utf8_decode(aead_decrypt(key, nonce, aad, encrypted).unwrap()).unwrap(),
    "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.",
  )
}

///|
test "aead empty plaintext roundtrip" {
  let key = hex_decode(
    "808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f",
  ).unwrap()
  let nonce = hex_decode("070000004042434445464747").unwrap()
  let encrypted = aead_encrypt(key, nonce, [], [])
  assert_eq(encrypted.length(), 16) // 仅 tag
  assert_eq(
    utf8_decode(aead_decrypt(key, nonce, [], encrypted).unwrap()).unwrap(),
    "",
  )
}

///|
test "hmac_sha256 matches RFC 4231 case 1/2" {
  // Case 1: key = 0x0b × 20, data = "Hi There"
  let key1 = Array::make(20, 0x0bU)
  assert_eq(
    hex_encode(hmac_sha256(key1, utf8_encode("Hi There"))),
    "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7",
  )
  // Case 2: key = "Jefe", data = "what do ya want for nothing?"
  assert_eq(
    hex_encode(
      hmac_sha256(
        utf8_encode("Jefe"),
        utf8_encode("what do ya want for nothing?"),
      ),
    ),
    "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843",
  )
}

///|
test "hmac_sha256 key longer than block size (RFC 4231 case 6)" {
  let key = Array::make(131, 0xaaU)
  assert_eq(
    hex_encode(
      hmac_sha256(
        key,
        utf8_encode("Test Using Larger Than Block-Size Key - Hash Key First"),
      ),
    ),
    "60e431591ee0b67f0d8a26aacbf5b77f8e0bc6213728c5140546040f0ee37f54",
  )
}

///|
test "pbkdf2_hmac_sha256 matches RFC 7914 §11 vectors" {
  let password = utf8_encode("password")
  let salt = utf8_encode("salt")
  assert_eq(
    hex_encode(pbkdf2_hmac_sha256(password, salt, 1, 64)),
    "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b4dbf3a2f3dad3377264bb7b8e8330d4efc7451418617dabef683735361cdc18c",
  )
  assert_eq(
    hex_encode(pbkdf2_hmac_sha256(password, salt, 2, 64)),
    "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43830651afcb5c862f0b249bd031f7a67520d136470f5ec271ece91c07773253d9",
  )
  assert_eq(
    hex_encode(pbkdf2_hmac_sha256(password, salt, 4096, 64)),
    "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134af7ad98c1b458ce3fd74ca35beba3cda7b8d1038d6a87071b918f837405f3fe77",
  )
}

///|
test "hex/base64 encode-decode roundtrip" {
  let bytes = Array::makei(256, fn(i : Int32) { as_uint(i) })
  assert_eq(hex_decode(hex_encode(bytes)).unwrap(), bytes)
  assert_eq(base64_decode(base64_encode(bytes)).unwrap(), bytes)
  // 中文与 emoji 的 UTF-8 字节
  let text = "记忆盒 Memory 🧠"
  assert_eq(
    base64_decode(base64_encode(utf8_encode(text))).unwrap(),
    utf8_encode(text),
  )
  assert_eq(
    hex_decode(hex_encode(utf8_encode(text))).unwrap(),
    utf8_encode(text),
  )
  // 非法输入
  assert_eq(hex_decode("0z"), None)
  assert_eq(hex_decode("abc"), None)
  assert_eq(base64_decode("a@bc"), None)
}

///|
test "utf8_decode rejects invalid sequences" {
  // 越界字节
  assert_eq(utf8_decode([0xFFU]), None)
  // 截断的多字节序列
  assert_eq(utf8_decode([0xE4U, 0xB8U]), None)
  // 非法续字节
  assert_eq(utf8_decode([0xC0U, 0x28U]), None)
  // surrogate 编码（UTF-8 编码 surrogate 是非法的）
  assert_eq(utf8_decode([0xEDU, 0xA0U, 0x80U]), None)
}

///|
test "derive_key_hex is deterministic and salt-dependent" {
  let x = derive_key_hex(
    "correct horse", "00112233445566778899aabbccddeeff", 1000,
  )
  let y = derive_key_hex(
    "correct horse", "00112233445566778899aabbccddeeff", 1000,
  )
  match (x, y) {
    (Ok(value_x), Ok(value_y)) => assert_eq(value_x, value_y)
    _ => abort("expected both Ok")
  }
  let a = derive_key_hex(
    "correct horse", "00112233445566778899aabbccddeeff", 1000,
  ).unwrap()
  let b = derive_key_hex(
    "correct horse", "ffeeddccbbaa99887766554433221100", 1000,
  ).unwrap()
  let c = derive_key_hex(
    "wrong horse", "00112233445566778899aabbccddeeff", 1000,
  ).unwrap()
  assert_eq(a.length(), 64) // 32 字节
  assert_not_eq(a, b)
  assert_not_eq(a, c)
  expect_crypto_failed(derive_key_hex("x", "nothex", 1000), "nothex")
  expect_crypto_failed(derive_key_hex("x", "0011", 0), "zero-iterations")
  // G3：低于 min_kdf_iterations(1000) 拒绝
  expect_crypto_failed(derive_key_hex("x", "0011", 999), "below-min-iterations")
}

///|
test "container text roundtrip with multi-line unicode plaintext" {
  let key = derive_key_hex(
    "passphrase", "00112233445566778899aabbccddeeff", 1000,
  ).unwrap()
  let nonce = "0123456789abcdef01234567"
  let aad = "issue-42:snapshot"
  let plaintext = "LOOMDB1\ntask|issue-42\nfact|svc|status|ok\n中文值 🧠\n"
  let encrypted = encrypt_container_text(key, nonce, aad, plaintext, 7, 2).unwrap()
  assert_eq(encrypted.split("\n").count(), 2)
  // P0-c：容器头 JSON 明文携带 clock（SDK 断电一致性 O(头) 检测用）
  // P2：补 count（P1 计数锚，SDK 行数对照检测快照落后）
  let header_line = encrypted.split("\n").next().unwrap().to_owned()
  assert_eq(header_line.contains("\"clock\":7"), true)
  assert_eq(header_line.contains("\"count\":2"), true)
  assert_eq(header_line.contains(ENC_CONTAINER_MAGIC), true)
  // clock 字段为纯元数据：不影响解密（decrypt 只取第二行 body）
  assert_eq(decrypt_container_text(key, aad, encrypted).unwrap(), plaintext)
  assert_eq(decrypt_container_text(key, aad, encrypted).unwrap(), plaintext)
  // AAD 不匹配 → 拒绝
  expect_crypto_failed(
    decrypt_container_text(key, "issue-42:events", encrypted),
    "wrong-aad",
  )
  // 错 key → 拒绝
  let wrong = derive_key_hex("other", "00112233445566778899aabbccddeeff", 1000).unwrap()
  expect_crypto_failed(
    decrypt_container_text(wrong, aad, encrypted),
    "wrong-key",
  )
  // 篡改密文 1 字节 → tag 校验失败
  let lines : Array[StringView] = Array::from_iter(encrypted.split("\n"))
  let body = lines[1].to_owned()
  let body_tampered = body[0:8].to_owned() + "9" + body[9:].to_owned()
  let tampered = lines[0].to_owned() + "\n" + body_tampered
  expect_crypto_failed(
    decrypt_container_text(key, aad, tampered),
    "tampered-body",
  )
  // 非 LOOMBOX-ENC1 输入 → 拒绝
  expect_crypto_failed(
    decrypt_container_text(key, aad, "plain text"),
    "no-magic",
  )
  expect_crypto_failed(
    decrypt_container_text(key, aad, "LOOMBOX-ENC1 {}"),
    "bad-header",
  )
}

///|
test "event line roundtrip and failure paths" {
  let key = derive_key_hex(
    "passphrase", "00112233445566778899aabbccddeeff", 1000,
  ).unwrap()
  let nonce = "fedcba9876543210fedcba99"
  let aad = "issue-42:events"
  let line = encrypt_event_line(
    key, nonce, aad, "{\"event\":1,\"中文\":\"值\"}",
  ).unwrap()
  assert_eq(line.split(":").count(), 3)
  assert_eq(
    decrypt_event_line(key, aad, line).unwrap(),
    "{\"event\":1,\"中文\":\"值\"}",
  )
  // AAD 不匹配 / 错 key / 非法格式
  expect_crypto_failed(
    decrypt_event_line(key, "other:events", line),
    "wrong-aad",
  )
  let wrong = derive_key_hex("other", "00112233445566778899aabbccddeeff", 1000).unwrap()
  expect_crypto_failed(decrypt_event_line(wrong, aad, line), "wrong-key")
  expect_crypto_failed(
    decrypt_event_line(key, aad, "PLAIN {\"event\":1}"),
    "plain-line",
  )
  expect_crypto_failed(
    decrypt_event_line(key, aad, "ENC1:nonhex:YWJj"),
    "bad-nonce",
  )
  expect_crypto_failed(
    decrypt_event_line(key, aad, "ENC1:0123456789abcdef012345:!!!"),
    "bad-body",
  )
}

///|
test "wrong nonce length rejected" {
  let key = derive_key_hex(
    "passphrase", "00112233445566778899aabbccddeeff", 1000,
  ).unwrap()
  expect_crypto_failed(
    encrypt_event_line(key, "0123456789abcdef0123", "aad", "data"),
    "short-nonce",
  )
  expect_crypto_failed(
    encrypt_container_text(
      key, "0123456789abcdef0123456701", "aad", "data", 0, -1,
    ),
    "long-nonce",
  )
}

///|
test "aead rejects tampered ciphertext byte (authenticity)" {
  let key = Array::makei(32, fn(i : Int32) { as_uint(i + 0x80) })
  let nonce = hex_decode("070000004041424344454647").unwrap()
  let plaintext = utf8_encode("attack at dawn")
  let encrypted = aead_encrypt(key, nonce, [], plaintext)
  for i in 0..<encrypted.length() {
    let tampered = encrypted.copy()
    tampered[i] = tampered[i] ^ 1U
    assert_eq(aead_decrypt(key, nonce, [], tampered), None)
  }
}

///|
test "same key different nonce produces different ciphertext" {
  let key = Array::makei(32, fn(i : Int32) { as_uint(i + 0x80) })
  let n1 = hex_decode("070000004041424344454647").unwrap()
  let n2 = hex_decode("070000004041424344454648").unwrap()
  let plaintext = utf8_encode("attack at dawn")
  assert_not_eq(
    hex_encode(aead_encrypt(key, n1, [], plaintext)),
    hex_encode(aead_encrypt(key, n2, [], plaintext)),
  )
}
