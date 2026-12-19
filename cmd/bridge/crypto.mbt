// ──────────────────────────────────────────────────────────────
// 存储加密工具 op（encryptBox）：不触碰 box/BoxCache，纯函数转发到
// @loomdb 加密 API。key 由 SDK 侧经 derive_key 派生后传入，nonce 由
// SDK 宿主随机生成传入——bridge 不引入随机源，保持全平台确定性。
// ──────────────────────────────────────────────────────────────

///|
/// 行级加密：nonce = 8 字节宿主随机 seed || 4 字节行号（大端）。
/// 同一次调用内行号唯一保证不重用；跨调用靠宿主随机 seed（碰撞 2^-64）。
fn encrypt_lines(
  key : String,
  seed : String,
  aad : String,
  data : String,
) -> Result[String, @loomdb.LoomError] {
  let seed_bytes = match @loomdb.hex_decode(seed) {
    Some(value) => value
    None => return Err(@loomdb.CryptoFailed)
  }
  if seed_bytes.length() != 8 {
    return Err(@loomdb.CryptoFailed)
  }
  let lines : Array[StringView] = Array::from_iter(data.split("\n"))
  let out : Array[String] = []
  for index in 0..<lines.length() {
    let body = lines[index].to_owned()
    if body.is_empty() {
      continue
    }
    let nonce_hex = seed + hex_u32_be(index)
    match @loomdb.encrypt_event_line(key, nonce_hex, aad, body) {
      Ok(value) => out.push(value)
      Err(error) => return Err(error)
    }
  }
  Ok(out.join("\n"))
}

///|
/// 行级解密：每行密文自含 nonce（ENC1:<nonce_hex>:<base64>）。
fn decrypt_lines(
  key : String,
  aad : String,
  data : String,
) -> Result[String, @loomdb.LoomError] {
  let lines : Array[StringView] = Array::from_iter(data.split("\n"))
  let out : Array[String] = []
  let last = lines.length() - 1
  // D2 WAL 语义：加密流容忍**尾部截断**——撕裂密文行的 GCM 校验必败
  // （CryptoFailed），且截断只发生在追加写文件尾：最后一行解密失败且
  // 原始数据不以换行结尾 → 跳过尾部半行；中间行解密失败仍硬失败。
  let ends_with_newline = data.length() > 0 &&
    data.get(data.length() - 1) == Some(10)
  for index in 0..<lines.length() {
    let body = lines[index].to_owned()
    if body.is_empty() {
      continue
    }
    match @loomdb.decrypt_event_line(key, aad, body) {
      Ok(value) => out.push(value)
      Err(error) => {
        if index == last &&
          !ends_with_newline &&
          error.code() == "E_CRYPTO_FAILED" {
          break // 尾部半行（断电撕裂的密文）——跳过，保留完整前缀
        }
        return Err(error)
      }
    }
  }
  Ok(out.join("\n"))
}

///|
/// 行号 → 4 字节大端 hex（8 字符）。行号 > u32 上限时拒绝（事件数不可能达到）。
fn hex_u32_be(value : Int32) -> String {
  let counter = value.reinterpret_as_uint()
  @loomdb.hex_encode([
    (counter >> 24) & 0xFFU,
    (counter >> 16) & 0xFFU,
    (counter >> 8) & 0xFFU,
    counter & 0xFFU,
  ])
}

///|
/// 加密工具 op 分发：run() 在加载 box 之前调用（本组 op 不需要 box）。
fn crypto_op(
  op : String,
  input : @json.Json,
) -> Result[@json.Json, @loomdb.LoomError] {
  if op == "derive_key" {
    match
      @loomdb.derive_key_hex(
        field_string(input, "passphrase"),
        field_string(input, "salt"),
        field_int(input, "iterations"),
      ) {
      Ok(key) => Ok(ok_response(false, [("key", jstr(key))]))
      Err(error) => Err(error)
    }
  } else if op == "encrypt_text" {
    match
      @loomdb.encrypt_container_text(
        field_string(input, "key"),
        field_string(input, "nonce"),
        field_string(input, "aad"),
        field_string(input, "data"),
        field_int(input, "clock"),
        // P2 计数锚：SDK save_snapshot 传快照事件数（旧版快照无 count| 行
        // 时传 -1=未知，SDK snapshot_anchor 按 clock 对照兜底）；缺失（如
        // box.index 容器）为 0，该容器头无人按锚读取，无影响。
        field_int(input, "count"),
      ) {
      Ok(cipher) => Ok(ok_response(false, [("cipher", jstr(cipher))]))
      Err(error) => Err(error)
    }
  } else if op == "decrypt_text" {
    match
      @loomdb.decrypt_container_text(
        field_string(input, "key"),
        field_string(input, "aad"),
        field_string(input, "data"),
      ) {
      Ok(plain) => Ok(ok_response(false, [("plain", jstr(plain))]))
      Err(error) => Err(error)
    }
  } else if op == "encrypt_lines" {
    match
      encrypt_lines(
        field_string(input, "key"),
        field_string(input, "nonceSeed"),
        field_string(input, "aad"),
        field_string(input, "data"),
      ) {
      Ok(cipher) => Ok(ok_response(false, [("cipherData", jstr(cipher))]))
      Err(error) => Err(error)
    }
  } else {
    match
      decrypt_lines(
        field_string(input, "key"),
        field_string(input, "aad"),
        field_string(input, "data"),
      ) {
      Ok(plain) => Ok(ok_response(false, [("plainData", jstr(plain))]))
      Err(error) => Err(error)
    }
  }
}
