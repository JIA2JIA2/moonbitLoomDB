///|
fn escape_field(value : String) -> String {
  // 快速路径：无 % | 换行 回车 时直接返回原文，省掉 4 次 replace_all 各自全文扫描/分配。
  let mut needs_escape = false
  for char in value {
    if char == '%' || char == '|' || char == '\n' || char == '\r' {
      needs_escape = true
    }
  }
  if !needs_escape {
    return value
  }
  value
  .replace_all(old="%", new="%25")
  .replace_all(old="|", new="%7C")
  .replace_all(old="\n", new="%0A")
  .replace_all(old="\r", new="%0D")
}

///|
fn compare_event(a : Event, b : Event) -> Int32 {
  let by_clock = a.clock.compare(b.clock)
  if by_clock != 0 {
    return by_clock
  }
  let by_author = a.author.compare(b.author)
  if by_author != 0 {
    return by_author
  }
  a.id.compare(b.id)
}

///|
/// Fast path: O(n) check → already sorted → return events directly (zero-copy, zero-sort).
/// Merge path: 已排序主体 + 尾部乱序段（merge push 的典型形态）→ 尾段排序
/// O(m log m) + 线性归并 O(n)，避免整段 O(n log n) 全排序。
/// Fallback: O(n log n) copy + sort (defensive for merge/compact edge cases where events order may be broken).
/// NOTE: 必须返回 Array copy 因为 14 个调用者里有 mutate 返回值的场景（pack.mbt / history.mbt 等）。
/// 等价性：compare_event 以唯一 id 收尾（merge 已去重同 id），全序无并列，
/// 归并与 sort_by 结果逐元素一致——纯算法优化，语义零变更。
fn sorted_events(events : Array[Event]) -> Array[Event] {
  // O(n) 检查：如果已经 sorted → 安全 copy 再返回（调用者可能 mutate）
  let copy = events.copy()
  let n = copy.length()
  let mut sorted = true
  let mut i : Int32 = 1
  while i < n {
    match compare_event(copy[i - 1], copy[i]) {
      x if x <= 0 => i = i + 1
      _ => {
        sorted = false
        i = n
      }
    }
  }
  if sorted {
    return copy
  }
  // 尾部乱序段归并：k = 最长有序前缀长度（第一个逆序对位置）。
  // 主体 events[0..k) 有序，乱序段 events[k..n) 排序后线性归并。
  // 仅当乱序段显著小于整体（m * 2 < n）时走归并，否则全排序更省。
  let mut k : Int32 = 1
  while k < n {
    if compare_event(copy[k - 1], copy[k]) > 0 {
      break // k 停在第一个逆序对位置
    }
    k = k + 1
  }
  let tail_len = n - k
  if k > 0 && tail_len * 2 < n {
    let tail : Array[Event] = []
    let mut t = k
    while t < n {
      tail.push(copy[t])
      t = t + 1
    }
    tail.sort_by(compare_event)
    let out : Array[Event] = []
    let mut a : Int32 = 0
    let mut b : Int32 = 0
    while a < k && b < tail_len {
      if compare_event(copy[a], tail[b]) <= 0 {
        out.push(copy[a])
        a = a + 1
      } else {
        out.push(tail[b])
        b = b + 1
      }
    }
    while a < k {
      out.push(copy[a])
      a = a + 1
    }
    while b < tail_len {
      out.push(tail[b])
      b = b + 1
    }
    return out
  }
  copy.sort_by(compare_event)
  copy
}

///|

