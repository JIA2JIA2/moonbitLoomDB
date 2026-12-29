///|
const DATA_VIA_STDIN : String = "@@stdin"

///|
/// P0-d v4 apply 快照导出节流阈值：无 base 盒快照时钟增量达到该值才
/// 重写 box.snapshot（写放大 O(N)→O(增量)+O(N)/间隔）。落后窗口由 SDK
/// 组合 data（snapshot+delta）与落后回退兜底。
// D2：快照节流间隔——写放大系数实测（d2_wal_probe.py）：events 追加
// O(N) + 快照全量重写 O(N/I·snapshot)。I=5000 实测写放大 1.11 但暴露
// **P0-c 组合恢复等价性缺口**：SDK 组合恢复（snapshot+delta）在 lag>2000
// 时 stateHash 与 events 直载漂移（eventCount 相同——bridge store 组合
// 解析的等价性缺口，p0 acceptance 指标 1 hash 漂移实证；内核组合路径
// wbtest 等价 ✓，缺口在 bridge store 层）——回退 I=2000（lag≤2000 的
// 组合等价由 p0_incremental_equiv_test 锁定，实测写放大 1.18 <2 达标）；
// 缺口修复（bridge store 组合解析）转 A7 跟踪。
const SNAPSHOT_INTERVAL : Int32 = 2000

///|
/// P2 兼容（moonc 20261207 行为变化）：@io.TextReader.read_until 单行
/// ~4KB 上限，超限进程崩溃（p0_acceptance 100 ops/批的 ~6-7KB request
/// 行、>4KB 的大事件行均触发）。此读取器用字节级 @stdio.stdin.read()
/// 分块累积、自行找换行，无单行长度限制；data 段累积指针摊还 O(N)。
struct LineBuf {
  mut data : Array[Byte]
  mut pos : Int32 // 已消费游标（data[pos..] 为未消费字节）
}

///|
fn LineBuf::new() -> LineBuf {
  { data: [], pos: 0, }
}

///|
/// 残量超过半数时压缩到头部，防止长流场景 O(N²) 拷贝。
fn LineBuf::compact(self : LineBuf) -> Unit {
  if self.pos > 0 && self.pos * 2 >= self.data.length() {
    let rest : Array[Byte] = []
    for i in self.pos..<self.data.length() {
      rest.push(self.data[i])
    }
    self.data = rest
    self.pos = 0
  }
}

///|
/// 从 LineBuf 提取 [start, end) 字节并解码 UTF-8（非法序列以空串兜底，
/// 与原 text.read_until 的宽松行为相比属防御分支，正常流不会走到）。
fn LineBuf::take(self : LineBuf, start : Int32, end : Int32) -> String {
  let units : Array[UInt32] = []
  for i in start..<end {
    units.push(self.data[i].to_int().reinterpret_as_uint())
  }
  match @loomdb.utf8_decode(units) {
    Some(text) => text
    None => ""
  }
}

///|
/// 读一行（到 '\n' 为止，不含换行符）。返回 None = EOF 且无残留。
/// EOF 前的残行（无换行尾行）作为最后一行返回。
async fn LineBuf::read_line(self : LineBuf) -> String? {
  while true {
    let mut idx = -1
    let n = self.data.length()
    let mut i = self.pos
    while i < n {
      if self.data[i] == b'\n' {
        idx = i
        break
      }
      i = i + 1
    }
    if idx >= 0 {
      let line = self.take(self.pos, idx)
      self.pos = idx + 1
      self.compact()
      return Some(line)
    }
    match @stdio.stdin.read() {
      Some(chunk) =>
        for k in 0..<chunk.length() {
          self.data.push(chunk[k])
        }
      None => {
        // EOF：残行（无换行）作为最后一行
        if self.pos < self.data.length() {
          let line = self.take(self.pos, self.data.length())
          self.pos = self.data.length()
          self.compact()
          return Some(line)
        }
        return None
      }
    }
  } nobreak {
    // 条件恒真，此分支不可达
    abort("unreachable")
  }
}

///|
/// 从 stdin 读取一段数据（events JSONL 或 otherData 快照），直到独立一行
/// "__END__"。只剥离行尾换行，保留行内容（otherData 的字段值可能含首尾空格）。
async fn read_events_from_stdin(buf : LineBuf) -> String {
  let lines : Array[String] = []
  while true {
    let maybe_line = buf.read_line()
    match maybe_line {
      Some(line) => {
        let body = line.trim_end(chars="\r\n").to_owned()
        if body == "__END__" {
          break
        }
        lines.push(body)
      }
      None => break
    }
  }
  lines.join("\n")
}

///|
/// 解析 payload JSON：data / otherData 为 "@@stdin" 时按发送顺序从 stdin 拉取
/// 对应数据段并替换。约定 data 段在前、otherData 段在后（与 SDK 写入顺序一致）。
async fn resolve_payload(input : @json.Json, buf : LineBuf) -> @json.Json {
  let data = field_string(input, "data")
  let other_data = field_string(input, "otherData")
  let data_via_stdin = data == DATA_VIA_STDIN
  let other_via_stdin = other_data == DATA_VIA_STDIN
  if !data_via_stdin && !other_via_stdin {
    return input
  }
  let resolved_data = if data_via_stdin {
    read_events_from_stdin(buf)
  } else {
    data
  }
  let resolved_other = if other_via_stdin {
    read_events_from_stdin(buf)
  } else {
    other_data
  }
  // 重建 JSON：把 data / otherData 字段换成真实数据
  let map : Map[String, @json.Json] = Map([])
  match input {
    Object(fields) =>
      for (k, v) in fields {
        let replaced = if k == "data" && data_via_stdin {
          jstr(resolved_data)
        } else if k == "otherData" && other_via_stdin {
          jstr(resolved_other)
        } else {
          v
        }
        map.set(k, replaced)
      }
    _ => ()
  }
  @json.Json::object(map)
}

///|
/// F5 响应压缩：请求声明 "enc":"gzip" 时，白名单大文本字段压缩为
/// "GZ:" + base64(zlib(utf8(原文)))（自描述前缀，宿主逐字段检测还原；
/// 小字段/压缩无收益由 zlib_compress_text_if_worth 内部回退原文）。
/// 无协商 → 原样返回（旧客户端零改动自动降级）。错误响应不压缩。
fn compress_response_fields(
  input : @json.Json,
  value : @json.Json,
) -> @json.Json {
  if field_string(input, "enc") != "gzip" {
    return value
  }
  match value {
    Object(fields) => {
      let map : Map[String, @json.Json] = Map([])
      let mut changed = false
      for (key, v) in fields {
        if response_compressible_field(key) {
          match v {
            String(text) =>
              match @loomdb.zlib_compress_text_if_worth(text) {
                Some(encoded) => {
                  map.set(key, jstr("GZ:" + encoded))
                  changed = true
                }
                None => map.set(key, v)
              }
            _ => map.set(key, v)
          }
        } else {
          map.set(key, v)
        }
      }
      if changed {
        map.set("enc", jstr("gzip"))
      }
      @json.Json::object(map)
    }
    _ => value
  }
}

///|
/// 压缩白名单：响应方向的大文本字段（events/appendedEvents/snapshot/
/// audit——grep 全部 export_* 响应构造点确认）；stateHash 等小字段不压
fn response_compressible_field(key : String) -> Bool {
  key == "events" ||
  key == "appendedEvents" ||
  key == "snapshot" ||
  key == "audit"
}

///|
/// 构造成功响应，统一带 ok + cacheHit 字段，其余字段由调用方追加。
fn ok_response(
  cache_hit : Bool,
  extra : Array[(String, @json.Json)],
) -> @json.Json {
  let pairs : Array[(String, @json.Json)] = [
    ("ok", jbool(true)),
    ("cacheHit", jbool(cache_hit)),
  ]
  // 手动追加 extra 到 pairs（Array.concat 不存在）
  let map : Map[String, @json.Json] = Map([])
  for (k, v) in pairs {
    map.set(k, v)
  }
  for (k, v) in extra {
    map.set(k, v)
  }
  @json.Json::object(map)
}

///|
fn jstr(value : String) -> @json.Json {
  @json.Json::string(value)
}

///|
fn jbool(value : Bool) -> @json.Json {
  @json.Json::boolean(value)
}

///|
fn jnum(value : Int32) -> @json.Json {
  @json.Json::number(value.to_double())
}

///|
fn jobj(pairs : Array[(String, @json.Json)]) -> @json.Json {
  let map : Map[String, @json.Json] = Map([])
  for pair in pairs {
    map.set(pair.0, pair.1)
  }
  @json.Json::object(map)
}

///|
fn jarr(items : Array[@json.Json]) -> @json.Json {
  @json.Json::array(items)
}

///|
fn jopt(value : String?) -> @json.Json {
  match value {
    Some(text) => jstr(text)
    None => @json.Json::null()
  }
}

///|
fn field_string(input : @json.Json, key : String) -> String {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
}

///|
fn field_bool(input : @json.Json, key : String) -> Bool {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(True) => true
        Some(False) => false
        _ => false
      }
    _ => false
  }
}

///|
fn field_int(input : @json.Json, key : String) -> Int32 {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Number(number, ..)) => number.to_int()
        _ => 0
      }
    _ => 0
  }
}

