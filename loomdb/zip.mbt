// ──────────────────────────────────────────────────────────────
// F5 传输压缩：zlib 容器（RFC 1950）+ deflate 固定哈夫曼（RFC 1951）
//
// 一条纯 MoonBit 实现，覆盖 Native / Wasm / JS / 浏览器四平台。
// 范围（方案 B：响应方向压缩 only）：
//   - 内核只实现压缩（deflate 固定哈夫曼 + LZ77 滑窗 + adler32）；
//     解压由宿主标准库承担（Python zlib / Node zlib / Go compress）
//   - 输出 base64(zlib(utf8(text)))——可直接内嵌 JSON 响应字段
//   - 传输字段标记 "GZ:" 前缀（自描述），宿主逐字段检测还原
//
// 实现边界与正确性锚：
//   - LZ77 贪心匹配（无 lazy matching），哈希链深度 64，窗口 32KB，
//     min match 3 / max match 258
//   - 单个 block（BFINAL=1 + BTYPE=01），RFC 1951 允许任意长 block
//   - adler32 用 NMAX=5552 批取模（RFC 1950 附录建议，避免逐字节 mod）
//   - length/dist 编码表按 RFC 1951 §3.2.5 静态表驱动（非循环推导，
//     消除表项推导错误）
//   - 内核 wbtest 只锚 adler32/结构/长度收益；压缩正确性由探针宿主
//     zlib.decompress + 内容逐字节比对锚定（自实现+自解压是同源盲区
//     ——宿主标准库反解是独立参照）
// ──────────────────────────────────────────────────────────────

///|
/// worth 阈值：UTF-8 字节数低于此不尝试压缩（base64 1.33× 膨胀 +
/// 容器头，小文本压缩必然反膨胀）
const ZIP_MIN_BYTES : Int32 = 1024

///|
/// F5 压缩入口：base64(zlib(utf8(text)))。
/// 不足 ZIP_MIN_BYTES 或压缩无收益（base64 后 ≥ 原文字节）时返回
/// None——调用方回退原文（天然反膨胀保险）。
pub fn zlib_compress_text_if_worth(text : String) -> String? {
  let bytes = utf8_encode(text)
  if bytes.length() < ZIP_MIN_BYTES {
    return None
  }
  let deflated = deflate_fixed(bytes)
  let compressed : Array[UInt32] = [0x78U, 0x01U] // 0x78 0x01：CM=8 CINFO=7，FCHECK 合法（0x7801 % 31 == 0）
  for byte in deflated {
    compressed.push(byte)
  }
  let checksum = adler32(bytes)
  compressed.push((checksum >> 24) & 0xFFU)
  compressed.push((checksum >> 16) & 0xFFU)
  compressed.push((checksum >> 8) & 0xFFU)
  compressed.push(checksum & 0xFFU)
  let encoded = base64_encode(compressed)
  if encoded.length() >= bytes.length() {
    return None
  }
  Some(encoded)
}

///|
/// RFC 1950 adler32（NMAX 批取模）
pub fn adler32(data : Array[UInt32]) -> UInt32 {
  let mut a : UInt32 = 1U
  let mut b : UInt32 = 0U
  let mod_value : UInt32 = 65521U
  let nmax : Int32 = 5552
  let total = data.length()
  let mut offset = 0
  while offset < total {
    let chunk_end = if offset + nmax < total { offset + nmax } else { total }
    while offset < chunk_end {
      a = a + data[offset]
      b = b + a
      offset = offset + 1
    }
    a = a % mod_value
    b = b % mod_value
  }
  (b << 16) | a
}

///|
/// LSB-first 位流写入器（RFC 1951：字节内 bit0 在前）
priv struct BitWriter {
  out : Array[UInt32]
  mut acc : Int32
  mut nbits : Int32
}

///|
fn BitWriter::new() -> BitWriter {
  { out: Array(capacity=0), acc: 0, nbits: 0, }
}

///|
/// 写 n 位（value 低位在前）；调用方保证 n ≤ 32（acc 位宽余量充足）
fn BitWriter::write_bits(
  self : BitWriter,
  value : Int32,
  nbits : Int32,
) -> Unit {
  let mask = (1 << nbits) - 1
  self.acc = self.acc | ((value & mask) << self.nbits)
  self.nbits = self.nbits + nbits
  while self.nbits >= 8 {
    self.out.push((self.acc & 0xFF).reinterpret_as_uint() & 0xFFU)
    self.acc = self.acc >> 8
    self.nbits = self.nbits - 8
  }
}

///|
/// 写 Huffman 码（RFC 1951：code 按最高有效位在前打包）——整码位反转
/// 后一次写入（等价逐位 MSB→LSB，避免逐位循环）
fn BitWriter::write_huffman(
  self : BitWriter,
  code : Int32,
  bits : Int32,
) -> Unit {
  let mut reversed = 0
  for i in 0..<bits {
    reversed = reversed | (((code >> i) & 1) << (bits - 1 - i))
  }
  self.write_bits(reversed, bits)
}

///|
fn BitWriter::flush(self : BitWriter) -> Unit {
  if self.nbits > 0 {
    self.out.push((self.acc & 0xFF).reinterpret_as_uint() & 0xFFU)
    self.acc = 0
    self.nbits = 0
  }
}

///|
/// deflate token：literal 或 (length, dist) 匹配
priv struct ZipToken {
  is_match : Bool
  lit : Int32
  length : Int32
  dist : Int32
}