///|
/// 事件 kind 的快照编码（管道分隔格式）——写入 sb。
///
/// 性能（perf：写路径专项优化）：原实现以字符串 `+` 逐段拼接，每次拼接
/// 拷贝整个前缀（O(len²)）——快照导出是全量 O(n) 序列化且按节流周期反复
/// 发生，实测占 batch_apply_10k 的 bridge CPU 约三分之一。改为
/// 片段数组 + 一次 join（MoonBit String 不可变，`+` 拼接每次拷贝整个
/// 前缀——O(len²)；native 的 StringBuilder 亦为 concat 实现，同样拷贝，
/// 故统一用 parts.join 的一次性拼接），输出字节与原实现完全等价。
fn push_event_kind(p : Array[String], kind : EventKind) -> Unit {
  match kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) => {
      p.push("fact|")
      p.push(escape_field(subject))
      p.push("|")
      p.push(escape_field(predicate))
      p.push("|")
      p.push(escape_field(object))
      p.push("|")
      match valid_from {
        Some(value) => p.push(escape_field(value))
        None => ()
      }
      p.push("|")
      match valid_to {
        Some(value) => p.push(escape_field(value))
        None => ()
      }
      p.push("|")
      match source {
        Some(value) => p.push(escape_field(value))
        None => ()
      }
      p.push("|")
      match confidence {
        Some(value) => p.push(value.to_string())
        None => ()
      }
    }
    FactRetracted(subject, predicate) => {
      p.push("retract|")
      p.push(escape_field(subject))
      p.push("|")
      p.push(escape_field(predicate))
    }
    DependencyAdded(task_id, dependency) => {
      p.push("dep|")
      p.push(escape_field(task_id))
      p.push("|")
      p.push(escape_field(dependency))
    }
    DependencyRemoved(task_id, dependency) => {
      p.push("undep|")
      p.push(escape_field(task_id))
      p.push("|")
      p.push(escape_field(dependency))
    }
    TaskFieldSet(task_id, field, value) => {
      p.push("task|")
      p.push(escape_field(task_id))
      p.push("|")
      p.push(escape_field(field))
      p.push("|")
      p.push(escape_field(value))
    }
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      p.push("decision|")
      p.push(escape_field(id))
      p.push("|")
      p.push(escape_field(question))
      p.push("|")
      p.push(escape_field(choice))
      p.push("|")
      p.push(escape_field(rationale))
      p.push("|")
      match supersedes {
        Some(value) => p.push(escape_field(value))
        None => ()
      }
    }
    DecisionDepends(decision_id, dependency) => {
      p.push("ddep|")
      p.push(escape_field(decision_id))
      p.push("|")
      p.push(escape_field(dependency))
    }
    ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
      p.push("obs|")
      p.push(escape_field(id))
      p.push("|")
      p.push(escape_field(tool))
      p.push("|")
      p.push(escape_field(status))
      p.push("|")
      p.push(escape_field(summary))
      p.push("|")
      p.push(escape_field(task_id))
      match output_ref {
        Some(value) => {
          p.push("|")
          p.push(escape_field(value))
        }
        None => ()
      }
    }
    ArtifactAdded(id, name, uri, content_hash) => {
      p.push("artifact|")
      p.push(escape_field(id))
      p.push("|")
      p.push(escape_field(name))
      p.push("|")
      p.push(escape_field(uri))
      p.push("|")
      p.push(escape_field(content_hash))
    }
    PolicySet(scope, key, value, enabled) => {
      p.push("policy|")
      p.push(escape_field(scope))
      p.push("|")
      p.push(escape_field(key))
      p.push("|")
      p.push(escape_field(value))
      p.push("|")
      p.push(if enabled { "1" } else { "0" })
    }
    ActionStateSet(
      id,
      key,
      description,
      priority,
      depends,
      requires_approval,
      retry_delay,
      retry_max,
      attempts,
      status,
      observation_id,
      plan_id,
    ) => {
      p.push("action|")
      p.push(escape_field(id))
      p.push("|")
      p.push(escape_field(key))
      p.push("|")
      p.push(escape_field(description))
      p.push("|")
      p.push(escape_field(priority))
      p.push("|")
      p.push(escape_field(depends))
      p.push("|")
      p.push(if requires_approval { "1" } else { "0" })
      p.push("|")
      p.push(retry_delay.to_string())
      p.push("|")
      p.push(retry_max.to_string())
      p.push("|")
      p.push(attempts.to_string())
      p.push("|")
      p.push(escape_field(status))
      p.push("|")
      p.push(escape_field(observation_id))
      p.push("|")
      p.push(escape_field(plan_id))
    }
    MergeStrategySet(field, strategy) => {
      p.push("mstrategy|")
      p.push(escape_field(field))
      p.push("|")
      p.push(escape_field(strategy))
    }
    SecuritySet(category, target, detail, value) => {
      p.push("security|")
      p.push(escape_field(category))
      p.push("|")
      p.push(escape_field(target))
      p.push("|")
      p.push(escape_field(detail))
      p.push("|")
      p.push(escape_field(value))
    }
    DecisionRetracted(id) => {
      p.push("decision-retract|")
      p.push(escape_field(id))
    }
    ObservationRetracted(id) => {
      p.push("obs-retract|")
      p.push(escape_field(id))
    }
    ArtifactRetracted(id) => {
      p.push("artifact-retract|")
      p.push(escape_field(id))
    }
    TaskFieldCleared(task_id, field) => {
      p.push("task-clear|")
      p.push(escape_field(task_id))
      p.push("|")
      p.push(escape_field(field))
    }
    VectorSet(vector_id, components) => {
      // P2-13：浮点分量逗号串（Double.to_string——confidence 先例已验证
      // 跨端一致；向量段使 stateHash 覆盖向量变更）
      p.push("vec|")
      p.push(escape_field(vector_id))
      p.push("|")
      let mut first = true
      for value in components {
        if first {
          first = false
        } else {
          p.push(",")
        }
        p.push(value.to_string())
      }
    }
  }
}

///|
/// 事件 kind 的快照编码已统一走 write_event_kind（StringBuilder 写入），
/// 免逐段字符串拼接的 O(len²) 拷贝。

///|
pub fn encode_event(event : Event) -> String {
  let p : Array[String] = []
  p.push(event.clock.to_string())
  p.push("|")
  p.push(escape_field(event.author))
  p.push("|")
  p.push(escape_field(event.id))
  p.push("|")
  push_event_kind(p, event.kind)
  p.join("")
}

///|
fn rotate_right(value : UInt32, bits : Int32) -> UInt32 {
  (value >> bits) | (value << (32 - bits))
}

///|
fn as_uint(value : Int32) -> UInt32 {
  value.reinterpret_as_uint()
}

///|
/// B4：单字符 UTF-8 编码字节数（快路径 ASCII=1）
fn utf8_char_len(code : Int32) -> Int32 {
  if code < 0x80 {
    1
  } else if code < 0x800 {
    2
  } else if code < 0x10000 {
    3
  } else {
    4
  }
}

///|
/// 单字符 UTF-8 编码写入（bytes 预分配，写入位置由调用方推进）
fn utf8_write_char(code : Int32, bytes : Array[UInt32], pos : Int32) -> Int32 {
  let mut i = pos
  if code < 0x80 {
    bytes[i] = as_uint(code)
    i = i + 1
  } else if code < 0x800 {
    bytes[i] = 0xC0U | as_uint(code >> 6)
    bytes[i + 1] = 0x80U | as_uint(code & 0x3F)
    i = i + 2
  } else if code < 0x10000 {
    bytes[i] = 0xE0U | as_uint(code >> 12)
    bytes[i + 1] = 0x80U | as_uint((code >> 6) & 0x3F)
    bytes[i + 2] = 0x80U | as_uint(code & 0x3F)
    i = i + 3
  } else {
    bytes[i] = 0xF0U | as_uint(code >> 18)
    bytes[i + 1] = 0x80U | as_uint((code >> 12) & 0x3F)
    bytes[i + 2] = 0x80U | as_uint((code >> 6) & 0x3F)
    bytes[i + 3] = 0x80U | as_uint(code & 0x3F)
    i = i + 4
  }
  i
}

///|
/// B4：UTF-8 编码一次预分配（原 push 动态扩容改为两遍遍历 + 确切长度
/// make，消除大数组的多次扩容拷贝；HMAC / PBKDF2 共用路径同受益）。
fn utf8_encode(text : String) -> Array[UInt32] {
  let mut total = 0
  for char in text {
    total = total + utf8_char_len(char.to_int())
  }
  let bytes : Array[UInt32] = Array::make(total, 0U)
  let mut pos = 0
  for char in text {
    pos = utf8_write_char(char.to_int(), bytes, pos)
  }
  bytes
}

///|
/// SHA-256 原始压缩（字节级入口）：输入未填充的原始字节序列（每元素一字节），
/// 内部做填充，返回 32 字节摘要（每元素一字节）。
/// 注意：会 mutate 输入数组（追加填充字节），调用方须传临时数组。
/// sha256_hex / HMAC / PBKDF2 共用本函数。

