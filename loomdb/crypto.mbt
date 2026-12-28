// ──────────────────────────────────────────────────────────────
// 存储加密原语（encryptBox 基础设施）
//
// 一条纯 MoonBit 实现，覆盖 Native / Wasm / JS / 浏览器四平台：
//   - AEAD：ChaCha20-Poly1305（RFC 8439），无查表实现，无时序侧信道
//   - KDF：PBKDF2-HMAC-SHA256（复用 codec 的 sha256_bytes）
//   - 密文格式：容器（整块文件：box.snapshot / checkpoint）与
//     行（events.jsonl 每行独立 nonce）
//
// key / nonce 不在本层生成：由 SDK 宿主（os.urandom / crypto.randomBytes）
// 生成后以 hex 传入，core 保持零随机源依赖、全确定性可测。
// 测试向量：RFC 8439 §2.3.2/§2.4.2/§2.5.2/§2.8.2、RFC 4231、RFC 7914 §11，
// 并与 Python cryptography 交叉验证（见 crypto_test.mbt）。
// ──────────────────────────────────────────────────────────────

///|
/// 行格式前缀（events.jsonl 密文行：`ENC1:<nonce_hex>:<base64(ct+tag)>`）
const ENC1_LINE_PREFIX : String = "ENC1:"

///|
/// 行首段（split(":") 后的首段，不含冒号）
const ENC1_LINE_TAG : String = "ENC1"

///|
/// 容器格式 magic（box.snapshot / checkpoint 整块加密首行前缀）
const ENC_CONTAINER_MAGIC : String = "LOOMBOX-ENC1"

///|
const ENC_ALGO : String = "chacha20-poly1305"

///|
/// AEAD 密文长度下限：Poly1305 tag（16 字节）
const AEAD_TAG_LENGTH : Int32 = 16

///|
/// nonce 长度：12 字节（24 hex 字符）
const NONCE_LENGTH : Int32 = 12

///|
/// key 长度：32 字节（64 hex 字符）
const KEY_LENGTH : Int32 = 32

// ──────────────────────────────────────────────────────────────
// 编码辅助
// ──────────────────────────────────────────────────────────────

///|
/// 字节序列 → 小写 hex
pub fn hex_encode(bytes : Array[UInt32]) -> String {
  let table = Array::from_iter("0123456789abcdef".iter())
  let sb = StringBuilder()
  for byte in bytes {
    let b = byte & 0xFFU
    sb.write_char(table[((b >> 4) & 15U).reinterpret_as_int()])
    sb.write_char(table[(b & 15U).reinterpret_as_int()])
  }
  sb.to_string()
}

///|
fn hex_nibble(ch : Char) -> Int32? {
  let code = ch.to_int()
  if code >= 48 && code <= 57 {
    Some(code - 48)
  } else if code >= 97 && code <= 102 {
    Some(code - 87)
  } else if code >= 65 && code <= 70 {
    Some(code - 55)
  } else {
    None
  }
}

///|
/// hex → 字节序列；含非 hex 字符或奇数长度时返回 None
pub fn hex_decode(text : String) -> Array[UInt32]? {
  let chars = Array::from_iter(text.iter())
  let n = chars.length()
  if n % 2 != 0 {
    return None
  }
  let out : Array[UInt32] = []
  for i in 0..<(n / 2) {
    let hi = match hex_nibble(chars[i * 2]) {
      Some(value) => value
      None => return None
    }
    let lo = match hex_nibble(chars[i * 2 + 1]) {
      Some(value) => value
      None => return None
    }
    out.push(as_uint(hi * 16 + lo))
  }
  Some(out)
}

///|
const BASE64_TABLE : String = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

///|
/// 标准 base64（含 '=' padding）
pub fn base64_encode(bytes : Array[UInt32]) -> String {
  let table = Array::from_iter(BASE64_TABLE.iter())
  let sb = StringBuilder()
  let n = bytes.length()
  let mut i = 0
  while i + 3 <= n {
    let v = (bytes[i] << 16) | (bytes[i + 1] << 8) | bytes[i + 2]
    sb.write_char(table[((v >> 18) & 63U).reinterpret_as_int()])
    sb.write_char(table[((v >> 12) & 63U).reinterpret_as_int()])
    sb.write_char(table[((v >> 6) & 63U).reinterpret_as_int()])
    sb.write_char(table[(v & 63U).reinterpret_as_int()])
    i = i + 3
  }
  let remaining = n - i
  if remaining == 1 {
    let v = bytes[i] << 16
    sb.write_char(table[((v >> 18) & 63U).reinterpret_as_int()])
    sb.write_char(table[((v >> 12) & 63U).reinterpret_as_int()])
    sb.write_char('=')
    sb.write_char('=')
  } else if remaining == 2 {
    let v = (bytes[i] << 16) | (bytes[i + 1] << 8)
    sb.write_char(table[((v >> 18) & 63U).reinterpret_as_int()])
    sb.write_char(table[((v >> 12) & 63U).reinterpret_as_int()])
    sb.write_char(table[((v >> 6) & 63U).reinterpret_as_int()])
    sb.write_char('=')
  }
  sb.to_string()
}