///|
/// LZ77 贪心匹配：3 字节哈希链（head/prev 表），窗口 32KB，链深 64。
/// 匹配覆盖区间的每个位置都登记进链（保证后续位置可回引全部前文）。
fn lz77_tokens(data : Array[UInt32]) -> Array[ZipToken] {
  let total = data.length()
  let tokens : Array[ZipToken] = Array(capacity=0)
  if total == 0 {
    return tokens
  }
  let head : Array[Int32] = Array::make(32768, -1)
  let prev : Array[Int32] = Array::make(32768, -1)
  let mut pos = 0
  while pos < total {
    let mut best_len = 0
    let mut best_dist = 0
    if pos + 3 <= total {
      let b0 = data[pos].reinterpret_as_int()
      let b1 = data[pos + 1].reinterpret_as_int()
      let b2 = data[pos + 2].reinterpret_as_int()
      let h = (b0 * 65536 + b1 * 256 + b2) & 32767
      let mut candidate = head[h]
      let mut chain = 0
      while candidate >= 0 && chain < 64 {
        let dist = pos - candidate
        if dist > 32768 {
          break
        }
        let max_len = if total - pos < 258 { total - pos } else { 258 }
        let mut length = 0
        while length < max_len && data[candidate + length] == data[pos + length] {
          length = length + 1
        }
        if length > best_len {
          best_len = length
          best_dist = dist
          if length >= max_len {
            break
          }
        }
        candidate = prev[candidate & 32767]
        chain = chain + 1
      }
    }
    if best_len >= 3 {
      tokens.push({ is_match: true, lit: 0, length: best_len, dist: best_dist, })
      let mut covered = 0
      while covered < best_len {
        let p = pos + covered
        if p + 3 <= total {
          let b0 = data[p].reinterpret_as_int()
          let b1 = data[p + 1].reinterpret_as_int()
          let b2 = data[p + 2].reinterpret_as_int()
          let h = (b0 * 65536 + b1 * 256 + b2) & 32767
          prev[p & 32767] = head[h]
          head[h] = p
        }
        covered = covered + 1
      }
      pos = pos + best_len
    } else {
      if pos + 3 <= total {
        let b0 = data[pos].reinterpret_as_int()
        let b1 = data[pos + 1].reinterpret_as_int()
        let b2 = data[pos + 2].reinterpret_as_int()
        let h = (b0 * 65536 + b1 * 256 + b2) & 32767
        prev[pos & 32767] = head[h]
        head[h] = pos
      }
      tokens.push({
        is_match: false,
        lit: data[pos].reinterpret_as_int(),
        length: 0,
        dist: 0,
      })
      pos = pos + 1
    }
  }
  tokens
}

///|
/// literal/length 固定哈夫曼码（RFC 1951 §3.2.6）→ (code, bits)
fn fixed_lit_code(sym : Int32) -> (Int32, Int32) {
  if sym < 144 {
    (0x30 + sym, 8)
  } else if sym < 256 {
    (0x190 + sym - 144, 9)
  } else if sym < 280 {
    (sym - 256, 7)
  } else {
    (0xC0 + sym - 280, 8)
  }
}

///|
/// length code 表（RFC 1951 §3.2.5，codes 257-285）：
/// base lengths 与 extra bits；code 284 覆盖 227-257，285 = 258
let length_base_tab : Array[Int32] = [
  3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83,
  99, 115, 131, 163, 195, 227, 258,
]

///|
let length_extra_tab : Array[Int32] = [
  0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5,
  5, 0,
]

///|
/// length (3..258) → (code, extra_bits, extra_val)
fn length_extra(length : Int32) -> (Int32, Int32, Int32) {
  let mut index = length_base_tab.length() - 1
  while length_base_tab[index] > length {
    index = index - 1
  }
  (257 + index, length_extra_tab[index], length - length_base_tab[index])
}

///|
/// distance code 表（RFC 1951 §3.2.5，codes 0-29）
let dist_base_tab : Array[Int32] = [
  1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
  1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577,
]

///|
let dist_extra_tab : Array[Int32] = [
  0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11,
  12, 12, 13, 13,
]

///|
/// dist (1..32768) → (code, extra_bits, extra_val)
fn dist_extra(dist : Int32) -> (Int32, Int32, Int32) {
  let mut index = dist_base_tab.length() - 1
  while dist_base_tab[index] > dist {
    index = index - 1
  }
  (index, dist_extra_tab[index], dist - dist_base_tab[index])
}

///|
/// deflate 固定哈夫曼编码（单 block BFINAL=1 BTYPE=01）
fn deflate_fixed(data : Array[UInt32]) -> Array[UInt32] {
  let bw = BitWriter::new()
  bw.write_bits(1, 1) // BFINAL=1
  bw.write_bits(1, 2) // BTYPE=01 固定哈夫曼
  for token in lz77_tokens(data) {
    if token.is_match {
      let (lcode, lextra_bits, lextra) = length_extra(token.length)
      let (lcode_val, lcode_bits) = fixed_lit_code(lcode)
      bw.write_huffman(lcode_val, lcode_bits)
      if lextra_bits > 0 {
        bw.write_bits(lextra, lextra_bits)
      }
      let (dcode, dextra_bits, dextra) = dist_extra(token.dist)
      bw.write_huffman(dcode, 5)
      if dextra_bits > 0 {
        bw.write_bits(dextra, dextra_bits)
      }
    } else {
      let (code, bits) = fixed_lit_code(token.lit)
      bw.write_huffman(code, bits)
    }
  }
  let (eob_code, eob_bits) = fixed_lit_code(256) // end-of-block
  bw.write_huffman(eob_code, eob_bits)
  bw.flush()
  bw.out
}