///|
/// B4：SHA-256 轮常数提升为包级常量（原每次调用重建 64 元素数组）
let sha256_constants : Array[UInt32] = [
  0x428a2f98U, 0x71374491U, 0xb5c0fbcfU, 0xe9b5dba5U, 0x3956c25bU, 0x59f111f1U, 0x923f82a4U,
  0xab1c5ed5U, 0xd807aa98U, 0x12835b01U, 0x243185beU, 0x550c7dc3U, 0x72be5d74U, 0x80deb1feU,
  0x9bdc06a7U, 0xc19bf174U, 0xe49b69c1U, 0xefbe4786U, 0x0fc19dc6U, 0x240ca1ccU, 0x2de92c6fU,
  0x4a7484aaU, 0x5cb0a9dcU, 0x76f988daU, 0x983e5152U, 0xa831c66dU, 0xb00327c8U, 0xbf597fc7U,
  0xc6e00bf3U, 0xd5a79147U, 0x06ca6351U, 0x14292967U, 0x27b70a85U, 0x2e1b2138U, 0x4d2c6dfcU,
  0x53380d13U, 0x650a7354U, 0x766a0abbU, 0x81c2c92eU, 0x92722c85U, 0xa2bfe8a1U, 0xa81a664bU,
  0xc24b8b70U, 0xc76c51a3U, 0xd192e819U, 0xd6990624U, 0xf40e3585U, 0x106aa070U, 0x19a4c116U,
  0x1e376c08U, 0x2748774cU, 0x34b0bcb5U, 0x391c0cb3U, 0x4ed8aa4aU, 0x5b9cca4fU, 0x682e6ff3U,
  0x748f82eeU, 0x78a5636fU, 0x84c87814U, 0x8cc70208U, 0x90befffaU, 0xa4506cebU, 0xbef9a3f7U,
  0xc67178f2U,
]

///|
fn sha256_bytes(message : Array[UInt32]) -> Array[UInt32] {
  let original_length = message.length()
  message.push(0x80U)
  while message.length() % 64 != 56 {
    message.push(0U)
  }
  let bit_length = as_uint(original_length) * 8U
  message.push(0U)
  message.push(0U)
  message.push(0U)
  message.push(0U)
  message.push((bit_length >> 24) & 0xFFU)
  message.push((bit_length >> 16) & 0xFFU)
  message.push((bit_length >> 8) & 0xFFU)
  message.push(bit_length & 0xFFU)
  let state : Array[UInt32] = [
    0x6a09e667U, 0xbb67ae85U, 0x3c6ef372U, 0xa54ff53aU, 0x510e527fU, 0x9b05688cU,
    0x1f83d9abU, 0x5be0cd19U,
  ]
  let constants = sha256_constants
  let schedule : Array[UInt32] = Array::make(64, 0U)
  let mut offset = 0
  while offset < message.length() {
    // B4：unsafe_get 跳过边界检查——offset 循环不变量（padding 后长度为
    // 64 的倍数）保证 base+3 < length；调度展开的同理（索引 0..63 恒界内）
    for index in 0..<16 {
      let base = offset + index * 4
      schedule[index] = (message.unsafe_get(base) << 24) |
        (message.unsafe_get(base + 1) << 16) |
        (message.unsafe_get(base + 2) << 8) |
        message.unsafe_get(base + 3)
    }
    for index in 16..<64 {
      let s15 = schedule.unsafe_get(index - 15)
      let s2 = schedule.unsafe_get(index - 2)
      let small0 = rotate_right(s15, 7) ^ rotate_right(s15, 18) ^ (s15 >> 3)
      let small1 = rotate_right(s2, 17) ^ rotate_right(s2, 19) ^ (s2 >> 10)
      schedule[index] = schedule.unsafe_get(index - 16) +
        small0 +
        schedule.unsafe_get(index - 7) +
        small1
    }
    let mut a = state[0]
    let mut b = state[1]
    let mut c = state[2]
    let mut d = state[3]
    let mut e = state[4]
    let mut f = state[5]
    let mut g = state[6]
    let mut h = state[7]
    for index in 0..<64 {
      let sigma1 = rotate_right(e, 6) ^
        rotate_right(e, 11) ^
        rotate_right(e, 25)
      let choose = (e & f) ^ ((e ^ 0xFFFFFFFFU) & g)
      let temp1 = h +
        sigma1 +
        choose +
        constants.unsafe_get(index) +
        schedule.unsafe_get(index)
      let sigma0 = rotate_right(a, 2) ^
        rotate_right(a, 13) ^
        rotate_right(a, 22)
      let majority = (a & b) ^ (a & c) ^ (b & c)
      let temp2 = sigma0 + majority
      h = g
      g = f
      f = e
      e = d + temp1
      d = c
      c = b
      b = a
      a = temp1 + temp2
    }
    state[0] = state[0] + a
    state[1] = state[1] + b
    state[2] = state[2] + c
    state[3] = state[3] + d
    state[4] = state[4] + e
    state[5] = state[5] + f
    state[6] = state[6] + g
    state[7] = state[7] + h
    offset = offset + 64
  }
  let digest : Array[UInt32] = []
  for index in 0..<8 {
    let word = state[index]
    digest.push((word >> 24) & 0xFFU)
    digest.push((word >> 16) & 0xFFU)
    digest.push((word >> 8) & 0xFFU)
    digest.push(word & 0xFFU)
  }
  digest
}

///|
/// 文本入口：utf8 编码后取 hex 摘要（对外行为与重构前完全一致）。
fn sha256_hex(text : String) -> String {
  hex_encode(sha256_bytes(utf8_encode(text)))
}

///|
/// Fast path: O(n) check → keys already sorted → skip O(n log n) sort_by.
/// Hot path (facts put 按 predicate 升序插入 → HashMap bucket 顺序巧合/刚好字典序):
///   sorted 15/15 次实测, 跳过 sort 省掉 ~70% 排序开销
fn[V] sorted_keys(map : Map[String, V]) -> Array[String] {
  let keys = Array::from_iter(map.keys())
  // O(n) 检查：如果已排序就直接返回
  let mut sorted = true
  let mut i : Int32 = 1
  while i < keys.length() {
    match keys[i - 1].compare(keys[i]) {
      x if x <= 0 => i = i + 1
      _ => {
        sorted = false
        i = keys.length()
      }
    }
  }
  if sorted {
    return keys
  }
  keys.sort_by(fn(a, b) { a.compare(b) })
  keys
}