///|
/// 标准 base64 解码；非法字符/非法长度时返回 None（容忍缺失 '=' padding）
pub fn base64_decode(text : String) -> Array[UInt32]? {
  let lookup : Array[Int32] = Array::make(128, -1)
  let table = Array::from_iter(BASE64_TABLE.iter())
  for i in 0..<64 {
    lookup[table[i].to_int()] = i
  }
  let chars : Array[Char] = []
  for ch in text.iter() {
    let code = ch.to_int()
    if code == 61 {
      continue // '=' padding
    }
    if code < 0 || code >= 128 {
      return None
    }
    if lookup[code] < 0 {
      return None
    }
    chars.push(ch)
  }
  if chars.length() % 4 == 1 {
    return None
  }
  let out : Array[UInt32] = []
  let n = chars.length()
  let mut i = 0
  // 标准 base64 位拼装：6-bit × 4 → 8-bit × 3（尾部按剩余字符数截断）
  while i < n {
    let n0 = lookup[chars[i].to_int()]
    if i + 1 < n {
      let n1 = lookup[chars[i + 1].to_int()]
      out.push(as_uint((n0 << 2) | (n1 >> 4)))
      if i + 2 < n {
        let n2 = lookup[chars[i + 2].to_int()]
        out.push(as_uint(((n1 & 0xF) << 4) | (n2 >> 2)))
        if i + 3 < n {
          let n3 = lookup[chars[i + 3].to_int()]
          out.push(as_uint(((n2 & 0x3) << 6) | n3))
        }
      }
    }
    i = i + 4
  }
  Some(out)
}

///|
/// UTF-8 字节序列 → String；非法序列返回 None。
/// 4 字节序列与 codec 的 utf8_encode 输出对齐（包含 astral 平面）。
pub fn utf8_decode(bytes : Array[UInt32]) -> String? {
  let sb = StringBuilder()
  let n = bytes.length()
  let mut i = 0
  while i < n {
    let b0 = bytes[i]
    let mut cp : UInt32 = 0U
    let mut size = 0
    if b0 < 0x80U {
      cp = b0 & 0x7FU
      size = 1
    } else if b0 >= 0xC0U && b0 < 0xE0U {
      cp = (b0 & 0x1FU) << 6
      size = 2
    } else if b0 >= 0xE0U && b0 < 0xF0U {
      cp = (b0 & 0x0FU) << 12
      size = 3
    } else if b0 >= 0xF0U && b0 < 0xF8U {
      cp = (b0 & 0x07U) << 18
      size = 4
    } else {
      return None
    }
    if i + size > n {
      return None
    }
    for j in 1..<size {
      let b = bytes[i + j]
      if (b & 0xC0U) != 0x80U {
        return None
      }
      cp = cp | ((b & 0x3FU) << ((size - 1 - j) * 6))
    }
    // Unicode 标量合法性：排除 surrogate 与越界
    let code = cp.reinterpret_as_int()
    if code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF) {
      return None
    }
    sb.write_char(code.unsafe_to_char())
    i = i + size
  }
  Some(sb.to_string())
}

// ──────────────────────────────────────────────────────────────
// HMAC-SHA256 / PBKDF2
// ──────────────────────────────────────────────────────────────

///|
/// HMAC-SHA256（RFC 2104）。key 会被复制，调用方数组不被修改。
pub fn hmac_sha256(
  key : Array[UInt32],
  message : Array[UInt32],
) -> Array[UInt32] {
  let block_size = 64
  let k : Array[UInt32] = key.copy()
  if k.length() > block_size {
    let compressed = sha256_bytes(k)
    k.clear()
    for b in compressed {
      k.push(b)
    }
  }
  let inner : Array[UInt32] = []
  let outer : Array[UInt32] = []
  for i in 0..<block_size {
    let b = if i < k.length() { k[i] } else { 0U }
    inner.push(b ^ 0x36U)
    outer.push(b ^ 0x5cU)
  }
  for b in message {
    inner.push(b)
  }
  let inner_hash = sha256_bytes(inner)
  for b in inner_hash {
    outer.push(b)
  }
  sha256_bytes(outer)
}

