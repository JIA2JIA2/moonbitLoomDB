// ── F5 传输压缩内核锚：adler32 已知向量 + zlib 容器结构 + 压缩收益 ──
// 压缩正确性（deflate 流可被标准库解）由 scripts/f5_transfer_test.py 的
// 宿主 zlib.decompress + 内容逐字节比对锚定（自实现+自解压是同源盲区）。

///|
/// 测试辅助：重复拼接文本
fn repeat_text(unit : String, times : Int32) -> String {
  let sb = StringBuilder()
  for _ in 0..<times {
    sb.write_string(unit)
  }
  sb.to_string()
}

///|
/// RFC 1950 adler32 锚：空输入 = 1；[1] 手算 a=2 b=2 → 0x00020002
test "f5: adler32 known vectors" {
  assert_eq(adler32([]), 1U)
  assert_eq(adler32([1U]), 0x00020002U)
  // 维基百科标准例：adler32("Wikipedia") = 0x11E60398
  let wiki = Array::from_iter(
    "Wikipedia".iter().map(fn(c) { c.to_int().reinterpret_as_uint() }),
  )
  assert_eq(adler32(wiki), 0x11E60398U)
}

///|
/// zlib 容器结构：base64 首 3 字符 "eAE"（0x78 0x01 头）；小文本不压
/// （worth 阈值）；重复文本压缩收益显著
test "f5: zlib container structure and worth threshold" {
  assert_true(zlib_compress_text_if_worth("short") is None)
  let long = repeat_text("loomdb-f5-transfer-compression ", 200) // ~6000 字节
  match zlib_compress_text_if_worth(long) {
    Some(encoded) => {
      // base64(zlib)：首字节 0x78 0x01 → base64 前 3 字符 "eAH"
      // （0x78 0x01 0x... → 6bit 组 011110/000000/0001xx：'e','A','H'）
      let expected = "eAH"
      for i in 0..<3 {
        assert_eq(encoded[i], expected[i])
      }
      // 高重复文本压缩收益：base64 后仍显著小于原文（<60%）
      assert_true(encoded.length() * 2 < long.length())
    }
    None => abort("long repetitive text must compress")
  }
}

///|
/// 长度收益锚：JSONL 形态文本（重复键名）压缩后 < 2/3
test "f5: jsonl-like compression ratio" {
  let line = "{\"id\":\"eN\",\"clock\":N,\"author\":\"agent:a\",\"type\":\"fact\"," +
    "{\"subject\":\"sN\",\"predicate\":\"p\",\"object\":\"vN\"}\n"
  let jsonl = repeat_text(line, 120) // ~10KB JSONL 形态
  match zlib_compress_text_if_worth(jsonl) {
    Some(encoded) => assert_true(encoded.length() * 3 < jsonl.length() * 2)
    None => abort("jsonl-like text must compress")
  }
}