///|
/// B3 增量 canonical：fact 行生成（从 canonical_builder 抽出，拼接内容
/// 逐字符一致——hash 契约不变）。
fn fact_canonical_line(key : String, fact : FactState) -> String {
  "|fact|" +
  escape_field(key) +
  "|" +
  escape_field(fact.object) +
  "|" +
  escape_field(fact.event_id) +
  "|" +
  (if fact.retracted { "1" } else { "0" }) +
  "|" +
  (match fact.valid_from {
    Some(value) => escape_field(value)
    None => ""
  }) +
  "|" +
  (match fact.valid_to {
    Some(value) => escape_field(value)
    None => ""
  }) +
  "|" +
  (match fact.source {
    Some(value) => escape_field(value)
    None => ""
  }) +
  "|" +
  (match fact.confidence {
    Some(value) => value.to_string()
    None => ""
  })
}

///|
/// B3 增量 canonical：dependency 行生成。
fn dependency_canonical_line(
  dependency : String,
  state : DependencyState,
) -> String {
  "|dependency|" + escape_field(dependency) + "|" + escape_field(state.event_id)
}

///|
/// B3 增量 canonical：task field 行生成。
fn field_canonical_line(
  task_id_key : String,
  field : String,
  value : FieldState,
) -> String {
  "|field|" +
  escape_field(task_id_key) +
  "|" +
  escape_field(field) +
  "|" +
  escape_field(value.value) +
  "|" +
  escape_field(value.event_id)
}

///|
/// B3 增量 canonical 行缓存读取：锚（状态最后写事件的 event_id）匹配则
/// 取缓存行，否则生成并回填。行内容由锚唯一确定（事件重放确定性 + id
/// 唯一）→ 锚匹配 ⇔ 行新鲜；写路径零埋设（写后锚自然不匹配 → 重生成）。
fn canonical_line_cached(
  cache : Map[String, (String, String)],
  cache_key : String,
  anchor : String,
  generate : () -> String,
) -> String {
  match cache.get(cache_key) {
    Some((cached_anchor, line)) =>
      if cached_anchor == anchor {
        profile_hit("canonical.line_hit")
        line
      } else {
        profile_hit("canonical.line_miss")
        let line = generate()
        cache.set(cache_key, (anchor, line))
        line
      }
    None => {
      profile_hit("canonical.line_miss")
      let line = generate()
      cache.set(cache_key, (anchor, line))
      line
    }
  }
}

///|
/// canonical() 的 builder：collect 所有片段 → 一次性 join。
/// 替代 repeated `output = output +`（O(n²) 累积分配）。
/// B3：facts/dependencies/tasks 三类（状态大头）走锚定行缓存——行拼接
/// 只发生在状态变更后首次重建；其余类型数量小保持全量拼接。
fn canonical_builder(
  line_cache : Map[String, (String, String)],
  task_id : String,
  facts : Map[String, FactState],
  dependencies : Map[String, DependencyState],
  tasks : Map[String, Map[String, FieldState]],
  decision_ids : Array[String],
  decisions : Map[String, DecisionState],
  observation_ids : Array[String],
  observations : Map[String, ObservationState],
  artifact_ids : Array[String],
  artifacts : Map[String, ArtifactState],
  policies : Map[String, PolicyState],
  actions : Map[String, ActionState],
  merge_strategies : Map[String, String],
  permissions : Map[String, String],
  field_visibility : Map[String, Bool],
  sensitive_fields : Map[String, Bool],
  integrity_ledger : String?,
  vectors : Map[String, Array[Double]],
) -> String {
  let parts : Array[String] = []
  parts.push("loomdb:state:v1|")
  parts.push(escape_field(task_id))
  for key in sorted_keys(facts) {
    match facts.get(key) {
      Some(fact) =>
        parts.push(
          canonical_line_cached(line_cache, "f" + key, fact.event_id, fn() {
            fact_canonical_line(key, fact)
          }),
        )
      None => ()
    }
  }
  for dependency in sorted_keys(dependencies) {
    match dependencies.get(dependency) {
      Some(state) =>
        parts.push(
          canonical_line_cached(line_cache, "d" + dependency, state.event_id, fn() {
            dependency_canonical_line(dependency, state)
          }),
        )
      None => ()
    }
  }
  for task_id_key in sorted_keys(tasks) {
    match tasks.get(task_id_key) {
      Some(fields) =>
        for field in sorted_keys(fields) {
          match fields.get(field) {
            Some(value) =>
              parts.push(
                canonical_line_cached(
                  line_cache,
                  "t" + task_id_key + "\u{1f}" + field,
                  value.event_id,
                  fn() { field_canonical_line(task_id_key, field, value) },
                ),
              )
            None => ()
          }
        }
      None => ()
    }
  }
  for id in decision_ids {
    match decisions.get(id) {
      Some(value) => {
        let supersedes = match value.supersedes {
          Some(text) => escape_field(text)
          None => ""
        }
        let superseded_by = match value.superseded_by {
          Some(text) => escape_field(text)
          None => ""
        }
        let mut line = "|decision|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.question) +
          "|" +
          escape_field(value.choice) +
          "|" +
          escape_field(value.rationale) +
          "|" +
          supersedes +
          "|" +
          superseded_by
        let depends = value.depends_on.copy()
        depends.sort_by(fn(a, b) { a.compare(b) })
        for d in depends {
          line = line + "|ddep|" + escape_field(d)
        }
        parts.push(line)
      }
      None => ()
    }
  }
  for id in observation_ids {
    match observations.get(id) {
      Some(value) => {
        let mut line = "|observation|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.tool) +
          "|" +
          escape_field(value.status) +
          "|" +
          escape_field(value.summary) +
          "|" +
          escape_field(value.task_id)
        match value.output_ref {
          Some(oref) => line = line + "|" + escape_field(oref)
          None => ()
        }
        parts.push(line)
      }
      None => ()
    }
  }
  for id in artifact_ids {
    match artifacts.get(id) {
      Some(value) =>
        parts.push(
          "|artifact|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.name) +
          "|" +
          escape_field(value.uri) +
          "|" +
          escape_field(value.content_hash),
        )
      None => ()
    }
  }
  for storage_key in sorted_keys(policies) {
    match policies.get(storage_key) {
      Some(value) =>
        parts.push(
          "|policy|" +
          escape_field(value.scope) +
          "|" +
          escape_field(value.key) +
          "|" +
          escape_field(value.value) +
          "|" +
          (if value.enabled { "1" } else { "0" }),
        )
      None => ()
    }
  }
  for id in sorted_keys(actions) {
    match actions.get(id) {
      Some(value) =>
        parts.push(
          "|action|" +
          escape_field(value.id) +
          "|" +
          escape_field(value.key) +
          "|" +
          escape_field(value.description) +
          "|" +
          escape_field(value.priority) +
          "|" +
          escape_field(action_depends_csv(value.depends_on)) +
          "|" +
          (if value.requires_approval { "1" } else { "0" }) +
          "|" +
          value.retry_delay.to_string() +
          "|" +
          value.retry_max.to_string() +
          "|" +
          value.attempts.to_string() +
          "|" +
          escape_field(value.status) +
          "|" +
          escape_field(value.observation_id) +
          "|" +
          escape_field(value.plan_id),
        )
      None => ()
    }
  }
  for field in sorted_keys(merge_strategies) {
    match merge_strategies.get(field) {
      Some(value) =>
        parts.push(
          "|mstrategy|" + escape_field(field) + "|" + escape_field(value),
        )
      None => ()
    }
  }
  for agent in sorted_keys(permissions) {
    match permissions.get(agent) {
      Some(value) =>
        parts.push(
          "|permission|" + escape_field(agent) + "|" + escape_field(value),
        )
      None => ()
    }
  }
  for key in sorted_keys(field_visibility) {
    match field_visibility.get(key) {
      Some(value) =>
        parts.push(
          "|visibility|" +
          escape_field(key) +
          "|" +
          (if value { "1" } else { "0" }),
        )
      None => ()
    }
  }
  for field in sorted_keys(sensitive_fields) {
    match sensitive_fields.get(field) {
      Some(value) =>
        parts.push(
          "|sensitive|" +
          escape_field(field) +
          "|" +
          (if value { "1" } else { "0" }),
        )
      None => ()
    }
  }
  match integrity_ledger {
    Some(ledger) => parts.push("|seal|" + sha256_hex(ledger))
    None => ()
  }
  // P2-13：向量归约态段（vectors 非空时出现——旧盘面（无向量）canonical
  // 逐字节不变，stateHash 值仅在向量能力启用后演进）
  for vector_id in sorted_keys(vectors) {
    match vectors.get(vector_id) {
      Some(components) => {
        let comps : Array[String] = []
        for value in components {
          comps.push(value.to_string())
        }
        parts.push("|vector|" + escape_field(vector_id) + "|" + comps.join(","))
      }
      None => ()
    }
  }
  parts.join("")
}