///|
/// PBKDF2-HMAC-SHA256（RFC 8018）。iterations 必须 >= 1。
pub fn pbkdf2_hmac_sha256(
  password : Array[UInt32],
  salt : Array[UInt32],
  iterations : Int32,
  dk_len : Int32,
) -> Array[UInt32] {
  let out : Array[UInt32] = []
  let block_count = (dk_len + 31) / 32
  for block_index in 1..<=block_count {
    let msg = salt.copy()
    let index = as_uint(block_index)
    msg.push((index >> 24) & 0xFFU)
    msg.push((index >> 16) & 0xFFU)
    msg.push((index >> 8) & 0xFFU)
    msg.push(index & 0xFFU)
    let mut u = hmac_sha256(password, msg)
    let t : Array[UInt32] = u.copy()
    for _ in 1..<iterations {
      u = hmac_sha256(password, u)
      for i in 0..<32 {
        t[i] = t[i] ^ u[i]
      }
    }
    for i in 0..<32 {
      if out.length() < dk_len {
        out.push(t[i])
      }
    }
  }
  out
}

// ──────────────────────────────────────────────────────────────
// ChaCha20-Poly1305（RFC 8439）
// ──────────────────────────────────────────────────────────────

///|
/// 小端 4 字节 → 32 位字
fn le_word(bytes : Array[UInt32], offset : Int32) -> UInt32 {
  bytes[offset] |
  (bytes[offset + 1] << 8) |
  (bytes[offset + 2] << 16) |
  (bytes[offset + 3] << 24)
}

///|
/// 32 位字 → 小端 4 字节，追加到 out
fn push_le_word(out : Array[UInt32], word : UInt32) -> Unit {
  out.push(word & 0xFFU)
  out.push((word >> 8) & 0xFFU)
  out.push((word >> 16) & 0xFFU)
  out.push((word >> 24) & 0xFFU)
}

///|
fn push_le64(out : Array[UInt32], value : Int32) -> Unit {
  let v = as_uint(value)
  push_le_word(out, v)
  out.push(0U)
  out.push(0U)
  out.push(0U)
  out.push(0U)
}

///|
/// ChaCha20 quarter round（RFC 8439 §2.3）。
/// RFC 里的 <<<（rotl）用 codec 的 rotate_right（rotr）表达：
/// rotl(v, n) = rotr(v, 32 - n)。
fn chacha20_quarter_round(
  state : Array[UInt32],
  a : Int32,
  b : Int32,
  c : Int32,
  d : Int32,
) -> Unit {
  state[a] = state[a] + state[b]
  state[d] = rotate_right(state[d] ^ state[a], 16)
  state[c] = state[c] + state[d]
  state[b] = rotate_right(state[b] ^ state[c], 20)
  state[a] = state[a] + state[b]
  state[d] = rotate_right(state[d] ^ state[a], 24)
  state[c] = state[c] + state[d]
  state[b] = rotate_right(state[b] ^ state[c], 25)
}

///|
/// ChaCha20 block function：key 32 字节 + counter + nonce 12 字节 → 64 字节 keystream
pub fn chacha20_block(
  key : Array[UInt32],
  counter : UInt32,
  nonce : Array[UInt32],
) -> Array[UInt32] {
  let state : Array[UInt32] = [
    0x61707865U,
    0x3320646eU,
    0x79622d32U,
    0x6b206574U,
    le_word(key, 0),
    le_word(key, 4),
    le_word(key, 8),
    le_word(key, 12),
    le_word(key, 16),
    le_word(key, 20),
    le_word(key, 24),
    le_word(key, 28),
    counter,
    le_word(nonce, 0),
    le_word(nonce, 4),
    le_word(nonce, 8),
  ]
  let working = state.copy()
  for _ in 0..<10 {
    // 列轮
    chacha20_quarter_round(working, 0, 4, 8, 12)
    chacha20_quarter_round(working, 1, 5, 9, 13)
    chacha20_quarter_round(working, 2, 6, 10, 14)
    chacha20_quarter_round(working, 3, 7, 11, 15)
    // 对角轮
    chacha20_quarter_round(working, 0, 5, 10, 15)
    chacha20_quarter_round(working, 1, 6, 11, 12)
    chacha20_quarter_round(working, 2, 7, 8, 13)
    chacha20_quarter_round(working, 3, 4, 9, 14)
  }
  let out : Array[UInt32] = []
  for index in 0..<16 {
    push_le_word(out, working[index] + state[index])
  }
  out
}