///|
/// C5：可选整数字段（缺省语义——区分「未提供」与 0）
fn field_optional_int(input : @json.Json, key : String) -> Int32? {
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Number(number, ..)) => Some(number.to_int())
        _ => None
      }
    _ => None
  }
}

///|
/// C5：浮点数组字段（向量 query 分量）
fn field_doubles(input : @json.Json, key : String) -> Array[Double] {
  let result : Array[Double] = []
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Array(items)) =>
          for item in items {
            match item {
              Number(number, ..) => result.push(number)
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  result
}

///|
fn field_strings(input : @json.Json, key : String) -> Array[String] {
  let result : Array[String] = []
  match input {
    Object(map) =>
      match map.get(key) {
        Some(Array(items)) =>
          for item in items {
            match item {
              String(text) => result.push(text)
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  result
}

///|
fn field_optional(input : @json.Json, key : String) -> String? {
  let value = field_string(input, key)
  if value.is_blank() {
    None
  } else {
    Some(value)
  }
}

///|
/// C7：取任意 JSON 字段原样（嵌套结构透传）。
fn field_json_opt(input : @json.Json, key : String) -> @json.Json? {
  match input {
    Object(map) => map.get(key)
    _ => None
  }
}

///|
/// C7：解析布尔表达式 JSON → BoolExpr。形态：
///   {"op":"all"}
///   {"op":"text", "value":"alpha"}
///   {"op":"kind", "value":"fact"}
///   {"op":"field", "field":"status", "value":"pass"}
///   {"op":"and", "children":[...]}
///   {"op":"or", "children":[...]}
///   {"op":"not", "child":{...}}
/// 非法/缺字段 → None（退化为无布尔过滤，不阻断查询）。
fn parse_bool_expr(json : @json.Json?) -> @loomdb.BoolExpr? {
  match json {
    Some(root) => parse_bool_node(root)
    None => None
  }
}

///|
fn parse_bool_node(node : @json.Json) -> @loomdb.BoolExpr? {
  let op = field_string(node, "op")
  match op {
    "all" => Some(@loomdb.BoolExpr::All)
    "text" => {
      let value = field_string(node, "value")
      if value.is_blank() {
        None
      } else {
        Some(@loomdb.BoolExpr::SearchText(value))
      }
    }
    "kind" => {
      let value = field_string(node, "value")
      if value.is_blank() {
        None
      } else {
        Some(@loomdb.BoolExpr::Kind(value))
      }
    }
    "field" => {
      let field = field_string(node, "field")
      let value = field_string(node, "value")
      if field.is_blank() || value.is_blank() {
        None
      } else {
        Some(@loomdb.BoolExpr::FieldEq(field, value))
      }
    }
    "and" => {
      let children_json = field_json_opt(node, "children")
      match children_json {
        Some(Array(items)) => {
          let children : Array[@loomdb.BoolExpr] = []
          for item in items {
            match parse_bool_node(item) {
              Some(expr) => children.push(expr)
              None => ()
            }
          }
          Some(@loomdb.BoolExpr::And(children))
        }
        _ => None
      }
    }
    "or" => {
      let children_json = field_json_opt(node, "children")
      match children_json {
        Some(Array(items)) => {
          let children : Array[@loomdb.BoolExpr] = []
          for item in items {
            match parse_bool_node(item) {
              Some(expr) => children.push(expr)
              None => ()
            }
          }
          Some(@loomdb.BoolExpr::Or(children))
        }
        _ => None
      }
    }
    "not" => {
      let child_json = field_json_opt(node, "child")
      match child_json {
        Some(child) =>
          match parse_bool_node(child) {
            Some(expr) => Some(@loomdb.BoolExpr::Not(expr))
            None => None
          }
        None => None
      }
    }
    _ => None
  }
}

///|
/// H2：把 JSON 数组 `[{"agent":"a","clock":1},...]` 解析为 Array[VersionEntry]。
fn parse_version_vector_json(value : @json.Json) -> Array[@loomdb.VersionEntry] {
  let entries : Array[@loomdb.VersionEntry] = []
  match value {
    Array(items) =>
      for item in items {
        let agent = version_entry_agent(item)
        let clock = version_entry_clock(item)
        if !agent.is_blank() {
          entries.push({ agent, clock, })
        }
      }
    _ => ()
  }
  entries
}

///|
fn version_entry_agent(item : @json.Json) -> String {
  match item {
    Object(kv) =>
      match kv.get("agent") {
        Some(@json.Json::String(s)) => s
        _ => ""
      }
    _ => ""
  }
}

///|
fn version_entry_clock(item : @json.Json) -> Int32 {
  match item {
    Object(kv) =>
      match kv.get("clock") {
        Some(@json.Json::Number(n, ..)) => n.to_int()
        _ => 0
      }
    _ => 0
  }
}

///|
fn error_json(code : String) -> String {
  jobj([("ok", jbool(false)), ("code", jstr(code))]).stringify()
}

// ──────────────────────────────────────────────────────────────
// BoxCache: 按 task_id 缓存 Box，跨 op 调用复用。
//
// 设计：
//   - 读路径（context / timeline / state_hash）命中缓存直接返回内存 Box → 零 rebuild
//   - 写路径（apply / merge）在同一 Box 对象上调用，内存状态直接更新 → 下次读不需要 rebuild
//   - 外部强制刷新：payload 带 reload=true 时从 data 重建并覆盖缓存
// ──────────────────────────────────────────────────────────────

///|
pub struct BoxCache {
  boxes : Map[String, @loomdb.Box]
  // P2-1 LRU/TTL：taskId → 最后访问时钟（@async.now() 毫秒）
  touched : Map[String, Int64]
  // 容量上限（env LOOMBOX_CACHE_CAPACITY，默认 64）与 TTL 租约毫秒
  // （env LOOMBOX_CACHE_TTL_MS，默认 600000=10 分钟）
  capacity : Int32
  ttl_ms : Int64
}

///|
/// env 整数读取（缺失/非法回默认值）；手写 Int64 解析避免引入 strconv
fn env_int(name : String, default_value : Int64) -> Int64 {
  match @env.get_env_var(name) {
    Some(value) => {
      let trimmed = value.trim()
      if trimmed.is_empty() {
        return default_value
      }
      let mut result : Int64 = 0
      let mut negative = false
      let mut index = 0
      let chars = Array::from_iter(trimmed.iter())
      if chars[0] == '-' {
        negative = true
        index = 1
      }
      while index < chars.length() {
        let code = chars[index].to_int()
        if code < 48 || code > 57 {
          return default_value
        }
        result = result * 10L + (code - 48).to_int64()
        index = index + 1
      }
      if negative {
        -result
      } else {
        result
      }
    }
    None => default_value
  }
}

///|
pub fn BoxCache::new() -> BoxCache {
  {
    boxes: Map([]),
    touched: Map([]),
    capacity: env_int("LOOMBOX_CACHE_CAPACITY", 64).to_int(),
    ttl_ms: env_int("LOOMBOX_CACHE_TTL_MS", 600000),
  }
}

///|

///|
/// C3 range 子句 JSON 解析：[{field, op, value}]，缺省/空数组 → None。
/// op 合法性由内核 query 入口校验（非法 → InvalidQuery）。
fn parse_range_clauses(input : @json.Json) -> Array[@loomdb.RangeClause]? {
  match input {
    Object(map) =>
      match map.get("range") {
        Some(Array(items)) => {
          let clauses : Array[@loomdb.RangeClause] = []
          for item in items {
            match item {
              Object(fields) => {
                let field = match fields.get("field") {
                  Some(String(text)) => text
                  _ => ""
                }
                let op = match fields.get("op") {
                  Some(String(text)) => text
                  _ => ""
                }
                let value = match fields.get("value") {
                  Some(String(text)) => text
                  _ => ""
                }
                clauses.push({ field, op, value, })
              }
              _ => ()
            }
          }
          if clauses.is_empty() {
            None
          } else {
            Some(clauses)
          }
        }
        _ => None
      }
    _ => None
  }
}

///|
fn query_across_op(
  cache : BoxCache,
  input : @json.Json,
) -> Result[@json.Json, @loomdb.LoomError] {
  let agent_id = field_string(input, "agentId")
  // P1-b 跨盒查询：filter/limit/cursor 下推到各盒（各自 top-limit），
  // 合并按 task/position/kind/id 排序后全局截断。
  // 数据段协议限制：stdin 只有 data/otherData 两段 → 支持前两个盒
  // （taskIds[0]←data、taskIds[1]←otherData），更多盒由调用方分批。
  let task_ids : Array[String] = match input {
    @json.Json::Object(fields) =>
      match fields.get("taskIds") {
        Some(@json.Json::Array(items)) => {
          let ids : Array[String] = []
          for item in items {
            match item {
              @json.Json::String(value) => ids.push(value)
              _ => ()
            }
          }
          ids
        }
        _ => []
      }
    _ => []
  }
  if task_ids.is_empty() {
    return Err(TaskNotFound)
  }
  let kind = field_optional(input, "kind")
  let field = field_optional(input, "field")
  let value = field_optional(input, "value")
  let raw_limit = field_int(input, "limit")
  let limit : Int32? = if raw_limit > 0 { Some(raw_limit) } else { None }
  let cursor = field_optional(input, "cursor")
  let merged : Array[@loomdb.SearchHit] = []
  let data_primary = field_string(input, "data")
  let data_secondary = field_string(input, "otherData")
  for task_index in 0..<task_ids.length() {
    let task_id = task_ids[task_index]
    let data = if task_index == 0 {
      data_primary
    } else if task_index == 1 {
      data_secondary
    } else {
      "" // 三盒以上需协议多段扩展，当前分批查询
    }
    // P2-14：走 BoxCache（cache-hit 盒直用——SDK cache 标记省略 data="" 的
    // 空盒退化修复；data 非空=调用方声明权威盘面 → load_box 重载 fresh）
    let reload_flag = field_bool(input, "reload")
    // query_across 消费 search_index / inverted_index → 需预热派生索引。
    let box = match
      cache.get_or_load(task_id, agent_id, data, reload_flag, true) {
      Ok(pair) => pair.0
      Err(error) => return Err(error)
    }
    let task_cursor : String? = match cursor {
      Some(value) =>
        match value.find(":") {
          Some(index) => {
            let owner = value[index + 1:].to_owned()
            if owner == task_id {
              Some(value)
            } else {
              None
            }
          }
          None => Some(value)
        }
      None => None
    }
    let options : @loomdb.QueryOptions = {
      kind,
      field,
      value,
      limit,
      cursor: task_cursor,
      // C3：范围/比较算子透传（[{field, op, value}]）。
      range: parse_range_clauses(input),
      // C7：布尔组合透传（{"op":"and"/"or"/"not"/"text"/"kind"/"field"/"all",...}）。
      bool_expr: parse_bool_expr(field_json_opt(input, "expr")),
    }
    match box.query(options) {
      Ok(found) =>
        for hit in found {
          merged.push(hit)
        }
      Err(error) => return Err(error)
    }
  }
  merged.sort_by(fn(a, b) {
    let by_task = a.task_id.compare(b.task_id)
    if by_task != 0 {
      by_task
    } else {
      let by_position = a.position.compare(b.position)
      if by_position != 0 {
        by_position
      } else {
        let by_kind = a.kind.compare(b.kind)
        if by_kind != 0 {
          by_kind
        } else {
          a.id.compare(b.id)
        }
      }
    }
  })
  let result_json : Array[@json.Json] = []
  let mut taken = 0
  for hit in merged {
    if raw_limit > 0 && taken >= raw_limit {
      break
    }
    let hit_fields : Map[String, @json.Json] = Map([])
    for kv in hit.fields {
      hit_fields.set(kv.0, jstr(kv.1))
    }
    let hit_obj : Map[String, @json.Json] = Map([])
    hit_obj.set("kind", jstr(hit.kind))
    hit_obj.set("id", jstr(hit.id))
    hit_obj.set("text", jstr(hit.text))
    hit_obj.set("taskId", jstr(hit.task_id))
    hit_obj.set("eventId", jstr(hit.event_id))
    hit_obj.set("position", jnum(hit.position))
    hit_obj.set("fields", @json.Json::object(hit_fields))
    result_json.push(@json.Json::object(hit_obj))
    taken = taken + 1
  }
  // 分页：下轮 cursor 由调用方取末尾 hit 构造 position:taskId
  Ok(
    ok_response(false, [
      ("hits", @json.Json::array(result_json)),
      ("returned", jnum(taken)),
    ]),
  )
}

///|

///|
fn load_box(
  task_id : String,
  agent_id : String,
  data : String,
  warm : Bool,
) -> Result[@loomdb.Box, @loomdb.LoomError] {
  if !data.is_blank() {
    // 完整快照（LOOMDB1，含 base 段）优先按快照恢复，避免 compact 后丢 base；
    // 兼容旧的事件 JSONL。
    if data.has_prefix("LOOMDB1") {
      // P0-d v4 组合段：LOOMDB1 快照行（event| 管道格式）+ JSONL delta 行
      // （{ 开头，SDK 从 events.jsonl 过滤 clock > 快照时钟的行）。按行首
      // 切分后快照段 import、delta 段增量 apply，免全量 JSONL 解析。
      let snapshot_lines : Array[String] = []
      let delta_lines : Array[String] = []
      let mut saw_delta = false
      for line in data.split("\n") {
        let owned = line.to_owned()
        if owned.is_blank() {
          continue
        }
        if !saw_delta && owned.has_prefix("{") {
          saw_delta = true
        }
        if saw_delta {
          delta_lines.push(owned)
        } else {
          snapshot_lines.push(owned)
        }
      }
      if !saw_delta {
        return @loomdb.import_box(data, agent_id, warm~)
      }
      let box = match
        @loomdb.import_box(snapshot_lines.join("\n"), agent_id, warm~) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let delta_events = match
        @loomdb.decode_events_jsonl(delta_lines.join("\n")) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      // P1 修正：delta 契约「clock > 快照基线」在「同 clock 不同 author」
      // 并发事件下不成立（executor#2 与 planner#2 同 clock=2 曾被跳过）——
      // 改为直接 push + apply_one_event + rebuild 兜底（派生一致），严格
      // 校验保留（静默跳过仍拒绝）。
      let applied = box.apply_delta_events(delta_events)
      // 严格校验：delta 事件全部被应用（静默跳过=状态不一致，拒绝加载）。
      if applied != delta_events.length() {
        return Err(@loomdb.InvalidEvent)
      }
      return Ok(box)
    }
    return @loomdb.import_events_jsonl(data, task_id, agent_id~)
  }
  @loomdb.create_box(task_id, agent_id~)
}

///|
/// merge 专用加载：other 侧只需事件与元信息，跳过完整 import 的派生状态重建。
fn load_box_for_merge(
  task_id : String,
  agent_id : String,
  data : String,
) -> Result[@loomdb.Box, @loomdb.LoomError] {
  if !data.is_blank() {
    if data.has_prefix("LOOMDB1") {
      // P0-d v4 组合段：快照行 + JSONL delta 行（{ 开头）。other 侧
      // lazy import（rebuild=false），delta 事件直接并入 events——
      // merge_events 会按 id 去重，无需派生状态。
      let snapshot_lines : Array[String] = []
      let delta_lines : Array[String] = []
      let mut saw_delta = false
      for line in data.split("\n") {
        let owned = line.to_owned()
        if owned.is_blank() {
          continue
        }
        if !saw_delta && owned.has_prefix("{") {
          saw_delta = true
        }
        if saw_delta {
          delta_lines.push(owned)
        } else {
          snapshot_lines.push(owned)
        }
      }
      if !saw_delta {
        return @loomdb.import_box(data, agent_id, rebuild=false)
      }
      let box = match
        @loomdb.import_box(snapshot_lines.join("\n"), agent_id, rebuild=false) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let delta_events = match
        @loomdb.decode_events_jsonl(delta_lines.join("\n")) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      for event in delta_events {
        box.events.push(event)
      }
      return Ok(box)
    }
    return @loomdb.import_events_jsonl(data, task_id, agent_id~)
  }
  @loomdb.create_box(task_id, agent_id~)
}

///|

///|
/// P2-1 惰性逐出：TTL 过期（租约）与容量超限（LRU 淘汰最久未访问）。
/// 多盒长驻不再泄漏；被逐出的盒下次 cache miss（cacheHit=false），
/// SDK 侧按 cacheHit 判定是否省略 data（配套修复见三端 _update_cache_state）。
fn BoxCache::evict_stale(self : BoxCache) -> Unit {
  let now_ms = @async.now()
  // 1) TTL 租约过期逐出
  let expired : Array[String] = []
  for kv in self.touched {
    if now_ms - kv.1 > self.ttl_ms {
      expired.push(kv.0)
    }
  }
  for task_id in expired {
    self.boxes.remove(task_id)
    self.touched.remove(task_id)
  }
  // 2) 容量超限 LRU 逐出（淘汰 touched 最小 = 最久未访问）
  while self.boxes.length() > self.capacity {
    let mut oldest : String? = None
    let mut oldest_touch : Int64 = 0
    for kv in self.touched {
      match oldest {
        Some(_) =>
          if kv.1 < oldest_touch {
            oldest = Some(kv.0)
            oldest_touch = kv.1
          }
        None => {
          oldest = Some(kv.0)
          oldest_touch = kv.1
        }
      }
    }
    match oldest {
      Some(task_id) => {
        self.boxes.remove(task_id)
        self.touched.remove(task_id)
      }
      None => break
    }
  }
}

///|
pub fn BoxCache::get_or_load(
  self : BoxCache,
  task_id : String,
  agent_id : String,
  data : String,
  reload : Bool,
  warm : Bool,
) -> Result[(@loomdb.Box, Bool), @loomdb.LoomError] {
  self.evict_stale()
  // P2-14 尝试过的「data 非空 → reload」隐式 fresh 通道已撤回：batch_apply
  // 场景（create 后 _cache_tasks 被 discard）每批 data 非空 → 每批 load_box
  // 全量重载 → O(n²) 回归 25×（perf gate 实证 8.81s vs 基线 350ms）。
  // fresh 自愈由 mtime 检测 → invalidate → reload=true 的显式通道覆盖
  // （P3 冻结修复语义不变）。
  if !reload {
    match self.boxes.get(task_id) {
      Some(box) => {
        // P2-1 访问即续约（LRU 依据刷新）
        self.touched.set(task_id, @async.now())
        return Ok((box, true))
      }
      None => ()
    }
  }
  // cache miss（或 reload）→ 走 load_box：data 非 blank → import；data 空 → create_box
  let box = match load_box(task_id, agent_id, data, warm) {
    Ok(b) => b
    Err(err) => return Err(err)
  }
  self.boxes.set(task_id, box)
  self.touched.set(task_id, @async.now())
  Ok((box, false))
}

///|
pub fn BoxCache::set(
  self : BoxCache,
  task_id : String,
  box : @loomdb.Box,
) -> Unit {
  self.boxes.set(task_id, box)
  self.touched.set(task_id, @async.now())
}

///|
fn apply_ops(
  box : @loomdb.Box,
  task_id : String,
  ops : @json.Json,
) -> Result[Unit, @loomdb.LoomError] {
  let items = match ops {
    Array(value) => value
    _ => []
  }
  for item in items {
    let op = field_string(item, "op")
    if op == "set_task" {
      match
        box.set_task(
          task_id,
          field_string(item, "field"),
          field_string(item, "value"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "put_fact" {
      let source = field_optional(item, "source")
      match
        box.put_fact(
          field_string(item, "subject"),
          field_string(item, "predicate"),
          field_string(item, "object"),
          source?,
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "retract_fact" {
      match
        box.retract_fact(
          field_string(item, "subject"),
          field_string(item, "predicate"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_observation" {
      match
        box.add_observation(
          field_string(item, "tool"),
          field_string(item, "status"),
          field_string(item, "summary"),
          output_ref=field_string(item, "outputRef"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_decision" {
      let supersedes = field_optional(item, "supersedes")
      match
        box.add_decision(
          field_string(item, "question"),
          field_string(item, "choice"),
          field_string(item, "rationale"),
          supersedes?,
          depends_on=field_strings(item, "dependsOn"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "add_artifact" {
      match
        box.add_artifact(
          field_string(item, "name"),
          field_string(item, "uri"),
          field_string(item, "contentHash"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_policy" {
      match
        box.set_policy(
          field_string(item, "key"),
          field_string(item, "value"),
          field_bool(item, "enabled"),
          scope=if field_string(item, "scope").is_blank() {
            "box"
          } else {
            field_string(item, "scope")
          },
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_permission" {
      match
        box.set_permission(
          field_string(item, "agent"),
          field_string(item, "access"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_sensitive" {
      match
        box.set_sensitive(
          field_string(item, "field"),
          field_bool(item, "sensitive"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_field_visibility" {
      match
        box.set_field_visibility(
          field_string(item, "field"),
          field_string(item, "agent"),
          field_bool(item, "visible"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "retract_observation" {
      match box.retract_observation(field_string(item, "observationId")) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "retract_artifact" {
      match box.retract_artifact(field_string(item, "artifactId")) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "retract_decision" {
      match box.retract_decision(field_string(item, "decisionId")) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "clear_task_field" {
      match box.clear_task_field(task_id, field_string(item, "field")) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "increment" {
      let amount = field_int(item, "amount")
      let result = if amount > 0 {
        box.increment(field_string(item, "counter"), amount~)
      } else {
        box.increment(field_string(item, "counter"))
      }
      match result {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else if op == "set_vector" {
      // P2-13 对称补全：apply 批量 items 支持向量写（事件 append；内核
      // VectorSet 分支随写失效 IVF 索引缓存）。components 走 field_doubles
      //（JSON 数字数组）。
      match
        box.set_vector(
          field_string(item, "vectorId"),
          field_doubles(item, "components"),
        ) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    } else {
      return Err(@loomdb.InvalidEvent)
    }
  }
  Ok(())
}

///|
fn fact_json(fact : @loomdb.FactView) -> @json.Json {
  jobj([
    ("subject", jstr(fact.subject)),
    ("predicate", jstr(fact.predicate)),
    ("object", jstr(fact.object)),
    ("eventId", jstr(fact.event_id)),
    ("source", jopt(fact.source)),
    ("confidence", jopt(fact.confidence_display)),
  ])
}

///|
fn decision_json(decision : @loomdb.DecisionView) -> @json.Json {
  let dependencies = decision.depends_on.map(fn(value) { jstr(value) })
  jobj([
    ("id", jstr(decision.id)),
    ("question", jstr(decision.question)),
    ("choice", jstr(decision.choice)),
    ("rationale", jstr(decision.rationale)),
    ("supersedes", jopt(decision.supersedes)),
    ("supersededBy", jopt(decision.superseded_by)),
    ("dependsOn", jarr(dependencies)),
  ])
}

///|
fn observation_json(observation : @loomdb.ObservationView) -> @json.Json {
  jobj([
    ("id", jstr(observation.id)),
    ("tool", jstr(observation.tool)),
    ("status", jstr(observation.status)),
    ("summary", jstr(observation.summary)),
    ("taskId", jstr(observation.task_id)),
    ("outputRef", jopt(observation.output_ref)),
  ])
}

///|
fn artifact_json(artifact : @loomdb.ArtifactView) -> @json.Json {
  jobj([
    ("id", jstr(artifact.id)),
    ("name", jstr(artifact.name)),
    ("uri", jstr(artifact.uri)),
    ("contentHash", jstr(artifact.content_hash)),
  ])
}

///|
fn policy_json(policy : @loomdb.PolicyView) -> @json.Json {
  jobj([
    ("scope", jstr(policy.scope)),
    ("key", jstr(policy.key)),
    ("value", jstr(policy.value)),
    ("enabled", jbool(policy.enabled)),
  ])
}

///|
fn field_json(field : @loomdb.FieldView) -> @json.Json {
  jobj([
    ("field", jstr(field.field)),
    ("value", jstr(field.value)),
    ("eventId", jstr(field.event_id)),
  ])
}

///|
fn context_json(pack : @loomdb.ContextPack) -> @json.Json {
  jobj([
    ("taskId", jstr(pack.task_id)),
    ("agentId", jstr(pack.agent_id)),
    ("asOf", jstr(pack.as_of)),
    ("sort", jstr(pack.sort)),
    ("template", jopt(pack.template)),
    ("status", jstr(pack.status)),
    ("owner", jopt(pack.owner)),
    ("priority", jopt(pack.priority)),
    (
      "slots",
      jarr(
        pack.slots.map(fn(slot) {
          jobj([("kind", jstr(slot.kind)), ("name", jstr(slot.name))])
        }),
      ),
    ),
    ("fields", jarr(pack.fields.map(field_json))),
    ("facts", jarr(pack.facts.map(fact_json))),
    (
      "currentDecision",
      match pack.current_decision {
        Some(decision) => decision_json(decision)
        None => @json.Json::null()
      },
    ),
    ("decisions", jarr(pack.decisions.map(decision_json))),
    ("observations", jarr(pack.observations.map(observation_json))),
    ("artifacts", jarr(pack.artifacts.map(artifact_json))),
    ("policies", jarr(pack.policies.map(policy_json))),
    ("blockedReasons", jarr(pack.blocked_reasons.map(jstr))),
  ])
}

///|
fn action_json(action : @loomdb.Action) -> @json.Json {
  jobj([
    ("id", jstr(action.id)),
    ("description", jstr(action.description)),
    ("reason", jstr(action.reason)),
    ("assignee", jopt(action.assignee)),
    ("key", jstr(action.key)),
    ("priority", jstr(action.priority)),
    ("status", jstr(action.status)),
    ("dependsOn", jarr(action.depends_on.map(jstr))),
    ("requiresApproval", jbool(action.requires_approval)),
    ("retryPlan", jarr(action.retry_plan.map(jstr))),
    // I5：行动增强字段（旁路归约态，None = 未设置）
    ("completion", jopt_double(action.completion)),
    ("milestone", jopt(action.milestone)),
    ("dueAt", jopt(action.due_at)),
  ])
}

///|
fn chain_json(chain : Array[@loomdb.ExplanationStep]) -> @json.Json {
  jarr(
    chain.map(fn(step) {
      jobj([
        ("kind", jstr(step.kind)),
        ("id", jstr(step.id)),
        ("text", jstr(step.text)),
        ("rationale", jopt(step.rationale)),
      ])
    }),
  )
}

///|
fn explanation_json(explanation : @loomdb.Explanation) -> @json.Json {
  jobj([
    ("taskId", jstr(explanation.task_id)),
    ("field", jstr(explanation.field)),
    ("value", jopt(explanation.value)),
    ("chain", chain_json(explanation.chain)),
  ])
}

///|
fn jopt_double(value : Double?) -> @json.Json {
  match value {
    Some(number) => @json.Json::number(number)
    None => @json.Json::null()
  }
}

///|
fn fact_explanation_json(explanation : @loomdb.FactExplanation) -> @json.Json {
  jobj([
    ("kind", jstr("fact")),
    ("subject", jstr(explanation.subject)),
    ("predicate", jstr(explanation.predicate)),
    ("object", jstr(explanation.object)),
    ("source", jopt(explanation.source)),
    ("eventId", jstr(explanation.event_id)),
    ("validFrom", jopt(explanation.valid_from)),
    ("validTo", jopt(explanation.valid_to)),
    ("confidence", jopt_double(explanation.confidence)),
    ("retracted", jbool(explanation.retracted)),
  ])
}

///|
fn health_json(report : @loomdb.HealthReport) -> @json.Json {
  jobj([
    ("contradictions", jnum(report.contradictions)),
    ("staleDecisions", jnum(report.stale_decisions)),
    ("unlinkedObservations", jnum(report.unlinked_observations)),
  ])
}

///|
fn timeline_json(entry : @loomdb.TimelineEntry) -> @json.Json {
  jobj([
    ("position", jnum(entry.position)),
    ("eventId", jstr(entry.event_id)),
    ("clock", jnum(entry.clock)),
    ("author", jstr(entry.author)),
    ("kind", jstr(entry.kind)),
    ("summary", jstr(entry.summary)),
  ])
}

///|
fn edge_json(edge : @loomdb.CausalEdge) -> @json.Json {
  jobj([
    ("from", jstr(edge.from)),
    ("to", jstr(edge.to)),
    ("relation", jstr(edge.relation)),
  ])
}

///|
fn run(
  cache : BoxCache,
  input : @json.Json,
) -> Result[@json.Json, @loomdb.LoomError] {
  let op = field_string(input, "op")
  // 加密工具 op（encryptBox）：不触碰 box/BoxCache，在加载 box 之前分发。
  if op == "derive_key" ||
    op == "encrypt_text" ||
    op == "decrypt_text" ||
    op == "encrypt_lines" ||
    op == "decrypt_lines" {
    return crypto_op(op, input)
  }
  // P1-b query_across：跨盒查询（无单一 taskId），在加载 box 之前分发。
  if op == "query_across" {
    return query_across_op(cache, input)
  }
  // 内核 profiler：读累计埋点报告（LOOMBOX_PROFILE=1 时 bridge 进程才有
  // 数据，否则各阶段表为空）。不触碰 box/BoxCache，在加载 box 之前分发；
  // reset=true 时读后清零累计表（跨场景隔离）。
  if op == "profile" {
    // P2-5 协议级开关：enable=true 先开埋点（跨 target 一致——不依赖宿主
    // env 能力，js/wasm 产物同 op 可开；gate 状态随进程生命周期）。
    if field_bool(input, "enable") {
      @loomdb.profile_set_enabled(true)
    }
    let report = @loomdb.profile_report_json()
    if field_bool(input, "reset") {
      @loomdb.profile_reset()
    }
    return Ok(ok_response(false, [("profile", jstr(report))]))
  }
  let task_id = field_string(input, "taskId")
  let agent_id = field_string(input, "agentId")
  let data = field_string(input, "data")
  let reload = field_bool(input, "reload")
  // 只依赖 canonical 的读 op 不消费任何读索引（search_index / inverted_index
  // / fact_range_index）——为它们预热派生索引是纯开销（10k 盒 index.warm
  // 54ms + index.build 20ms，实测占 state_hash 单元 CPU 约 1/3）。
  // 其余 op 维持既有预热语义（C10 冷启动首查抖动消除）。
  let warm = !(op == "state_hash" || op == "equivalence_hash")
  let (box, cache_hit) = match
    cache.get_or_load(task_id, agent_id, data, reload, warm) {
    Ok((b, h)) => (b, h)
    Err(error) => return Err(error)
  }
  // 统一鉴权：按“请求 agent”判定，而非缓存 box 的 agent_id。
  let is_write = op == "apply" ||
    op == "merge" ||
    op == "fork" ||
    op == "compact" ||
    op == "sync_apply" ||
    op == "restore_checkpoint"
  if op != "ping" {
    if is_write {
      if !box.can_write(agent_id) {
        return Err(@loomdb.PermissionDenied)
      }
    } else if op == "audit" {
      // 审计导出含原始值，作为特权视图要求写权限。
      if !box.can_write(agent_id) {
        return Err(@loomdb.PermissionDenied)
      }
    } else if !box.can_read(agent_id) {
      return Err(@loomdb.PermissionDenied)
    }
  }
  // 事件作者归属：写操作以“请求 agent”身份执行。若缓存盒的 agent 与请求 agent 不同，
  // 以请求 agent 重建（保留历史事件作者），使新事件 author = 请求 agent。
  let box = if is_write && box.agent_id != agent_id {
    match @loomdb.import_box(box.export_text(), agent_id) {
      Ok(rebuilt) => {
        cache.set(task_id, rebuilt)
        rebuilt
      }
      Err(_) => box
    }
  } else {
    box
  }
  if op == "apply" {
    let ops = match input {
      Object(map) =>
        match map.get("ops") {
          Some(value) => value
          None => @json.Json::array([])
        }
      _ => @json.Json::array([])
    }
    // 协议 v2：调用方声明 protocolVersion>=2 时只回传本次新增事件（appendedEvents），
    // 由 SDK 追加写本地 events.jsonl，避免每次写都全量重导 O(N²)（旧客户端仍拿全量 events）。
    let proto : Int32 = field_int(input, "protocolVersion")
    // P0-d v4：SDK 传盘上 snapshot 的时钟，bridge 按增量阈值节流 snapshot 导出
    // ——写放大从 O(N)/apply 降为 O(增量) + O(N)/SNAPSHOT_INTERVAL。
    let last_snapshot_clock : Int32 = field_int(input, "lastSnapshotClock")
    let before : Int32 = box.stored_event_count().to_int()
    // H2 乐观并发：调用方传 expectedVersionVector 时，写前校验当前向量
    // 是否仍在基线上——若基线后有别的进程抢先写，拒绝本次写（E_VERSION_CONFLICT）。
    let baseline = match input {
      Object(map) =>
        match map.get("expectedVersionVector") {
          Some(arr) => parse_version_vector_json(arr)
          None => []
        }
      _ => []
    }
    if baseline.length() > 0 && box.check_version_conflict(baseline) {
      return Err(VersionConflict)
    }
    match apply_ops(box, task_id, ops) {
      Ok(_) => ()
      Err(error) => return Err(error)
    }
    // snapshot(LOOMDB1) 与 events(JSONL) 等价的前提：无 compact 基座且无 template
    // （export_text 含 template 行而 JSONL 不含，省略会丢 template）。否则必须返回。
    let snapshot_needed : Bool = match box.template() {
      Some(_) => true
      // 协议 v3（0.3.0）：预解析快照随每次 apply 返回——SDK 保存 box.snapshot 后，
      // 后续 cache miss / reload 传 LOOMDB1 快照，import_box 直接反序列化状态，
      // 跳过 events JSONL 解析与 rebuild（「预解析缓存」，根治 verbose 解析残余）。
      // v2 及以下客户端不受影响（snapshot_needed 维持原语义）。
      // 协议 v4（P0-d）：SDK 节流——base 盒强制；无 base 盒快照时钟增量
      // ≥ SNAPSHOT_INTERVAL 才导出（0 表示 SDK 无快照/首次，必导）。
      // 落后窗口由 SDK 的组合 data（snapshot+delta）与落后回退兜底。
      None =>
        if proto >= 4 {
          box.has_base() ||
          last_snapshot_clock == 0 ||
          box.clock - last_snapshot_clock >= SNAPSHOT_INTERVAL
        } else if proto >= 3 {
          true
        } else {
          box.has_base()
        }
    }
    let extra : Array[(String, @json.Json)] = []
    // P2-4 stateHash 延迟化：写路径的 canonical+sha256 全量重算是逐条 append
    // O(n²) 的根因（profiler 实证占 bridge CPU ~68-129%，每写重算 calls=N）。
    // 无任何 SDK 消费 apply 响应里的 stateHash（Go/Rust/Python 都只在显式
    // state_hash op 读）——客户端传 omitStateHash=true 时跳过，需要指纹时
    // 显式调 state_hash op（一次 O(n) 而非每写 O(n)）。缺省 true 字段不传
    // 时仍返回，旧客户端行为不变（向后兼容）。
    if !field_bool(input, "omitStateHash") {
      extra.push(("stateHash", jstr(box.state_hash())))
    }
    if proto >= 2 {
      extra.push(("appendedEvents", jstr(box.export_events_jsonl_from(before))))
      extra.push(("eventCount", jnum(box.event_count())))
    } else {
      extra.push(("events", jstr(box.export_events_jsonl())))
    }
    if snapshot_needed {
      extra.push(("snapshot", jstr(box.export_text())))
      if proto >= 4 {
        extra.push(("snapshotClock", jnum(box.clock)))
      }
    }
    Ok(ok_response(cache_hit, extra))
  } else if op == "events" {
    Ok(
      ok_response(cache_hit, [
        ("stateHash", jstr(box.state_hash())),
        ("events", jstr(box.export_events_jsonl())),
        ("snapshot", jstr(box.export_text())),
      ]),
    )
  } else if op == "dump_search_index" {
    // P0-e 索引持久化导出：clock/count 锚 + SearchHit 数组（JSON）。
    match box.export_search_index(agent_id, task_id) {
      Ok((clock, count, hits)) => {
        let hits_json : Array[@json.Json] = []
        for hit in hits {
          let fields : Map[String, @json.Json] = Map([])
          for kv in hit.fields {
            fields.set(kv.0, jstr(kv.1))
          }
          let hit_obj : Map[String, @json.Json] = Map([])
          hit_obj.set("kind", jstr(hit.kind))
          hit_obj.set("id", jstr(hit.id))
          hit_obj.set("text", jstr(hit.text))
          hit_obj.set("taskId", jstr(hit.task_id))
          hit_obj.set("eventId", jstr(hit.event_id))
          hit_obj.set("position", jnum(hit.position))
          hit_obj.set("fields", @json.Json::object(fields))
          hits_json.push(@json.Json::object(hit_obj))
        }
        Ok(
          ok_response(cache_hit, [
            ("clock", jnum(clock)),
            ("count", jnum(count)),
            ("hits", @json.Json::array(hits_json)),
          ]),
        )
      }
      Err(error) => Err(error)
    }
  } else if op == "load_search_index" {
    // P0-e 索引持久化注入：SDK 读 box.index（已解密）后经此注入内存缓存；
    // clock/count 锚不符时 bridge 返回 E_INDEX_STALE，SDK 忽略走惰性重建。
    let hits_value = match input {
      @json.Json::Object(fields) => fields.get("hits")
      _ => None
    }
    match hits_value {
      Some(@json.Json::Array(items)) => {
        let hits : Array[@loomdb.SearchHit] = []
        let mut parse_failed = false
        for item in items {
          match item {
            @json.Json::Object(fields) =>
              match
                (
                  fields.get("kind"),
                  fields.get("id"),
                  fields.get("text"),
                  fields.get("taskId"),
                  fields.get("eventId"),
                  fields.get("position"),
                  fields.get("fields"),
                ) {
                (
                  Some(@json.Json::String(kind)),
                  Some(@json.Json::String(id)),
                  Some(@json.Json::String(text)),
                  Some(@json.Json::String(hit_task)),
                  Some(@json.Json::String(event_id)),
                  Some(@json.Json::Number(position, ..)),
                  Some(@json.Json::Object(hit_fields)),
                ) => {
                  let field_map : Map[String, String] = Map([])
                  for kv in hit_fields {
                    match kv.1 {
                      @json.Json::String(value) => field_map.set(kv.0, value)
                      _ => parse_failed = true
                    }
                  }
                  hits.push({
                    kind,
                    id,
                    text,
                    task_id: hit_task,
                    event_id,
                    position: position.to_int(),
                    fields: field_map,
                  })
                }
                _ => parse_failed = true
              }
            _ => parse_failed = true
          }
        }
        if parse_failed {
          return Err(@loomdb.InvalidEvent)
        }
        let accepted = box.import_search_index(
          field_int(input, "clock"),
          field_int(input, "count"),
          hits,
        )
        Ok(
          ok_response(cache_hit, [
            ("accepted", @json.Json::boolean(accepted)),
            ("stateHash", jstr(box.state_hash())),
          ]),
        )
      }
      _ => return Err(@loomdb.InvalidEvent)
    }
  } else if op == "seal_integrity" {
    // D4 校验全链入口：seal（ledger 固化）——verify_integrity 的对照锚。
    match box.seal_integrity() {
      Ok(_) => Ok(ok_response(cache_hit, [("sealed", jbool(true))]))
      Err(error) => Err(error)
    }
  } else if op == "verify_integrity" {
    // D4 校验入口：内核 verify_integrity 直通（大盒 100k 事件校验实测）。
    let report = box.verify_integrity()
    Ok(
      ok_response(cache_hit, [
        ("ok", jbool(report.ok)),
        ("checked", jnum(report.checked)),
        ("tamperedPosition", jnum(report.tampered_position)),
      ]),
    )
  } else if op == "verify_base" {
    // G8：base 段完整性校验——以 compact 返回的 stateHash 作锚，抓出
    // compact 进 base 的归约态被篡改（verify_events 的盲区）。
    let anchor = field_string(input, "expectedStateHash")
    let report = box.verify_base(anchor)
    let expected_text = match report.expected_hash {
      Some(value) => value
      None => ""
    }
    let actual_text = match report.actual_hash {
      Some(value) => value
      None => ""
    }
    Ok(
      ok_response(cache_hit, [
        ("ok", jbool(report.ok)),
        ("checked", jnum(report.checked)),
        ("expectedHash", jstr(expected_text)),
        ("actualHash", jstr(actual_text)),
      ]),
    )
  } else if op == "apply_retention" {
    // I9：TTL 自动归档——按盒内 retention policy 把最早事件 compact 进 base。
    match box.apply_retention() {
      Ok(None) => Ok(ok_response(cache_hit, [("archived", jnum(0))]))
      Ok(Some(report)) =>
        Ok(
          ok_response(cache_hit, [
            ("archived", jnum(report.removed)),
            ("kept", jnum(report.kept)),
            ("stateHash", jstr(report.state_hash)),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "compact" {
    // B5 量化探针入口 → D3 冷热分层落盘通道：Store::compact 直通（at 可选
    // ——全切/at 切点两形态）。响应回传 suffix events（热段 JSONL）与完整
    // 快照（base 归约态 + suffix event|），SDK 据此分层落盘（archive 前缀
    // 归档 / events.jsonl 热段 / snapshot），恢复链经 _data() 组合语义。
    let at = field_optional(input, "at")
    match box.compact(at?) {
      Ok(report) =>
        Ok(
          ok_response(cache_hit, [
            ("stateHash", jstr(report.state_hash)),
            ("removed", jnum(report.removed)),
            ("kept", jnum(report.kept)),
            ("eventCount", jnum(report.event_count)),
            ("events", jstr(box.export_events_jsonl())),
            ("snapshot", jstr(box.export_text())),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "snapshot_at" {
    // B6 量化探针入口：asOf 快照（不回传大 content，返回摘要字段——
    // content 在服务端生成、耗时公平计入）。
    let at = field_string(input, "at")
    match box.snapshot_at(at) {
      Ok(snap) =>
        Ok(
          ok_response(cache_hit, [
            ("stateHash", jstr(snap.state_hash)),
            ("position", jnum(snap.position)),
            ("eventCount", jnum(snap.event_count)),
            ("contentLen", jnum(snap.content.length().to_int())),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "state_hash" {
    // 轻量只读 op：调用方只要 stateHash 时避免导出整份 events/snapshot。
    // box.state_hash() 命中缓存后为 O(1)，无需全量序列化。
    Ok(ok_response(cache_hit, [("stateHash", jstr(box.state_hash()))]))
  } else if op == "equivalence_hash" {
    // B7 量化探针入口：跨 taskId 语义等价指纹（canonical 缓存命中后主要
    // 耗时为归一化 replace_all + utf8 编码 + sha256）。
    Ok(
      ok_response(cache_hit, [("equivalenceHash", jstr(box.equivalence_hash()))]),
    )
  } else if op == "aggregate" {
    // C8 量化探针入口：分组聚合（kind 走倒排直取，其余字段全量遍历）。
    let group_by = field_string(input, "groupBy")
    match box.aggregate(group_by) {
      Ok(groups) =>
        Ok(
          ok_response(cache_hit, [
            (
              "groups",
              jarr(
                groups.map(fn(g) {
                  jobj([("key", jstr(g.key)), ("count", jnum(g.count))])
                }),
              ),
            ),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "search_vectors" {
    // C5 量化探针入口：盒内向量检索（nprobe 缺省 = 精确暴力；提供 =
    // IVF 近似 opt-in）。score 输出走 Double.to_string（P2-13 向量段
    // 跨端一致先例）。
    let query = field_doubles(input, "query")
    let limit = field_optional_int(input, "limit")
    let nprobe = field_optional_int(input, "nprobe")
    match box.search_vectors(query, limit?, nprobe?) {
      Ok(hits) =>
        Ok(
          ok_response(cache_hit, [
            (
              "hits",
              jarr(
                hits.map(fn(h) {
                  jobj([
                    ("id", jstr(h.id)),
                    ("score", jstr(h.score.to_string())),
                  ])
                }),
              ),
            ),
          ]),
        )
      Err(error) => Err(error)
    }
  } else if op == "search" {
    // C9 探针入口 + Store::search 的 bridge 暴露：全文检索（P1-a 倒排
    // 候选 + contains 验证，命中集确定性排序）。hit 字段对齐
    // dump_search_index 的 JSON 契约（不含 fields 可省——流式/对照口径
    // 只要 id/position/eventId）。
    let text = field_string(input, "text")
    match box.search(text) {
      Ok(hits) => {
        let hits_json : Array[@json.Json] = []
        for hit in hits {
          let hit_obj : Map[String, @json.Json] = Map([])
          hit_obj.set("kind", jstr(hit.kind))
          hit_obj.set("id", jstr(hit.id))
          hit_obj.set("text", jstr(hit.text))
          hit_obj.set("eventId", jstr(hit.event_id))
          hit_obj.set("position", jnum(hit.position))
          hits_json.push(@json.Json::object(hit_obj))
        }
        Ok(ok_response(cache_hit, [("hits", @json.Json::array(hits_json))]))
      }
      Err(error) => Err(error)
    }
  } else if op == "stream_search" {
    // C9 量化探针入口：流式检索单步（cursor 缺省 = 从头；hit 的 eventId
    // 作为下一页 cursor 往返）。
    let text = field_string(input, "text")
    let cursor = field_optional(input, "cursor")
    match box.stream_search(text, cursor?) {
      Ok(Some(hit)) =>
        Ok(
          ok_response(cache_hit, [
            (
              "hit",
              jobj([
                ("id", jstr(hit.id)),
                ("position", jnum(hit.position)),
                ("eventId", jstr(hit.event_id)),
              ]),
            ),
          ]),
        )
      Ok(None) => Ok(ok_response(cache_hit, [("hit", @json.Json::null())]))
      Err(error) => Err(error)
    }
  } else if op == "context" {
    let as_of = field_optional(input, "asOf")
    let view = field_optional(input, "view")
    let sort = field_optional(input, "sort")
    match box.context(agent_id, task_id, as_of?, view?, sort?) {
      Ok(pack) => Ok(ok_response(cache_hit, [("context", context_json(pack))]))
      Err(error) => Err(error)
    }
  } else if op == "why" {
    let field = field_string(input, "field")
    match box.why_for(agent_id, task_id, field) {
      Ok(explanation) =>
        Ok(ok_response(cache_hit, [("why", explanation_json(explanation))]))
      Err(@loomdb.FieldNotFound) => {
        // README/SDK 示例使用 "subject#predicate" 问事实来由，此处回退到 why_fact。
        let parts = Array::from_iter(field.split("#"))
        if parts.length() == 2 {
          match box.why_fact(parts[0].to_owned(), parts[1].to_owned()) {
            Ok(explanation) =>
              Ok(
                ok_response(cache_hit, [
                  ("why", fact_explanation_json(explanation)),
                ]),
              )
            Err(error) => Err(error)
          }
        } else {
          Err(@loomdb.FieldNotFound)
        }
      }
      Err(error) => Err(error)
    }
  } else if op == "next" {
    match box.next(agent_id, task_id) {
      Ok(actions) =>
        Ok(
          ok_response(cache_hit, [("actions", jarr(actions.map(action_json)))]),
        )
      Err(error) => Err(error)
    }
  } else if op == "health" {
    Ok(ok_response(cache_hit, [("health", health_json(box.health()))]))
  } else if op == "timeline" {
    Ok(
      ok_response(cache_hit, [
        ("timeline", jarr(box.timeline_for(agent_id).map(timeline_json))),
      ]),
    )
  } else if op == "causal" {
    Ok(
      ok_response(cache_hit, [
        ("edges", jarr(box.causal_graph().map(edge_json))),
      ]),
    )
  } else if op == "audit" {
    Ok(ok_response(cache_hit, [("audit", jstr(box.export_audit()))]))
  } else if op == "version_vector" {
    // H2 乐观并发基线：返回盒内 agent→clock 版本向量数组。
    let entries = box.version_vector()
    let result_json : Array[@json.Json] = []
    for entry in entries {
      let obj : Map[String, @json.Json] = Map([])
      obj.set("agent", jstr(entry.agent))
      obj.set("clock", jnum(entry.clock))
      result_json.push(@json.Json::object(obj))
    }
    Ok(ok_response(cache_hit, [("vector", @json.Json::array(result_json))]))
  } else if op == "security_audit" {
    // G6：安全审计日志——筛 SecuritySet/PolicySet 渲染结构化 JSON 轨迹。
    Ok(ok_response(cache_hit, [("entries", jstr(box.security_audit()))]))
  } else if op == "merge" {
    let other_data = field_string(input, "otherData")
    let other_task_id = field_optional(input, "otherTaskId")
    let other = match
      load_box_for_merge(other_task_id.unwrap_or(task_id), agent_id, other_data) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    // B2：变异式合并——主盒驻留 cache 且派生状态已 replay，直接原地
    // merge（后缀形态零拷贝零 rebuild），merged 即 box 本体。
    match @loomdb.merge_into_box(box, other) {
      Ok(report) => {
        let merged = box
        cache.set(task_id, merged)
        // P0-d v4：merge 增量响应——appendedEvents（新增事件 O(m) encode）
        // 取代全量 events 导出（O(N)），SDK 追加写盘 O(增量)。旧客户端
        // （≤v3）回全量 events，能力探测非破坏。
        // snapshot(LOOMDB1) 与 events(JSONL) 等价的前提：无 compact 基座且无 template
        // （export_text 含 template 行而 JSONL 不含，省略会丢 template）。否则必须返回。
        let snapshot_needed : Bool = match merged.template() {
          Some(_) => true
          None => merged.has_base()
        }
        // 协议 v4：appendedEvents = report.new_events（O(m) encode）。
        let protocol_version : Int32 = field_int(input, "protocolVersion")
        let extra : Array[(String, @json.Json)] = if protocol_version >= 4 {
          let new_events_text = @loomdb.encode_events_jsonl(report.new_events)
          // P1-c 冲突可观测：merge 响应带 conflict_log 派生的冲突统计
          let conflicts_json : Array[@json.Json] = []
          for entry in report.conflicts {
            let conflict_obj : Map[String, @json.Json] = Map([])
            conflict_obj.set("kind", jstr(entry.kind))
            conflict_obj.set("key", jstr(entry.key))
            conflict_obj.set("oldValue", jstr(entry.old_value))
            conflict_obj.set("newValue", jstr(entry.new_value))
            conflict_obj.set("oldEventId", jstr(entry.old_event_id))
            conflict_obj.set("newEventId", jstr(entry.new_event_id))
            conflicts_json.push(@json.Json::object(conflict_obj))
          }
          let base = [
            ("stateHash", jstr(merged.state_hash())),
            ("appendedEvents", jstr(new_events_text)),
            ("conflicts", @json.Json::array(conflicts_json)),
            ("conflictsCount", jnum(report.conflicts.length())),
          ]
          if snapshot_needed {
            base.push(("snapshot", jstr(merged.export_text())))
            base
          } else {
            base
          }
        } else if snapshot_needed {
          [
            ("stateHash", jstr(merged.state_hash())),
            ("events", jstr(merged.export_events_jsonl())),
            ("snapshot", jstr(merged.export_text())),
          ]
        } else {
          [
            ("stateHash", jstr(merged.state_hash())),
            ("events", jstr(merged.export_events_jsonl())),
          ]
        }
        Ok(ok_response(cache_hit, extra))
      }
      Err(error) => Err(error)
    }
  } else if op == "sync_respond" {
    // E4 同步协议：按请求向量构造 delta 消息。消息以 LOOMSYNC1 文本返回
    // （encode/decode 与内核同一实现，SDK 可经任意通道传输给对端
    // sync_apply）；requestVector 为 [{agent, clock}] JSON 数组（对端
    // version_vector 导出），缺省/空数组 = 全量首同步。读操作。
    let request_vector : Array[@loomdb.VersionEntry] = match input {
      Object(map) =>
        match map.get("requestVector") {
          Some(Array(items)) =>
            items.map(fn(item) {
              let agent = match item {
                Object(fields) =>
                  match fields.get("agent") {
                    Some(String(text)) => text
                    _ => ""
                  }
                _ => ""
              }
              let clock = match item {
                Object(fields) =>
                  match fields.get("clock") {
                    Some(Number(number, ..)) => number.to_int()
                    _ => 0
                  }
                _ => 0
              }
              { agent, clock, }
            })
          _ => []
        }
      _ => []
    }
    let msg = box.sync_respond(request_vector)
    Ok(
      ok_response(cache_hit, [
        ("taskId", jstr(msg.task_id)),
        ("hash", jstr(msg.hash)),
        ("eventCount", jnum(msg.events.length())),
        (
          "vector",
          jarr(
            msg.vector.map(fn(entry) {
              jobj([("agent", jstr(entry.agent)), ("clock", jnum(entry.clock))])
            }),
          ),
        ),
        ("message", jstr(msg.encode())),
      ]),
    )
  } else if op == "sync_apply" {
    // E4 同步协议：接收端应用 LOOMSYNC1 消息——内核 sync_apply 全链校验
    // （task 匹配 + 完整性哈希 + delta/base 重叠防护 + 幂等去重）。写操作
    // （is_write 已校验 can_write）；应用后盒驻留 cache（对齐 merge 语义），
    // 响应含收敛后 stateHash 与冲突明细（P1-c 冲突可观测）。
    let message_text = field_string(input, "message")
    if message_text.is_blank() {
      return Err(@loomdb.ImportFailed)
    }
    let msg = match @loomdb.sync_message_decode(message_text) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    match box.sync_apply(msg) {
      Ok(report) => {
        cache.set(task_id, box)
        let conflicts_json : Array[@json.Json] = []
        for entry in report.conflicts {
          conflicts_json.push(
            jobj([
              ("kind", jstr(entry.kind)),
              ("key", jstr(entry.key)),
              ("oldValue", jstr(entry.old_value)),
              ("newValue", jstr(entry.new_value)),
              ("oldEventId", jstr(entry.old_event_id)),
              ("newEventId", jstr(entry.new_event_id)),
            ]),
          )
        }
        Ok(
          ok_response(cache_hit, [
            ("stateHash", jstr(box.state_hash())),
            // 协议对齐 merge v4：新增事件 O(m) encode 返回，SDK 追加写盘
            // O(增量)——同步收敛后盘面无需全量重导。
            (
              "appendedEvents",
              jstr(@loomdb.encode_events_jsonl(report.new_events)),
            ),
            ("added", jnum(report.added)),
            ("duplicates", jnum(report.duplicates)),
            ("eventCount", jnum(box.event_count())),
            ("conflicts", jarr(conflicts_json)),
          ]),
        )
      }
      Err(error) => Err(error)
    }
  } else if op == "dump_ivf" {
    // C6：IVF 索引持久化文本导出（LOOMIVF1 行协议 + 向量集指纹锚）——
    // SDK 落盘 box.ivf，重开 load_ivf 免 k-means 重建。读操作。
    let text = match box.ivf_index_dump() {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    Ok(
      ok_response(cache_hit, [
        ("ivf", jstr(text)),
        ("anchor", jstr(box.ivf_index_anchor())),
      ]),
    )
  } else if op == "load_ivf" {
    // C6：盘面索引加载——内核锚校验 + 结构校验（锚不符/解析失败/成员
    // 漂移返回 loaded=false，调用方走惰性重建，不报错）。缓存填充非
    // 状态变更，读权限即可。
    let text = field_string(input, "ivf")
    let loaded = box.ivf_index_load(text)
    Ok(ok_response(cache_hit, [("loaded", jbool(loaded))]))
  } else if op == "fork" {
    let new_task_id = field_string(input, "newTaskId")
    match @loomdb.Box::fork(box, new_task_id) {
      Ok(forked) => {
        cache.set(new_task_id, forked)
        Ok(
          ok_response(cache_hit, [
            ("taskId", jstr(new_task_id)),
            ("agentId", jstr(forked.agent_id)),
            ("stateHash", jstr(forked.state_hash())),
            ("events", jstr(forked.export_events_jsonl())),
            ("snapshot", jstr(forked.export_text())),
          ]),
        )
      }
      Err(error) => Err(error)
    }
  } else if op == "ping" {
    Ok(ok_response(cache_hit, [("ping", jstr("pong"))]))
  } else if op == "snapshot" {
    // 返回 checkpoint + delta：checkpoint = clock <= cp_clock 的 events，delta = clock > cp_clock 的 events
    let cp_clock : Int32 = match input {
      Object(map) =>
        match map.get("clock") {
          Some(Number(n, ..)) => n.to_int()
          _ => box.clock
        }
      _ => box.clock
    }
    let all_events = box.events
    let cp_lines : Array[String] = []
    let delta_lines : Array[String] = []
    for e in all_events {
      if e.clock <= cp_clock {
        cp_lines.push(@loomdb.event_json(e))
      } else {
        delta_lines.push(@loomdb.event_json(e))
      }
    }
    Ok(
      ok_response(cache_hit, [
        ("checkpoint", jstr(cp_lines.join("\n"))),
        ("delta", jstr(delta_lines.join("\n"))),
        ("clock", jnum(cp_clock)),
        ("eventCount", jnum(all_events.length())),
        ("stateHash", jstr(box.state_hash())),
        ("snapshot", jstr(box.export_text())),
      ]),
    )
  } else if op == "restore_checkpoint" {
    // checkpoint import + delta incremental apply → 返回完整 events
    let checkpoint_data = field_string(input, "checkpoint")
    let delta_data = field_string(input, "delta")
    let agent = field_optional(input, "agentId").unwrap_or(agent_id)
    // 完整快照恢复（含 base）；若提供则优先于 events 流 checkpoint+delta。
    let snapshot_data = field_optional(input, "snapshot").unwrap_or("")
    if !snapshot_data.is_blank() {
      let snap_box = match @loomdb.import_box(snapshot_data, agent) {
        Ok(b) => b
        Err(error) => return Err(error)
      }
      let expected = field_optional(input, "expectedStateHash").unwrap_or("")
      if !snap_box.verify_integrity().ok ||
        (!expected.is_blank() && snap_box.state_hash() != expected) {
        return Err(@loomdb.IntegrityFailed)
      }
      cache.set(task_id, snap_box)
      return Ok(
        ok_response(cache_hit, [
          ("stateHash", jstr(snap_box.state_hash())),
          ("events", jstr(snap_box.export_events_jsonl())),
          ("snapshot", jstr(snap_box.export_text())),
          ("clock", jnum(snap_box.clock)),
        ]),
      )
    }
    // import checkpoint → rebuild
    let cp_box = match
      @loomdb.import_events_jsonl(checkpoint_data, task_id, agent_id=agent) {
      Ok(b) => b
      Err(error) => return Err(error)
    }
    // apply delta events incrementally
    let delta_events = match @loomdb.decode_events_jsonl(delta_data) {
      Ok(evts) => evts
      Err(_) => []
    }
    let _ = cp_box.apply_events_incremental(delta_events)
    let expected = field_optional(input, "expectedStateHash").unwrap_or("")
    if !cp_box.verify_integrity().ok ||
      (!expected.is_blank() && cp_box.state_hash() != expected) {
      return Err(@loomdb.IntegrityFailed)
    }
    cache.set(task_id, cp_box)
    Ok(
      ok_response(cache_hit, [
        ("stateHash", jstr(cp_box.state_hash())),
        ("events", jstr(cp_box.export_events_jsonl())),
        ("snapshot", jstr(cp_box.export_text())),
        ("clock", jnum(cp_box.clock)),
      ]),
    )
  } else {
    Err(@loomdb.InvalidEvent)
  }
}

///|
async fn main {
  let args = @env.args()
  // P2-5：内核 profiler 的 gate/计时源由 bridge 宿主注入（内核不 import
  // env——bindings/loomdb.mjs 空 import 对象契约不破坏；bridge 本就用 env，
  // 依赖面零新增）。LOOMBOX_PROFILE=1 环境继承自 SDK/探针。
  @loomdb.profile_set_enabled(@env.get_env_var("LOOMBOX_PROFILE") is Some("1"))
  @loomdb.profile_set_clock(fn() { @env.now() })
  let cache = BoxCache::new()
  if args.length() > 1 {
    // argv one-shot 模式：和之前完全兼容
    // 若 payload 里 data == "@@stdin"，events 从 stdin 读（subprocess.run(input=...) 场景）
    let input = @json.parse(args[1]) catch {
      _ => {
        println(error_json("E_INVALID_JSON"))
        return
      }
    }
    let input = resolve_payload(input, LineBuf::new())
    match run(cache, input) {
      Ok(value) => println(compress_response_fields(input, value).stringify())
      Err(error) => println(error_json(error.code()))
    }
    return
  }
  // stdin 长驻模式：逐行读 JSON，逐行输出结果
  // 协议：每行一条 JSON 请求 → 每行一条 JSON 响应
  //   "exit" / "quit" → 优雅退出
  //   "" 空行 → 跳过
  //
  // EOF 处理（关键点）：
  //   systemd / nohup 会把 stdin 指向 /dev/null，read_until("\n") 立即返回 None（EOF）。
  //   我们不会 break——而是短暂 sleep 后重试，这样外部进程（/dev/null）永远不写入也不退出。
  //   但是！如果是用户**裸调** bridge（./dist/loombox-bridge 没传 argv 也没 pipe stdin），
  //   我们不想让它永远挂着。做法：在收到第一条有效 request 之前，EOF 次数超过阈值就退出。
  let mut eof_count = 0
  let mut slept_forever = false
  let mut served_any = false // 是否成功处理过至少一条 request
  // F4 加固：孤儿自杀窗口 env 可配（默认 60 ≈ 60s）——探针/CI 设小值
  // 即可加速验证「宿主死亡 → bridge 自杀」。非法/负值 clamp 至 1
  // （≤0 会让宿主存活期间的任何单次 EOF 立即自杀，语义无效）。
  let max_orphan_eof = {
    let value = env_int("LOOMBOX_BRIDGE_EOF_MAX", 60).to_int()
    if value < 1 {
      1
    } else {
      value
    }
  }
  let buf = LineBuf::new()
  while true {
    let maybe_line = buf.read_line()
    match maybe_line {
      Some(line) => {
        eof_count = 0
        slept_forever = false
        let trimmed = line.trim_end(chars="\r").trim()
        if !trimmed.is_blank() {
          if trimmed == "exit" || trimmed == "quit" {
            break
          }
          let input = @json.parse(trimmed) catch {
            _ => {
              println(error_json("E_INVALID_JSON"))
              continue
            }
          }
          let input = resolve_payload(input, buf)
          match run(cache, input) {
            Ok(value) => {
              served_any = true
              @stdio.stdout.text.write(
                compress_response_fields(input, value).stringify() + "\n",
              )
            }
            Err(error) => {
              served_any = true
              @stdio.stdout.text.write(error_json(error.code()) + "\n")
            }
          }
        }
      }
      None => {
        // EOF：短暂 sleep 后重试，避免 busy loop
        eof_count = eof_count + 1
        // 裸调防挂：还没服务过任何 request 且第一次 EOF sleep 重试后仍是
        // EOF（stdin 真关了/指向空流，不是宿主存活场景——宿主存活的
        // persistent 模式 stdin 保持打开，read_until 阻塞不返回 None）→
        // 2 次 EOF ≈ 2s 退出，不无限挂、不长期占位。
        if !served_any && slept_forever {
          break
        }
        // P2 孤儿治理：已服务过的持久进程，EOF（宿主死亡/管道关闭）累计
        // max_orphan_eof 次（每次 sleep 1s，默认 60 ≈ 60s+；env
        // LOOMBOX_BRIDGE_EOF_MAX 可调）后自杀——宿主异常退出（被 kill/
        // 崩溃）时 SDK 侧清理（__del__ 在 CPython 退出序列不可靠、daemon
        // idle timer 随宿主死）全部失效的场景兜底，防孤儿进程无限堆积。
        if served_any && eof_count >= max_orphan_eof {
          break
        }
        slept_forever = true
      }
    }
    // 非 EOF 后重置的分支不会走到这里（下一次 while 立即 read_until）
    // EOF 分支走到这里 = 短暂 sleep 一下再试
    if slept_forever {
      @async.sleep(1000)
      slept_forever = false
    }
  }
}