///|
fn Box::canonical(self : Box) -> String {
  // 缓存命中 → 直接返回（5000 facts → 省掉 ~400KB 大字符串生成）
  match self.canonical_cache {
    Some(cached) => cached
    None => {
      let built = profile_stage("canonical", fn() {
        canonical_builder(
          self.canonical_line_cache,
          self.task_id,
          self.facts,
          self.dependencies,
          self.tasks,
          self.decision_ids,
          self.decisions,
          self.observation_ids,
          self.observations,
          self.artifact_ids,
          self.artifacts,
          self.policies,
          self.actions,
          self.merge_strategies,
          self.permissions,
          self.field_visibility,
          self.sensitive_fields,
          self.integrity_ledger,
          self.vectors,
        )
      })
      self.canonical_cache = Some(built)
      built
    }
  }
}

///|
pub fn Box::state_hash(self : Box) -> String {
  match self.state_hash_cache {
    Some(h) => h
    None => {
      let computed = if self.event_count() == 0 {
        "sha256:" + "0".repeat(64)
      } else {
        "sha256:" +
        profile_stage("sha256", fn() { sha256_hex(self.canonical()) })
      }
      self.state_hash_cache = Some(computed)
      computed
    }
  }
}

///|
/// B7：equivalence_hash 归一化单遍编码——canonical 的 code unit 流上从左
/// 到右非重叠匹配 old（escaped taskId），匹配段直接输出 "<task>" 的 ASCII
/// UTF-8 字节（固定 6 字节），其余逐码点编码，产出字节流直接喂
/// sha256_bytes。替代「整串 replace_all 构建 normalized 串（O(N) 扫描 +
/// 大串分配）→ utf8_encode 再两遍迭代」的三次遍历两次分配路径。
/// 等价性（与 utf8_encode(canonical.replace_all(old, "<task>")) 逐字节
/// 一致，wbtest 以真实 replace_all 路径为基准锁死）：
/// - replace_all 为 code unit 序列匹配（探针实证：BMP old 不命中代理对
///   内部 unit、代理对/孤立代理 old 均按 unit 序列非重叠从左到右替换），
///   本扫描同语义 → 匹配位置集合一致；
/// - "<task>" 为 ASCII，UTF-8 固定 6 字节 == utf8_encode("<task>")；
/// - 非匹配段手动 code unit 配对（高代理+低代理合并为 ≥0x10000 码点，
///   孤立/低代理原样，与 for ch in 迭代器语义一致——探针实证
///   [D83C,D83C,DFB0] → [D83C, 0x1F3B0]）+ utf8_write_char ==
///   utf8_encode 的逐码点编码（孤立代理按常规 3 字节，实证 ED A0 BC）。
/// 注：不用 get_char——其对孤立代理有 quirk（非零位置返回 None，与迭代
/// 器语义不一致），手动配对才是对齐基准。
fn match_units_at(
  units : ArrayView[UInt16],
  old_units : Array[UInt16],
  at : Int32,
) -> Bool {
  let len = old_units.length()
  let mut j = 1
  while j < len {
    if units.unsafe_get(at + j) != old_units[j] {
      return false
    }
    j = j + 1
  }
  true
}

///|
/// 位置 i 的码点（调用方按 code >= 0x10000 推断 unit 宽度：2 或 1）。
fn decode_unit_at(units : ArrayView[UInt16], n : Int32, i : Int32) -> Int32 {
  let unit = units.unsafe_get(i).to_int()
  if unit >= 0xD800 && unit < 0xDC00 && i + 1 < n {
    let next = units.unsafe_get(i + 1).to_int()
    if next >= 0xDC00 && next < 0xE000 {
      return 0x10000 + ((unit - 0xD800) << 10) + (next - 0xDC00)
    }
  }
  unit
}