///|
/// ChaCha20 流式 XOR：从 initial_counter 起按 64 字节块生成 keystream。
/// 返回新数组，不改 data。
fn chacha20_xor(
  key : Array[UInt32],
  nonce : Array[UInt32],
  initial_counter : UInt32,
  data : Array[UInt32],
) -> Array[UInt32] {
  let out = data.copy()
  let mut counter = initial_counter
  let mut offset = 0
  while offset < out.length() {
    let keystream = chacha20_block(key, counter, nonce)
    let limit = if offset + 64 < out.length() {
      offset + 64
    } else {
      out.length()
    }
    for index in offset..<limit {
      out[index] = out[index] ^ keystream[index - offset]
    }
    offset = offset + 64
    counter = counter + 1U
  }
  out
}

///|
/// Poly1305 MAC（RFC 8439 §2.5）。poly1305-donna 32-bit 风格的 26-bit limb
/// 实现，乘法经 UInt64（每块乘积和 < 2^56，无溢出）。
pub fn poly1305_tag(
  key : Array[UInt32],
  message : Array[UInt32],
) -> Array[UInt32] {
  let t0 = le_word(key, 0).to_uint64()
  let t1 = le_word(key, 4).to_uint64()
  let t2 = le_word(key, 8).to_uint64()
  let t3 = le_word(key, 12).to_uint64()
  // clamp 后的 r（26-bit limbs）
  let r0 = t0 & 0x3ffffffUL
  let r1 = ((t0 >> 26) | (t1 << 6)) & 0x3ffff03UL
  let r2 = ((t1 >> 20) | (t2 << 12)) & 0x3ffc0ffUL
  let r3 = ((t2 >> 14) | (t3 << 18)) & 0x3f03fffUL
  let r4 = (t3 >> 8) & 0x00fffffUL
  let s1 = r1 * 5UL
  let s2 = r2 * 5UL
  let s3 = r3 * 5UL
  let s4 = r4 * 5UL
  let mut h0 : UInt64 = 0UL
  let mut h1 : UInt64 = 0UL
  let mut h2 : UInt64 = 0UL
  let mut h3 : UInt64 = 0UL
  let mut h4 : UInt64 = 0UL
  let n = message.length()
  let mut offset = 0
  while offset < n {
    let remaining = n - offset
    let size = if remaining >= 16 { 16 } else { remaining }
    // 读 16 字节块（不足补零，紧跟 0x01 —— RFC §2.5 的块后缀 1）
    let b : Array[UInt64] = Array::make(16, 0UL)
    for i in 0..<size {
      b[i] = message[offset + i].to_uint64()
    }
    if size < 16 {
      b[size] = 1UL
    }
    let w0 = b[0] | (b[1] << 8) | (b[2] << 16) | (b[3] << 24)
    let w1 = b[4] | (b[5] << 8) | (b[6] << 16) | (b[7] << 24)
    let w2 = b[8] | (b[9] << 8) | (b[10] << 16) | (b[11] << 24)
    let w3 = b[12] | (b[13] << 8) | (b[14] << 16) | (b[15] << 24)
    h0 += w0 & 0x3ffffffUL
    h1 += ((w0 >> 26) | (w1 << 6)) & 0x3ffffffUL
    h2 += ((w1 >> 20) | (w2 << 12)) & 0x3ffffffUL
    h3 += ((w2 >> 14) | (w3 << 18)) & 0x3ffffffUL
    h4 += (w3 >> 8) | (if size == 16 { 0x1000000UL } else { 0UL })
    // h = (h + block) * r mod p（26-bit limb 卷积）
    let d0 = h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
    let mut d1 = h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
    let mut d2 = h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
    let mut d3 = h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
    let mut d4 = h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0
    let mut c = d0 >> 26
    h0 = d0 & 0x3ffffffUL
    d1 += c
    c = d1 >> 26
    h1 = d1 & 0x3ffffffUL
    d2 += c
    c = d2 >> 26
    h2 = d2 & 0x3ffffffUL
    d3 += c
    c = d3 >> 26
    h3 = d3 & 0x3ffffffUL
    d4 += c
    c = d4 >> 26
    h4 = d4 & 0x3ffffffUL
    h0 += c * 5UL
    c = h0 >> 26
    h0 = h0 & 0x3ffffffUL
    h1 += c
    offset = offset + 16
  }
  // 最终归约
  let mut c = h1 >> 26
  h1 = h1 & 0x3ffffffUL
  h2 += c
  c = h2 >> 26
  h2 = h2 & 0x3ffffffUL
  h3 += c
  c = h3 >> 26
  h3 = h3 & 0x3ffffffUL
  h4 += c
  c = h4 >> 26
  h4 = h4 & 0x3ffffffUL
  h0 += c * 5UL
  c = h0 >> 26
  h0 = h0 & 0x3ffffffUL
  h1 += c
  // h >= p 时减去 p（g = h - p；g4 无下溢说明 h >= p）
  let g0 = h0 + 5UL
  let mut gc = g0 >> 26
  let g0f = g0 & 0x3ffffffUL
  let g1 = h1 + gc
  gc = g1 >> 26
  let g1f = g1 & 0x3ffffffUL
  let g2 = h2 + gc
  gc = g2 >> 26
  let g2f = g2 & 0x3ffffffUL
  let g3 = h3 + gc
  gc = g3 >> 26
  let g3f = g3 & 0x3ffffffUL
  let g4 = h4 + gc - 0x4000000UL // UInt64 下溢回绕 → 巨大值
  let use_g = g4 < 0x4000000UL
  let f0 = if use_g { g0f } else { h0 }
  let f1 = if use_g { g1f } else { h1 }
  let f2 = if use_g { g2f } else { h2 }
  let f3 = if use_g { g3f } else { h3 }
  let f4 = if use_g { g4 } else { h4 }
  // h 拼回 32 位 words（低 32 位截断与 donna-32 的 UInt32 溢出语义一致）
  let t0w = as_uint((f0 | (f1 << 26)).to_int())
  let t1w = as_uint(((f1 >> 6) | (f2 << 20)).to_int())
  let t2w = as_uint(((f2 >> 12) | (f3 << 14)).to_int())
  let t3w = as_uint(((f3 >> 18) | (f4 << 8)).to_int())
  // 加 s（Poly1305 key 的后 16 字节，RFC 8439 §2.5）：tag = (h + s) mod 2^128
  let s0 = le_word(key, 16)
  let s1 = le_word(key, 20)
  let s2 = le_word(key, 24)
  let s3 = le_word(key, 28)
  let sum0 = t0w + s0
  let carry0 = if sum0 < t0w { 1U } else { 0U }
  let sum1 = t1w + s1 + carry0
  let carry1 = if sum1 < t1w { 1U } else { 0U }
  let sum2 = t2w + s2 + carry1
  let carry2 = if sum2 < t2w { 1U } else { 0U }
  let sum3 = t3w + s3 + carry2 // 最高位溢出自然丢弃（mod 2^128）
  let out : Array[UInt32] = []
  push_le_word(out, sum0)
  push_le_word(out, sum1)
  push_le_word(out, sum2)
  push_le_word(out, sum3)
  out
}