///|
fn equivalence_normalized_utf8(
  canonical : String,
  old : String,
) -> Array[UInt32] {
  let old_len = old.length()
  // 防御分支：空 old 无匹配（build_box 的 task_id 非空白校验下不可达）
  if old_len == 0 {
    return utf8_encode(canonical)
  }
  let old_units : Array[UInt16] = Array::make(old_len, 0)
  for j in 0..<old_len {
    old_units[j] = old.get(j).unwrap_or(0)
  }
  let units = canonical.code_units()
  let n = canonical.length()
  let first = old_units[0]
  // pass1：匹配扫描 + 精确字节数计数（匹配段 6 字节，非匹配段按码点
  // utf8_char_len）——匹配起点收集后 pass2 免重复匹配检测。
  let matches : Array[Int32] = []
  let mut total = 0
  let mut i = 0
  while i < n {
    let unit = units.unsafe_get(i)
    if unit.to_int() < 0x80 {
      // ASCII 快路径（canonical 以 ASCII 为主）：免函数调用，单字节
      if unit == first && match_units_at(units, old_units, i) {
        matches.push(i)
        total = total + 6
        i = i + old_len
      } else {
        total = total + 1
        i = i + 1
      }
    } else if unit == first && match_units_at(units, old_units, i) {
      matches.push(i)
      total = total + 6
      i = i + old_len
    } else {
      let code = decode_unit_at(units, n, i)
      total = total + utf8_char_len(code)
      i = i + (if code >= 0x10000 { 2 } else { 1 })
    }
  }
  // pass2：按匹配起点分段填充（"<task>" 6 字节 + 逐码点 utf8_write_char）
  let bytes : Array[UInt32] = Array::make(total, 0U)
  let mut pos = 0
  let mut i = 0
  let mut m = 0
  let m_count = matches.length()
  while i < n {
    let unit = units.unsafe_get(i)
    if m < m_count && i == matches[m] {
      // "<task>" = 3C 74 61 73 6B 3E
      bytes[pos] = 0x3CU
      bytes[pos + 1] = 0x74U
      bytes[pos + 2] = 0x61U
      bytes[pos + 3] = 0x73U
      bytes[pos + 4] = 0x6BU
      bytes[pos + 5] = 0x3EU
      pos = pos + 6
      i = i + old_len
      m = m + 1
    } else if unit.to_int() < 0x80 {
      // ASCII 快路径：单字节直写，免函数调用
      bytes[pos] = unit.to_int().reinterpret_as_uint()
      pos = pos + 1
      i = i + 1
    } else {
      let code = decode_unit_at(units, n, i)
      pos = utf8_write_char(code, bytes, pos)
      i = i + (if code >= 0x10000 { 2 } else { 1 })
    }
  }
  bytes
}

///|
/// 跨 taskId 语义等价指纹：stateHash 含 taskId（盒子归属是状态的一部分），
/// fork 出不同 taskId 的盒双向合并后 stateHash 天然不同、不可直接比较。
/// 本指纹把 canonical 中本盒 taskId 的全部出现（头部、任务字段键、观测
/// 归属、task: 前缀的 policy scope）归一化为 "<task>" 占位符后再哈希，
/// 使「除 taskId 归属外语义相同」的状态得到相同指纹——v1.3 §9.4「合并后
/// 双方 stateHash 一致」在跨 taskId fork 场景下的可比形式。
/// 注意：这是辅助对比工具，非权威指纹；若其他字段恰好包含 taskId 文本
/// 会被一并归一（对称发生，只可能把不同状态判为等价，不会把相同状态
/// 判为不同）。stateHash 契约不变。
/// B7：归一化与 UTF-8 编码单遍完成（equivalence_normalized_utf8），免
/// normalized 整串分配；哈希值逐字节不变。
pub fn Box::equivalence_hash(self : Box) -> String {
  "sha256:" +
  hex_encode(
    sha256_bytes(
      equivalence_normalized_utf8(self.canonical(), escape_field(self.task_id)),
    ),
  )
}

///|
fn hex_digit(value : Int32) -> Char {
  let code = if value < 10 {
    '0'.to_int() + value
  } else {
    'a'.to_int() + value - 10
  }
  match code.to_char() {
    Some(char) => char
    None => '0'
  }
}

///|
fn json_escape(value : String) -> String {
  // 快速路径：无任何需转义字符（" \ \n \r \t 或 <0x20 控制字符）时直接返回原文。
  // 常见 id/subject/predicate/object/中文文本均走此路径，避免逐字符分配 String 再 join。
  let mut needs_escape = false
  for char in value {
    if char == '"' ||
      char == '\\' ||
      char == '\n' ||
      char == '\r' ||
      char == '\t' {
      needs_escape = true
    } else if char.to_int() < 0x20 {
      needs_escape = true
    }
  }
  if !needs_escape {
    return value
  }
  // 慢路径：收集片段后一次 join，避免逐字符 output = output + 的 O(len²) 复制。
  let parts : Array[String] = []
  for char in value {
    match char {
      '"' => parts.push("\\\"")
      '\\' => parts.push("\\\\")
      '\n' => parts.push("\\n")
      '\r' => parts.push("\\r")
      '\t' => parts.push("\\t")
      _ =>
        if char.to_int() < 0x20 {
          parts.push(
            "\\u00" +
            hex_digit(char.to_int() >> 4).to_string() +
            hex_digit(char.to_int() & 0xF).to_string(),
          )
        } else {
          parts.push(char.to_string())
        }
    }
  }
  parts.join("")
}

///|