///|
/// MAC 数据的 16 字节对齐补零
fn pad_to_block(bytes : Array[UInt32]) -> Unit {
  let remainder = bytes.length() % 16
  if remainder != 0 {
    for _ in 0..<(16 - remainder) {
      bytes.push(0U)
    }
  }
}

///|
/// ChaCha20-Poly1305 加密（RFC 8439 §2.8）：返回 ciphertext || tag（新数组）
pub fn aead_encrypt(
  key : Array[UInt32],
  nonce : Array[UInt32],
  aad : Array[UInt32],
  plaintext : Array[UInt32],
) -> Array[UInt32] {
  let block0 = chacha20_block(key, 0U, nonce)
  let poly_key : Array[UInt32] = []
  for i in 0..<KEY_LENGTH {
    poly_key.push(block0[i])
  }
  let ciphertext = chacha20_xor(key, nonce, 1U, plaintext)
  let mac : Array[UInt32] = []
  for b in aad {
    mac.push(b)
  }
  pad_to_block(mac)
  for b in ciphertext {
    mac.push(b)
  }
  pad_to_block(mac)
  push_le64(mac, as_uint(aad.length()).reinterpret_as_int())
  push_le64(mac, as_uint(ciphertext.length()).reinterpret_as_int())
  let tag = poly1305_tag(poly_key, mac)
  let out = ciphertext
  for b in tag {
    out.push(b)
  }
  out
}

///|
/// ChaCha20-Poly1305 解密：tag 校验失败（错 key / 篡改 / AAD 不匹配）返回 None，
/// 成功返回明文（新数组）。tag 比较为恒时异或累积。
pub fn aead_decrypt(
  key : Array[UInt32],
  nonce : Array[UInt32],
  aad : Array[UInt32],
  data : Array[UInt32],
) -> Array[UInt32]? {
  if data.length() < AEAD_TAG_LENGTH {
    return None
  }
  let ct_len = data.length() - AEAD_TAG_LENGTH
  let ciphertext : Array[UInt32] = []
  for i in 0..<ct_len {
    ciphertext.push(data[i])
  }
  let tag : Array[UInt32] = []
  for i in 0..<AEAD_TAG_LENGTH {
    tag.push(data[ct_len + i])
  }
  let block0 = chacha20_block(key, 0U, nonce)
  let poly_key : Array[UInt32] = []
  for i in 0..<KEY_LENGTH {
    poly_key.push(block0[i])
  }
  let mac : Array[UInt32] = []
  for b in aad {
    mac.push(b)
  }
  pad_to_block(mac)
  for b in ciphertext {
    mac.push(b)
  }
  pad_to_block(mac)
  push_le64(mac, as_uint(aad.length()).reinterpret_as_int())
  push_le64(mac, as_uint(ct_len).reinterpret_as_int())
  let expected = poly1305_tag(poly_key, mac)
  let mut diff : UInt32 = 0U
  for i in 0..<AEAD_TAG_LENGTH {
    diff = diff ^ (tag[i] ^ expected[i])
  }
  if diff != 0U {
    return None
  }
  Some(chacha20_xor(key, nonce, 1U, ciphertext))
}

// ──────────────────────────────────────────────────────────────
// 高层 API：hex 字符串进出，供 bridge / SDK 使用
// ──────────────────────────────────────────────────────────────

///|
// ──────────────────────────────────────────────────────────────
// G3：KDF 成本可调
//
// PBKDF2-HMAC-SHA256 的 iterations 可由调用方配置（SDK 经 env var
// LOOMBOX_KDF_ITERATIONS 覆盖 box.json 记录值）。本层补参数校验：
//   - 推荐值 DEFAULT_KDF_ITERATIONS（与 SDK 一致）
//   - 过低（< MIN_KDF_ITERATIONS）拒绝——不安全
//   - 过高（> MAX_KDF_ITERATIONS）拒绝——防 DoS
// ──────────────────────────────────────────────────────────────

///|
/// G3：推荐 KDF 迭代数（与 Python SDK DEFAULT_KDF_ITERATIONS 一致）。
pub fn default_kdf_iterations() -> Int32 {
  100_000
}

///|
/// G3：最低安全迭代数（低于此视为不安全，拒绝派生）。
pub fn min_kdf_iterations() -> Int32 {
  1_000
}

///|
/// G3：最高迭代数上限（防恶意超大值 DoS）。
pub fn max_kdf_iterations() -> Int32 {
  10_000_000
}

// ──────────────────────────────────────────────────────────────
// G4：可选 KDF 评估接口
//
// 当前实现 PBKDF2-HMAC-SHA256 已满足安全需求。Argon2id（内存硬函数）
// 完整实现工作量大，此处先定义可插拔 KDF 方法枚举，为未来扩展预留
// 接口。当前仅支持 PBKDF2，Argon2id 占位（返回未实现错误）。
// ──────────────────────────────────────────────────────────────

///|
/// G4：KDF 方法枚举。
#derive(Debug, Eq)
pub enum KdfMethod {
  /// PBKDF2-HMAC-SHA256（当前实现）
  Pbkdf2Sha256
  /// Argon2id（占位，未实现）
  Argon2id
}

///|
/// G4：列出全部已声明的 KDF 方法（供宿主枚举与兼容检查）。
pub fn all_kdf_methods() -> Array[KdfMethod] {
  [Pbkdf2Sha256, Argon2id]
}

///|
/// G4：按方法选择 KDF 派生密钥。当前仅 Pbkdf2Sha256 可用，
/// Argon2id 返回 CryptoFailed（未实现）。
pub fn derive_key_with_method(
  passphrase : String,
  salt_hex : String,
  iterations : Int32,
  kdf_method : KdfMethod,
) -> Result[String, LoomError] {
  match kdf_method {
    Pbkdf2Sha256 => derive_key_hex(passphrase, salt_hex, iterations)
    Argon2id => Err(CryptoFailed) // 占位：未来实现 Argon2id
  }
}

///|
/// PBKDF2-HMAC-SHA256 派生 32 字节 key，返回 hex。salt 为 hex，
/// iterations 必须在 [min_kdf_iterations, max_kdf_iterations] 区间。
/// SDK 默认值与 salt/迭代记录在 box.json。
pub fn derive_key_hex(
  passphrase : String,
  salt_hex : String,
  iterations : Int32,
) -> Result[String, LoomError] {
  if iterations < min_kdf_iterations() {
    return Err(CryptoFailed)
  }
  if iterations > max_kdf_iterations() {
    return Err(CryptoFailed)
  }
  match hex_decode(salt_hex) {
    Some(salt) =>
      Ok(
        hex_encode(
          pbkdf2_hmac_sha256(
            utf8_encode(passphrase),
            salt,
            iterations,
            KEY_LENGTH,
          ),
        ),
      )
    None => Err(CryptoFailed)
  }
}