///|
/// 事件 JSON 的 kind 载荷（不含前导逗号）——写入 sb。
///
/// 性能（perf：写路径专项优化）：原实现以字符串 `+` 逐段拼接，每次
/// 拼接拷贝整个前缀（O(len²)）——实测事件内容每增 200 字节，每事件序列化
/// 耗时从 61µs 涨到 316µs（5×），直接放大 batch_apply_10k。改用
/// 片段数组 + 一次 join（MoonBit String 不可变，`+` 拼接每次拷贝整个
/// 前缀——O(len²)；native 的 StringBuilder 亦为 concat 实现，同样拷贝，
/// 故统一用 parts.join 的一次性拼接），输出字节与原实现完全等价。
fn push_event_kind_payload(p : Array[String], kind : EventKind) -> Unit {
  match kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) => {
      p.push("\"kind\":\"fact\",\"subject\":\"")
      p.push(json_escape(subject))
      p.push("\",\"predicate\":\"")
      p.push(json_escape(predicate))
      p.push("\",\"object\":\"")
      p.push(json_escape(object))
      p.push("\"")
      match valid_from {
        Some(value) => {
          p.push(",\"validFrom\":\"")
          p.push(json_escape(value))
          p.push("\"")
        }
        None => ()
      }
      match valid_to {
        Some(value) => {
          p.push(",\"validTo\":\"")
          p.push(json_escape(value))
          p.push("\"")
        }
        None => ()
      }
      match source {
        Some(value) => {
          p.push(",\"source\":\"")
          p.push(json_escape(value))
          p.push("\"")
        }
        None => ()
      }
      match confidence {
        Some(value) => {
          p.push(",\"confidence\":")
          p.push(value.to_string())
        }
        None => ()
      }
    }
    FactRetracted(subject, predicate) => {
      p.push("\"kind\":\"retract\",\"subject\":\"")
      p.push(json_escape(subject))
      p.push("\",\"predicate\":\"")
      p.push(json_escape(predicate))
      p.push("\"")
    }
    DependencyAdded(task_id, dependency) => {
      p.push("\"kind\":\"dep\",\"taskId\":\"")
      p.push(json_escape(task_id))
      p.push("\",\"dependency\":\"")
      p.push(json_escape(dependency))
      p.push("\"")
    }
    DependencyRemoved(task_id, dependency) => {
      p.push("\"kind\":\"undep\",\"taskId\":\"")
      p.push(json_escape(task_id))
      p.push("\",\"dependency\":\"")
      p.push(json_escape(dependency))
      p.push("\"")
    }
    TaskFieldSet(task_id, field, value) => {
      p.push("\"kind\":\"task\",\"taskId\":\"")
      p.push(json_escape(task_id))
      p.push("\",\"field\":\"")
      p.push(json_escape(field))
      p.push("\",\"value\":\"")
      p.push(json_escape(value))
      p.push("\"")
    }
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      p.push("\"kind\":\"decision\",\"decisionId\":\"")
      p.push(json_escape(id))
      p.push("\",\"question\":\"")
      p.push(json_escape(question))
      p.push("\",\"choice\":\"")
      p.push(json_escape(choice))
      p.push("\",\"rationale\":\"")
      p.push(json_escape(rationale))
      p.push("\"")
      match supersedes {
        Some(value) => {
          p.push(",\"supersedes\":\"")
          p.push(json_escape(value))
          p.push("\"")
        }
        None => ()
      }
    }
    DecisionDepends(decision_id, dependency) => {
      p.push("\"kind\":\"ddep\",\"decisionId\":\"")
      p.push(json_escape(decision_id))
      p.push("\",\"dependency\":\"")
      p.push(json_escape(dependency))
      p.push("\"")
    }
    ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
      p.push("\"kind\":\"observation\",\"observationId\":\"")
      p.push(json_escape(id))
      p.push("\",\"tool\":\"")
      p.push(json_escape(tool))
      p.push("\",\"status\":\"")
      p.push(json_escape(status))
      p.push("\",\"summary\":\"")
      p.push(json_escape(summary))
      p.push("\",\"taskId\":\"")
      p.push(json_escape(task_id))
      p.push("\"")
      match output_ref {
        Some(value) => {
          p.push(",\"outputRef\":\"")
          p.push(json_escape(value))
          p.push("\"")
        }
        None => ()
      }
    }
    ArtifactAdded(id, name, uri, content_hash) => {
      p.push("\"kind\":\"artifact\",\"artifactId\":\"")
      p.push(json_escape(id))
      p.push("\",\"name\":\"")
      p.push(json_escape(name))
      p.push("\",\"uri\":\"")
      p.push(json_escape(uri))
      p.push("\",\"contentHash\":\"")
      p.push(json_escape(content_hash))
      p.push("\"")
    }
    PolicySet(scope, key, value, enabled) => {
      p.push("\"kind\":\"policy\",\"scope\":\"")
      p.push(json_escape(scope))
      p.push("\",\"key\":\"")
      p.push(json_escape(key))
      p.push("\",\"value\":\"")
      p.push(json_escape(value))
      p.push("\",\"enabled\":")
      p.push(if enabled { "true" } else { "false" })
    }
    ActionStateSet(
      id,
      key,
      description,
      priority,
      depends,
      requires_approval,
      retry_delay,
      retry_max,
      attempts,
      status,
      observation_id,
      plan_id,
    ) => {
      p.push("\"kind\":\"action\",\"actionId\":\"")
      p.push(json_escape(id))
      p.push("\",\"key\":\"")
      p.push(json_escape(key))
      p.push("\",\"description\":\"")
      p.push(json_escape(description))
      p.push("\",\"priority\":\"")
      p.push(json_escape(priority))
      p.push("\",\"depends\":\"")
      p.push(json_escape(depends))
      p.push("\",\"requiresApproval\":")
      p.push(if requires_approval { "true" } else { "false" })
      p.push(",\"retryDelay\":")
      p.push(retry_delay.to_string())
      p.push(",\"retryMax\":")
      p.push(retry_max.to_string())
      p.push(",\"attempts\":")
      p.push(attempts.to_string())
      p.push(",\"status\":\"")
      p.push(json_escape(status))
      p.push("\",\"observationId\":\"")
      p.push(json_escape(observation_id))
      p.push("\",\"planId\":\"")
      p.push(json_escape(plan_id))
      p.push("\"")
    }
    MergeStrategySet(field, strategy) => {
      p.push("\"kind\":\"merge-strategy\",\"field\":\"")
      p.push(json_escape(field))
      p.push("\",\"strategy\":\"")
      p.push(json_escape(strategy))
      p.push("\"")
    }
    SecuritySet(category, target, detail, value) => {
      p.push("\"kind\":\"security\",\"category\":\"")
      p.push(json_escape(category))
      p.push("\",\"target\":\"")
      p.push(json_escape(target))
      p.push("\",\"detail\":\"")
      p.push(json_escape(detail))
      p.push("\",\"value\":\"")
      p.push(json_escape(value))
      p.push("\"")
    }
    DecisionRetracted(id) => {
      p.push("\"kind\":\"decision-retract\",\"decisionId\":\"")
      p.push(json_escape(id))
      p.push("\"")
    }
    ObservationRetracted(id) => {
      p.push("\"kind\":\"obs-retract\",\"observationId\":\"")
      p.push(json_escape(id))
      p.push("\"")
    }
    ArtifactRetracted(id) => {
      p.push("\"kind\":\"artifact-retract\",\"artifactId\":\"")
      p.push(json_escape(id))
      p.push("\"")
    }
    TaskFieldCleared(task_id, field) => {
      p.push("\"kind\":\"task-clear\",\"taskId\":\"")
      p.push(json_escape(task_id))
      p.push("\",\"field\":\"")
      p.push(json_escape(field))
      p.push("\"")
    }
    VectorSet(vector_id, components) => {
      p.push("\"kind\":\"vector\",\"vectorId\":\"")
      p.push(json_escape(vector_id))
      p.push("\",\"dim\":")
      p.push(components.length().to_string())
      p.push(",\"components\":[")
      let mut first = true
      for value in components {
        if first {
          first = false
        } else {
          p.push(",")
        }
        p.push(value.to_string())
      }
      p.push("]")
    }
  }
}