///|
fn parse_key_nonce(
  key_hex : String,
  nonce_hex : String,
) -> (Array[UInt32], Array[UInt32])? {
  let key = match hex_decode(key_hex) {
    Some(value) => value
    None => return None
  }
  let nonce = match hex_decode(nonce_hex) {
    Some(value) => value
    None => return None
  }
  if key.length() != KEY_LENGTH || nonce.length() != NONCE_LENGTH {
    return None
  }
  Some((key, nonce))
}

///|
/// 容器格式加密（整块文件）：`LOOMBOX-ENC1 {"algo":...,"nonce":...}` + base64。
/// AAD 由调用方提供（SDK 用 task 名 + 文件类型，防跨盒/跨文件密文移植）。
pub fn encrypt_container_text(
  key_hex : String,
  nonce_hex : String,
  aad : String,
  plaintext : String,
  clock : Int32,
  count : Int32,
) -> Result[String, LoomError] {
  match parse_key_nonce(key_hex, nonce_hex) {
    Some((key, nonce)) => {
      let encrypted = aead_encrypt(
        key,
        nonce,
        utf8_encode(aad),
        utf8_encode(plaintext),
      )
      let header = ENC_CONTAINER_MAGIC +
        " " +
        "{\"algo\":\"" +
        ENC_ALGO +
        "\",\"nonce\":\"" +
        nonce_hex +
        // P0-c：容器头 JSON 明文携带 clock，SDK 断电一致性检测可 O(头)
        // 读取，无需解密整个快照（密文 payload 不含 clock 字段）。
        // P2：补 count（P1 计数锚）——clock 数值无法区分「同 clock 并发」
        // 事件，SDK 用行数对照检测快照落后（count<0 = 未知，SDK 保守回退）。
        "\",\"clock\":" +
        clock.to_string() +
        ",\"count\":" +
        count.to_string() +
        "}"
      Ok(header + "\n" + base64_encode(encrypted))
    }
    None => Err(CryptoFailed)
  }
}

///|
/// 容器格式解密：解析 magic 头取 nonce → base64 → AEAD 校验。
pub fn decrypt_container_text(
  key_hex : String,
  aad : String,
  data : String,
) -> Result[String, LoomError] {
  let parts : Array[StringView] = Array::from_iter(data.split("\n"))
  if parts.length() < 2 {
    return Err(CryptoFailed)
  }
  let header = parts[0].to_owned()
  let magic_length = ENC_CONTAINER_MAGIC.length()
  if header.length() < magic_length + 2 {
    return Err(CryptoFailed)
  }
  if header[0:magic_length].to_owned() != ENC_CONTAINER_MAGIC {
    return Err(CryptoFailed)
  }
  let json_text = header[magic_length + 1:].to_owned()
  let parsed = @json.parse(json_text) catch { _ => return Err(CryptoFailed) }
  let nonce_hex = match parsed {
    Object(fields) =>
      match fields.get("nonce") {
        Some(String(value)) => value
        _ => return Err(CryptoFailed)
      }
    _ => return Err(CryptoFailed)
  }
  let body = parts[1].to_owned()
  match parse_key_nonce(key_hex, nonce_hex) {
    Some((key, nonce)) =>
      match base64_decode(body) {
        Some(encrypted) =>
          match aead_decrypt(key, nonce, utf8_encode(aad), encrypted) {
            Some(plain) =>
              match utf8_decode(plain) {
                Some(text) => Ok(text)
                None => Err(CryptoFailed)
              }
            None => Err(CryptoFailed)
          }
        None => Err(CryptoFailed)
      }
    None => Err(CryptoFailed)
  }
}

///|
/// 行格式加密（events.jsonl 密文行）：`ENC1:<nonce_hex>:<base64(ct+tag)>`。
/// 每行独立 nonce（SDK 侧 8 字节随机 seed + 4 字节行号组合生成）。
pub fn encrypt_event_line(
  key_hex : String,
  nonce_hex : String,
  aad : String,
  plaintext : String,
) -> Result[String, LoomError] {
  match parse_key_nonce(key_hex, nonce_hex) {
    Some((key, nonce)) => {
      let encrypted = aead_encrypt(
        key,
        nonce,
        utf8_encode(aad),
        utf8_encode(plaintext),
      )
      Ok(ENC1_LINE_PREFIX + nonce_hex + ":" + base64_encode(encrypted))
    }
    None => Err(CryptoFailed)
  }
}

///|
/// 行格式解密：严格 `ENC1:nonce:base64` 三段式。
pub fn decrypt_event_line(
  key_hex : String,
  aad : String,
  line : String,
) -> Result[String, LoomError] {
  let parts : Array[StringView] = Array::from_iter(line.split(":"))
  if parts.length() != 3 {
    return Err(CryptoFailed)
  }
  if parts[0].to_owned() != ENC1_LINE_TAG {
    return Err(CryptoFailed)
  }
  let nonce_hex = parts[1].to_owned()
  let body = parts[2].to_owned()
  match parse_key_nonce(key_hex, nonce_hex) {
    Some((key, nonce)) =>
      match base64_decode(body) {
        Some(encrypted) =>
          match aead_decrypt(key, nonce, utf8_encode(aad), encrypted) {
            Some(plain) =>
              match utf8_decode(plain) {
                Some(text) => Ok(text)
                None => Err(CryptoFailed)
              }
            None => Err(CryptoFailed)
          }
        None => Err(CryptoFailed)
      }
    None => Err(CryptoFailed)
  }
}

// ──────────────────────────────────────────────────────────────
// G2：密钥轮换与多密钥并存
//
// KeyRing 管理多版本密钥：当前版本用于新加密，旧版本保留用于解密
// 历史密文。密文头/行格式可携带 version 字段，SDK 据此从 KeyRing
// 取对应版本密钥解密。纯密钥管理，不改加密算法——stateHash 零影响。
// ──────────────────────────────────────────────────────────────

///|
/// G2：密钥环。版本号从 1 开始递增。
pub(all) struct KeyRing {
  // version → key_hex（64 字符 hex = 32 字节）
  mut keys : Map[Int32, String]
  // 当前版本（新加密用此版本密钥）
  mut current_version : Int32
}

///|
/// G2：创建空 KeyRing。
pub fn KeyRing::new() -> KeyRing {
  { keys: Map([]), current_version: 0, }
}

///|
/// G2：添加一个版本密钥。如果 current_version==0（空环），自动设为当前。
/// 返回 Err 如果 key_hex 格式非法（非 64 字符 hex）或版本已存在。
pub fn KeyRing::add_key(
  self : KeyRing,
  version : Int32,
  key_hex : String,
) -> Result[Unit, LoomError] {
  if version < 1 {
    return Err(CryptoFailed)
  }
  if !valid_key_hex(key_hex) {
    return Err(CryptoFailed)
  }
  if self.keys.contains(version) {
    return Err(CryptoFailed)
  }
  self.keys.set(version, key_hex)
  // 空环时首个密钥自动设为当前版本
  if self.current_version == 0 {
    self.current_version = version
  }
  Ok(())
}

///|
/// G2：轮换密钥——新增版本并设为当前。旧版本保留（解密历史密文）。
pub fn KeyRing::rotate(
  self : KeyRing,
  new_key_hex : String,
) -> Result[Int32, LoomError] {
  if !valid_key_hex(new_key_hex) {
    return Err(CryptoFailed)
  }
  let new_version = self.current_version + 1
  self.keys.set(new_version, new_key_hex)
  self.current_version = new_version
  Ok(new_version)
}

///|
/// G2：取指定版本密钥。None → 取当前版本。
pub fn KeyRing::get_key(self : KeyRing, version : Int32?) -> String? {
  match version {
    Some(v) => self.keys.get(v)
    None => self.keys.get(self.current_version)
  }
}

///|
/// G2：当前版本号。
pub fn KeyRing::current_version(self : KeyRing) -> Int32 {
  self.current_version
}

///|
/// G2：所有已存版本号（排序）。
pub fn KeyRing::versions(self : KeyRing) -> Array[Int32] {
  let vs : Array[Int32] = Array::from_iter(self.keys.keys())
  vs.sort_by(fn(a, b) { a.compare(b) })
  vs
}

///|
/// G2：校验 key_hex 格式（64 字符 hex）。
fn valid_key_hex(key_hex : String) -> Bool {
  if key_hex.length() != 64 {
    return false
  }
  for c in key_hex {
    let ascii = c.to_int()
    let is_digit = ascii >= 48 && ascii <= 57
    let is_lower = ascii >= 97 && ascii <= 102
    if !is_digit && !is_lower {
      return false
    }
  }
  true
}