///|
/// 事件 JSON 行（events.jsonl 磁盘格式）。
///
/// 性能（perf：写路径专项优化）：原实现分 head/body 两段字符串 `+` 拼接，
/// 每次拼接拷贝整个前缀（O(len²)）。改为 StringBuilder 一次性构建；
/// kind 载荷复用同一份 kind_payload（原实现用 body[1:] 派生 payload），
/// 输出字节完全等价。
pub fn event_json(event : Event) -> String {
  let p : Array[String] = []
  p.push("{\"id\":\"")
  p.push(json_escape(event.id))
  p.push("\",\"author\":\"")
  p.push(json_escape(event.author))
  p.push("\",\"clock\":")
  p.push(event.clock.to_string())
  // I1：schema 版本元数据——不进 canonical/stateHash，仅 JSONL 携带。
  p.push(",\"schemaVersion\":")
  p.push(event.schema_version.to_string())
  let kp : Array[String] = []
  push_event_kind_payload(kp, event.kind)
  let kind_payload = kp.join("")
  p.push(",\"type\":\"")
  p.push(event_type_name(event.kind))
  p.push("\",\"actor\":\"")
  p.push(json_escape(event.author))
  p.push("\",\"lamport\":")
  p.push(event.clock.to_string())
  p.push(",\"payload\":{")
  p.push(kind_payload)
  p.push("},\"refs\":")
  p.push(event_refs_json(event.kind))
  p.push(",")
  p.push(kind_payload)
  p.push("}")
  p.join("")
}

///|
/// 事件的规范类型名（供 event JSON 的 `type` 字段使用）。
fn event_type_name(kind : EventKind) -> String {
  match kind {
    FactSet(_, _, _, _, _, _, _) => "fact"
    FactRetracted(_, _) => "retract"
    DependencyAdded(_, _) => "dep"
    DependencyRemoved(_, _) => "undep"
    TaskFieldSet(_, _, _) => "task"
    DecisionAdded(_, _, _, _, _) => "decision"
    DecisionDepends(_, _) => "ddep"
    ObservationAdded(_, _, _, _, _, _) => "observation"
    ArtifactAdded(_, _, _, _) => "artifact"
    PolicySet(_, _, _, _) => "policy"
    ActionStateSet(_, _, _, _, _, _, _, _, _, _, _, _) => "action"
    MergeStrategySet(_, _) => "merge-strategy"
    SecuritySet(_, _, _, _) => "security"
    DecisionRetracted(_) => "decision-retract"
    ObservationRetracted(_) => "obs-retract"
    ArtifactRetracted(_) => "artifact-retract"
    TaskFieldCleared(_, _) => "task-clear"
    VectorSet(_, _) => "vector"
  }
}

///|
fn refs_json_array(items : Array[String]) -> String {
  // 性能（perf：写路径专项优化）：原实现 output = output + ... 每次拷贝
  // 整个累计串（O(n²)）——改为片段收集后一次 join，输出字节等价。
  let parts : Array[String] = []
  for item in items {
    parts.push("\"" + json_escape(item) + "\"")
  }
  "[" + parts.join(",") + "]"
}

///|
/// 事件引用集合（供 event JSON 的 `refs` 字段使用）。
fn event_refs_json(kind : EventKind) -> String {
  match kind {
    DependencyAdded(_, dependency) => refs_json_array([dependency])
    DependencyRemoved(_, dependency) => refs_json_array([dependency])
    DecisionDepends(_, dependency) => refs_json_array([dependency])
    ActionStateSet(_, _, _, _, depends_display, _, _, _, _, _, _, _) =>
      refs_json_array(action_depends(depends_display))
    _ => "[]"
  }
}

///|

///|
/// 事件数组 → JSONL（O(m)，供协议 v4 merge 增量响应编码 new_events）。
pub fn encode_events_jsonl(events : Array[Event]) -> String {
  // 行格式必须与 export_events_jsonl 一致（event_json JSON 行）：SDK 追加
  // 进 events.jsonl 后 delta_events / context 等按 JSON 逐行解析。
  let parts : Array[String] = []
  for event in events {
    parts.push(event_json(event))
    parts.push("\n")
  }
  parts.join("")
}

///|
pub fn Box::export_events_jsonl(self : Box) -> String {
  let ordered = sorted_events(self.events)
  let parts : Array[String] = []
  for event in ordered {
    parts.push(event_json(event))
  }
  if parts.is_empty() {
    ""
  } else {
    // join 一次性拼接，避免 output = output + 的 O(n²) 累积分配。
    parts.join("\n") + "\n"
  }
}

///|
/// 增量导出：仅序列化 stored events[start..]。
/// 新事件恒 append 末尾且 clock 递增，故 self.events 始终有序，无需 sorted/全量遍历，
/// 复杂度 O(新增)。供 bridge 的 apply 在协议 v2 下回传 appendedEvents，避免每次写
/// 全量重导 events（append N 次 → O(N²)）。
pub fn Box::export_events_jsonl_from(self : Box, start : Int32) -> String {
  let parts : Array[String] = []
  let n = self.events.length()
  let mut i = start
  while i < n {
    parts.push(event_json(self.events[i]))
    i = i + 1
  }
  if parts.is_empty() {
    ""
  } else {
    parts.join("\n") + "\n"
  }
}
