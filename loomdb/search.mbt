///|

///|
/// P2-11 搜索归一化字符分类：索引与查询两侧共用同一函数保证对称。
/// 保留并折叠：ASCII 大写→小写、小写/数字恒等；CJK 统一表意/扩展 A/
/// 假名/谚文/emoji 恒等（中文/日文无大小写干扰，n-gram 字符级匹配下
/// 连续文本天然覆盖）。剥除：空白、ASCII 标点、全角标点、其余符号——
/// 「Alpha, Beta!」与「alpha  beta」归一为「alphabeta」等价（空白/标点
/// 在 n-gram 字符级语义中无意义），多词连续查询自然工作。
fn search_normalize_char(code : Int32) -> Int32? {
  if code >= 0x41 && code <= 0x5A {
    return Some(code + 0x20) // A-Z → a-z
  }
  if (code >= 0x61 && code <= 0x7A) || (code >= 0x30 && code <= 0x39) {
    return Some(code) // a-z / 0-9
  }
  if code >= 0x4E00 && code <= 0x9FFF {
    return Some(code) // CJK 统一表意
  }
  if code >= 0x3400 && code <= 0x4DBF {
    return Some(code) // CJK 扩展 A
  }
  if code >= 0x3040 && code <= 0x30FF {
    return Some(code) // 假名
  }
  if code >= 0xAC00 && code <= 0xD7AF {
    return Some(code) // 谚文
  }
  if code >= 0x1F300 {
    return Some(code) // emoji/符号区（可搜索性）
  }
  None // 空白、ASCII/全角标点、其余符号剥除
}

///|
/// 归一化串：逐字符映射后拼接——gram 切分与 contains 验证的统一入口
/// （索引侧 inverted_grams 与查询侧 search 均经此函数，两侧对称）。
fn search_normalize(text : String) -> String {
  let out : Array[Char] = []
  let mut i = 0
  while i < text.length() {
    match text.get_char(i) {
      Some(char) =>
        match search_normalize_char(char.to_int()) {
          Some(mapped) =>
            match mapped.to_char() {
              Some(out_char) => out.push(out_char)
              None => ()
            }
          None => ()
        }
      None => ()
    }
    i += 1
  }
  String::from_iter(out.iter())
}

///|
/// InvertedIndex：gram/kind/field 三类倒排（P1-a——保持 contains 子串
/// 语义：查询串的全部 3-gram 命中为候选，contains 验证过滤假阳性；
/// 位置数组按 hits 下标升序，查询结果序与全量扫描一致）+ position 单调
/// 不变量（C9 stream_search 二分定位前提——hits 数组经 LWW 原地替换
/// 可能出现 position 局部乱序，upsert 时 O(1) 失序检查置 false，
/// stream_search 单调走二分、失序走线性兜底）。
pub(all) struct InvertedIndex {
  gram_positions : Map[String, Array[Int32]]
  kind_positions : Map[String, Array[Int32]]
  field_positions : Map[String, Array[Int32]]
  mut position_monotonic : Bool
}

///|
/// 构建：先扫描 hits 的 position 单调性（失效重建的 hits 可能已因 LWW
/// 乱序），再逐条插入（位置数组下标升序）。
fn build_inverted_index(hits : Array[SearchHit]) -> InvertedIndex {
  let mut monotonic = true
  for i in 1..<hits.length() {
    if hits[i].position < hits[i - 1].position {
      monotonic = false
      break
    }
  }
  let index : InvertedIndex = {
    gram_positions: Map([]),
    kind_positions: Map([]),
    field_positions: Map([]),
    position_monotonic: monotonic,
  }
  for pos in 0..<hits.length() {
    index_insert_hit(index, hits[pos], pos)
  }
  index
}

///|
fn inverted_grams(text : String) -> Array[String] {
  // P2-11：索引侧归一化（与查询侧 search 同函数，两侧对称）——gram 切分
  // 基于 normalize 后文本。
  let text = search_normalize(text)
  // P1-a：gram 去重（同一文本中重复 gram 只索引一次，否则位置数组含
  // 重复下标 → 同一 hit 被查询返回多次）。
  let seen : Map[String, Bool] = Map([])
  let grams : Array[String] = []
  let push_gram = fn(gram : String) -> Unit {
    match seen.get(gram) {
      Some(_) => ()
      None => {
        seen.set(gram, true)
        grams.push(gram)
      }
    }
  }
  let len = text.length()
  if len < 3 {
    if len > 0 {
      push_gram(text)
    }
    return grams
  }
  let mut i = 0
  while i + 3 <= len {
    push_gram(text[i:i + 3].to_owned())
    i = i + 1
  }
  grams
}

///|
fn sorted_insert_pos(arr : Array[Int32], value : Int32) -> Unit {
  arr.push(value)
  let mut i = arr.length() - 1
  while i > 0 && arr[i - 1] > arr[i] {
    let tmp = arr[i]
    arr[i] = arr[i - 1]
    arr[i - 1] = tmp
    i = i - 1
  }
}

///|
fn sorted_remove_pos(arr : Array[Int32], value : Int32) -> Unit {
  let mut low = 0
  let mut high = arr.length() - 1
  while low <= high {
    let mid = (low + high) / 2
    match arr[mid].compare(value) {
      0 => {
        ignore(arr.remove(mid))
        return
      }
      x if x < 0 => low = mid + 1
      _ => high = mid - 1
    }
  }
}

///|
fn index_insert_hit(
  index : InvertedIndex,
  hit : SearchHit,
  pos : Int32,
) -> Unit {
  for gram in inverted_grams(hit.text) {
    match index.gram_positions.get(gram) {
      Some(arr) => sorted_insert_pos(arr, pos)
      None => index.gram_positions.set(gram, [pos])
    }
  }
  match index.kind_positions.get(hit.kind) {
    Some(arr) => sorted_insert_pos(arr, pos)
    None => index.kind_positions.set(hit.kind, [pos])
  }
  for kv in hit.fields {
    let key = kv.0 + "|" + kv.1
    match index.field_positions.get(key) {
      Some(arr) => sorted_insert_pos(arr, pos)
      None => index.field_positions.set(key, [pos])
    }
  }
}

///|
fn index_remove_hit(
  index : InvertedIndex,
  hit : SearchHit,
  pos : Int32,
) -> Unit {
  for gram in inverted_grams(hit.text) {
    match index.gram_positions.get(gram) {
      Some(arr) => sorted_remove_pos(arr, pos)
      None => ()
    }
  }
  match index.kind_positions.get(hit.kind) {
    Some(arr) => sorted_remove_pos(arr, pos)
    None => ()
  }
  for kv in hit.fields {
    match index.field_positions.get(kv.0 + "|" + kv.1) {
      Some(arr) => sorted_remove_pos(arr, pos)
      None => ()
    }
  }
}

///|
fn Box::inverted_index(self : Box) -> InvertedIndex {
  match self.inverted_index_cache {
    Some(index) => index
    None => {
      let index = build_inverted_index(self.search_index())
      self.inverted_index_cache = Some(index)
      index
    }
  }
}

///|
fn Box::inverted_insert_hit(self : Box, hit : SearchHit, pos : Int32) -> Unit {
  match self.inverted_index_cache {
    Some(index) => index_insert_hit(index, hit, pos)
    None => () // 未构建 → 惰性重建覆盖
  }
}

///|
fn Box::inverted_replace_hit(
  self : Box,
  old_hit : SearchHit,
  new_hit : SearchHit,
  pos : Int32,
) -> Unit {
  match self.inverted_index_cache {
    Some(index) => {
      index_remove_hit(index, old_hit, pos)
      index_insert_hit(index, new_hit, pos)
    }
    None => ()
  }
}

///|
fn Box::search_index(self : Box) -> Array[SearchHit] {
  match self.search_index_cache {
    Some(cached) => cached
    None => {
      let result = profile_stage("index.build", fn() {
        let inner = self.build_search_index_inner()
        // 填充 id_index 供后续增量 patch 使用
        self.search_index_id_index = Map([])
        for index in 0..<inner.length() {
          let hit = inner[index]
          let key = hit.kind + ":" + hit.id
          self.search_index_id_index.set(key, index)
        }
        self.search_index_cache = Some(inner)
        inner
      })
      result
    }
  }
}

///|
fn Box::build_search_index_inner(self : Box) -> Array[SearchHit] {
  let (ordered, event_positions, _) = self.build_event_index()
  let source_positions : Map[String, (String, Int32)] = Map([])
  for event in ordered {
    let position = match event_positions.get(event.id) {
      Some(p) => p
      None => 0
    }
    match event.kind {
      FactSet(subject, predicate, _, _, _, _, _) =>
        source_positions.set(
          "fact:" + subject + "\u{1f}" + predicate,
          (event.id, position),
        )
      DecisionAdded(_, _, _, _, _) => ()
      DependencyAdded(_, dependency) =>
        source_positions.set("dependency:" + dependency, (event.id, position))
      _ => ()
    }
  }
  let hits : Array[SearchHit] = []
  for fact in self.fact_views(self.now, "key") {
    let fields : Map[String, String] = Map([])
    fields.set("subject", fact.subject)
    fields.set("predicate", fact.predicate)
    fields.set("object", fact.object)
    let source = match
      source_positions.get("fact:" + fact.subject + "\u{1f}" + fact.predicate) {
      Some(value) => value
      None => (fact.event_id, 0)
    }
    let (event_id, position) = source
    hits.push({
      kind: "fact",
      id: fact.subject + "#" + fact.predicate,
      text: fact.subject + "#" + fact.predicate + "=" + fact.object,
      task_id: self.task_id,
      event_id,
      position,
      fields,
    })
  }
  for storage_key in self.decision_ids {
    match self.decisions.get(storage_key) {
      Some(decision) => {
        let fields : Map[String, String] = Map([])
        fields.set("question", decision.question)
        fields.set("choice", decision.choice)
        fields.set("rationale", decision.rationale)
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        let mut text = decision.id +
          ": " +
          decision.question +
          " -> " +
          decision.choice
        if !decision.rationale.is_blank() {
          text = text + " (" + decision.rationale + ")"
        }
        hits.push({
          kind: "decision",
          id: decision.id,
          text,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for storage_key in self.observation_ids {
    match self.observations.get(storage_key) {
      Some(observation) => {
        let fields : Map[String, String] = Map([])
        fields.set("tool", observation.tool)
        fields.set("status", observation.status)
        fields.set("summary", observation.summary)
        // storage_key 是事件坐标（旧 compact base 为逻辑编号），
        // event 位置按它查找；对外展示 id 用消解后的逻辑编号。
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        hits.push({
          kind: "observation",
          id: observation.id,
          text: observation.id +
          ": " +
          observation.tool +
          " " +
          observation.status +
          " " +
          observation.summary,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for storage_key in self.artifact_ids {
    match self.artifacts.get(storage_key) {
      Some(artifact) => {
        let fields : Map[String, String] = Map([])
        fields.set("name", artifact.name)
        fields.set("uri", artifact.uri)
        fields.set("contentHash", artifact.content_hash)
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        hits.push({
          kind: "artifact",
          id: artifact.id,
          text: artifact.id + ": " + artifact.name + " -> " + artifact.uri,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for dependency in self.dependency_views() {
    let fields : Map[String, String] = Map([])
    fields.set("dependency", dependency.dependency)
    let position = match event_positions.get(dependency.event_id) {
      Some(value) => value
      None => 0
    }
    hits.push({
      kind: "dependency",
      id: dependency.dependency,
      text: dependency.dependency,
      task_id: self.task_id,
      event_id: dependency.event_id,
      position,
      fields,
    })
  }
  hits.sort_by(fn(a, b) {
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
  })
  hits
}

///|
pub fn Box::search(
  self : Box,
  text : String,
) -> Result[Array[SearchHit], LoomError] {
  if text.is_blank() {
    return Err(InvalidQuery)
  }
  // P2-11：查询侧归一化（与索引侧 inverted_grams 同函数对称）——大小写
  // 折叠、空白/标点剥除后 gram 匹配与 contains 验证；normalize 后为空
  // （纯标点查询）对齐 blank 语义拒绝。
  let normalized = search_normalize(text)
  if normalized.length() == 0 {
    return Err(InvalidQuery)
  }
  let hits = self.search_index()
  // P1-a：3-gram 倒排候选 + contains 验证——候选集与事件数解耦。
  // 短查询（<3 字符）无 gram 可用 → 全量扫描（原语义，归一化对称）。
  if normalized.length() < 3 {
    let fallback : Array[SearchHit] = []
    for hit in hits {
      if search_normalize(hit.text).contains(normalized) {
        fallback.push(hit)
      }
    }
    return Ok(fallback)
  }
  let inverted = self.inverted_index()
  // 候选 = text 任一 3-gram 的位置数组（取最短者为种子）；某 gram 无命中
  // → 必无子串命中，直接空结果。
  let mut seed : Array[Int32]? = None
  let mut i = 0
  while i + 3 <= normalized.length() {
    let gram = normalized[i:i + 3].to_owned()
    match inverted.gram_positions.get(gram) {
      Some(positions) =>
        match seed {
          Some(existing) =>
            if positions.length() < existing.length() {
              seed = Some(positions)
            }
          None => seed = Some(positions)
        }
      None => return Ok([])
    }
    i = i + 1
  }
  match seed {
    Some(positions) => {
      let result : Array[SearchHit] = []
      for pos in positions {
        let hit = hits[pos]
        // gram 命中是超集（gram 位置可不连续），contains 验证过滤假阳性
        // （验证对称：两侧均归一化后比对——剥除空白/标点后原文本的子串
        // 可能不连续，须比对归一化视图）
        if search_normalize(hit.text).contains(normalized) {
          result.push(hit)
        }
      }
      Ok(result)
    }
    None => Ok([])
  }
}

///|
fn Box::cursor_position(
  self : Box,
  cursor : String,
) -> Result[Int32, LoomError] {
  if cursor.is_blank() {
    return Ok(-1)
  }
  match parse_snapshot_at(cursor) {
    Some(value) => Ok(value)
    None => {
      let (_, positions, _) = self.build_event_index()
      match positions.get(cursor) {
        Some(pos) => Ok(pos)
        None => Err(InvalidQuery)
      }
    }
  }
}

///|
fn Box::build_event_index(
  self : Box,
) -> (Array[Event], Map[String, Int32], Int32) {
  match self.event_index_cache {
    Some(cached) => cached
    None => {
      let ordered = sorted_events(self.events)
      let dropped = match self.base {
        Some(base) => base.events_dropped
        None => 0
      }
      let positions : Map[String, Int32] = Map([])
      for index in 0..<ordered.length() {
        positions.set(ordered[index].id, dropped + index + 1)
      }
      let result = (ordered, positions, dropped)
      self.event_index_cache = Some(result)
      result
    }
  }
}

///|
/// C3 浮点解析辅助（@string.parse_double 抛错风格转 Option，api.mbt 先例）。
fn parse_double_opt(text : String) -> Double? {
  Some(@string.parse_double(text)) catch {
    _ => None
  }
}

///|
/// C3 三级比较：整数 → 浮点 → 字典序。返回 candidate 相对 reference 的
/// 序值（-1/0/1）。
fn range_compare(candidate : String, reference : String) -> Int32 {
  match (parse_int(candidate), parse_int(reference)) {
    (Some(a), Some(b)) => a.compare(b)
    _ =>
      match (parse_double_opt(candidate), parse_double_opt(reference)) {
        (Some(a), Some(b)) => a.compare(b)
        _ => candidate.compare(reference)
      }
  }
}

///|
/// C3 hit 的可比较维度值：clock 解析自 event_id（author#clock）；fact hit
/// 的 valid_from/valid_to/confidence 查归约态（hit.id = subject#predicate）；
/// 其余走 fields map。维度缺失返回 None（有约束端不存在 → 不匹配，
/// 对齐 fact_range_matches 语义）。
fn Box::range_value_of(self : Box, hit : SearchHit, field : String) -> String? {
  match field {
    // event_clock_of 恒返回 Int32（event_id 的 author#clock 硬约束）
    "clock" => Some(event_clock_of(hit.event_id).to_string())
    "valid_from" | "valid_to" | "confidence" =>
      if hit.kind == "fact" {
        // facts map 的 storage key = subject + US + predicate（hit.id 是
        // display 形式 subject#predicate——重建复合键后查归约态）
        let parts = Array::from_iter(hit.id.split("#"))
        let state = if parts.length() == 2 {
          self.facts.get(parts[0].to_owned() + "\u{1f}" + parts[1].to_owned())
        } else {
          None
        }
        match state {
          Some(state) =>
            match field {
              "valid_from" => state.valid_from
              "valid_to" => state.valid_to
              _ =>
                match state.confidence {
                  Some(value) => Some(value.to_string())
                  None => None
                }
            }
          None => None
        }
      } else {
        hit.fields.get(field)
      }
    _ => hit.fields.get(field)
  }
}

///|
/// C3 单子句匹配：维度缺失 → false；比较按 range_compare 序值分派。
fn range_clause_matches(
  self : Box,
  hit : SearchHit,
  clause : RangeClause,
) -> Bool {
  match self.range_value_of(hit, clause.field) {
    Some(value) => {
      let ordered = range_compare(value, clause.value)
      match clause.op {
        ">=" => ordered >= 0
        "<=" => ordered <= 0
        ">" => ordered > 0
        "<" => ordered < 0
        "==" => ordered == 0
        _ => false
      }
    }
    None => false
  }
}

///|
/// C3 范围谓词：clauses 全部满足才命中（AND 语义）；空数组恒真。
/// 纯谓词不改序——三条 query 路径（field 倒排/kind 倒排/线性）的输出
/// 顺序与无 range 时一致（确定性排序不变验收）。
fn Box::hit_matches_range(
  self : Box,
  hit : SearchHit,
  range : Array[RangeClause],
) -> Bool {
  for clause in range {
    if !range_clause_matches(self, hit, clause) {
      return false
    }
  }
  true
}

///|
pub fn Box::query(
  self : Box,
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  // C3 范围算子校验：非法 op 一律 InvalidQuery（错误输入可判别）。
  match options.range {
    Some(clauses) =>
      for clause in clauses {
        if clause.op != ">=" &&
          clause.op != "<=" &&
          clause.op != ">" &&
          clause.op != "<" &&
          clause.op != "==" {
          return Err(InvalidQuery)
        }
      }
    None => ()
  }
  let limit = match options.limit {
    Some(value) =>
      if value <= 0 {
        return Err(InvalidQuery)
      } else {
        Some(value)
      }
    None => None
  }
  let cursor = match options.cursor {
    Some(value) =>
      match self.cursor_position(value) {
        Ok(position) => position
        Err(error) => return Err(error)
      }
    None => -1
  }
  // C7：bool_expr 有值时走 eval_bool 集合代数，其余过滤（kind/field/value/
  // range）在布尔命中集上后应用，cursor/limit 同样生效。输出序 = eval_bool
  // 的 hits_all 序（确定性），与普通 query 的线性遍历序一致。
  match options.bool_expr {
    Some(expr) => {
      let bool_hits = match self.eval_bool(expr) {
        Ok(value) => value
        Err(error) => return Err(error)
      }
      let hits : Array[SearchHit] = []
      let mut taken = 0
      for hit in bool_hits {
        if hit.position <= cursor {
          continue
        }
        match options.kind {
          Some(kind) => if hit.kind != kind { continue }
          None => ()
        }
        match options.field {
          Some(field) =>
            match hit.fields.get(field) {
              Some(value) =>
                match options.value {
                  Some(expected) => if value != expected { continue }
                  None => ()
                }
              None => continue
            }
          None => ()
        }
        match options.range {
          Some(clauses) =>
            if !self.hit_matches_range(hit, clauses) {
              continue
            }
          None => ()
        }
        hits.push(hit)
        taken = taken + 1
        match limit {
          Some(maximum) => if taken >= maximum { break }
          None => ()
        }
      }
      return Ok(hits)
    }
    None => ()
  }
  let hits_all = self.search_index()
  // P1-a：field+value 齐全时走 field 倒排直取（O(命中)），kind 过滤与
  // 游标在命中集上应用；其余形态保留全量遍历（游标分页语义不变）。
  let field_key = match options.field {
    Some(field) =>
      match options.value {
        Some(value) => Some(field + "|" + value)
        None => None
      }
    None => None
  }
  match field_key {
    Some(key) => {
      let hits : Array[SearchHit] = []
      let inverted = self.inverted_index()
      let positions = match inverted.field_positions.get(key) {
        Some(value) => value
        None => return Ok(hits)
      }
      let mut taken = 0
      for pos in positions {
        let hit = hits_all[pos]
        if hit.position <= cursor {
          continue
        }
        match options.kind {
          Some(kind) => if hit.kind != kind { continue }
          None => ()
        }
        // C3：range 谓词在倒排命中集上过滤（确定性顺序不变）。
        match options.range {
          Some(clauses) => if !self.hit_matches_range(hit, clauses) { continue }
          None => ()
        }
        hits.push(hit)
        taken = taken + 1
        match limit {
          Some(maximum) => if taken >= maximum { break }
          None => ()
        }
      }
      return Ok(hits)
    }
    None => ()
  }
  // P2-10：kind-only（kind 有、field 无）走 kind_positions 倒排直取——
  // O(命中) 替代全量线性遍历（该索引此前建而未用）。positions 为
  // sorted_insert 严格升序（=hits_all 下标序），cursor 过滤用 hit.position
  // （事件 position，与线性版同字段），输出顺序与线性遍历一致——语义等价。
  // field-only（field 有、value 无）保留线性：field_positions 是 field|value
  // 复合键，field-only 无法直取（两级索引重构另评估）；无 kind 形态为
  // 全量列举语义（分页遍历），线性即本体。
  match options.kind {
    Some(kind) =>
      match options.field {
        None => {
          let hits : Array[SearchHit] = []
          let inverted = self.inverted_index()
          let positions = match inverted.kind_positions.get(kind) {
            Some(value) => value
            None => return Ok(hits)
          }
          let mut taken = 0
          for pos in positions {
            let hit = hits_all[pos]
            if hit.position <= cursor {
              continue
            }
            // C3：range 谓词在倒排命中集上过滤（确定性顺序不变）。
            match options.range {
              Some(clauses) =>
                if !self.hit_matches_range(hit, clauses) {
                  continue
                }
              None => ()
            }
            hits.push(hit)
            taken = taken + 1
            match limit {
              Some(maximum) => if taken >= maximum { break }
              None => ()
            }
          }
          return Ok(hits)
        }
        Some(_) => ()
      }
    None => ()
  }
  let hits : Array[SearchHit] = []
  let mut taken = 0
  for hit in hits_all {
    if hit.position <= cursor {
      continue
    }
    let kind_match = match options.kind {
      Some(kind) => hit.kind == kind
      None => true
    }
    if !kind_match {
      continue
    }
    let field_match = match options.field {
      Some(field) =>
        match hit.fields.get(field) {
          Some(value) =>
            match options.value {
              Some(expected) => value == expected
              None => true
            }
          None => false
        }
      None => true
    }
    if !field_match {
      continue
    }
    // C3：range 谓词过滤（AND 语义，维度缺失不匹配）。
    let range_match = match options.range {
      Some(clauses) => self.hit_matches_range(hit, clauses)
      None => true
    }
    if !range_match {
      continue
    }
    hits.push(hit)
    taken = taken + 1
    match limit {
      Some(maximum) => if taken >= maximum { break }
      None => ()
    }
  }
  Ok(hits)
}

///|
/// P2-12 布尔查询组合（SearchHit 集合代数）：叶子复用既有倒排设施
/// （SearchText=归一化 3-gram、Kind/FieldEq=kind/field|value 倒排直取），
/// 组合=And（交集，最小集驱动）/Or（并集，hits_all 序确定）/Not（全集补集
/// ——全集=search_index() 的全部可检索条目）。括号由结构化 AST 构造天然
/// 支持；输出统一按 hits_all 序（确定性）。
pub(all) enum BoolExpr {
  All
  SearchText(String)
  Kind(String)
  FieldEq(String, String)
  And(Array[BoolExpr])
  Or(Array[BoolExpr])
  Not(BoolExpr)
}

///|
fn hits_by_id(hits : Array[SearchHit]) -> Map[String, Bool] {
  let ids : Map[String, Bool] = Map([])
  for hit in hits {
    ids.set(hit.id, true)
  }
  ids
}

///|
/// 布尔表达式求值：返回按 hits_all 序排列的命中集合。
pub fn Box::eval_bool(
  self : Box,
  expr : BoolExpr,
) -> Result[Array[SearchHit], LoomError] {
  match expr {
    All => Ok(self.search_index())
    SearchText(text) => self.search(text)
    Kind(kind) =>
      self.query({
        kind: Some(kind),
        field: None,
        value: None,
        limit: None,
        cursor: None,
        range: None,
        bool_expr: None,
      })
    FieldEq(field, value) =>
      self.query({
        kind: None,
        field: Some(field),
        value: Some(value),
        limit: None,
        cursor: None,
        range: None,
        bool_expr: None,
      })
    And(children) => {
      let evaluated : Array[Array[SearchHit]] = []
      for child in children {
        match self.eval_bool(child) {
          Ok(hits) => evaluated.push(hits)
          Err(err) => return Err(err)
        }
      }
      // 空子结果短路：AND 含空集 → 空结果
      for hits in evaluated {
        if hits.length() == 0 {
          return Ok([])
        }
      }
      // 数学恒等：空 And = 全集
      if evaluated.length() == 0 {
        return Ok(self.search_index())
      }
      // 按 size 升序驱动——最小集遍历 + 其余子结果的 id 集合查询
      evaluated.sort_by(fn(a, b) { a.length().compare(b.length()) })
      let rest_ids : Array[Map[String, Bool]] = []
      let mut i = 1
      while i < evaluated.length() {
        rest_ids.push(hits_by_id(evaluated[i]))
        i += 1
      }
      let out : Array[SearchHit] = []
      for hit in evaluated[0] {
        let mut in_all = true
        let mut ri = 0
        while ri < rest_ids.length() && in_all {
          match rest_ids[ri].get(hit.id) {
            Some(_) => ()
            None => in_all = false
          }
          ri += 1
        }
        if in_all {
          out.push(hit)
        }
      }
      Ok(out)
    }
    Or(children) => {
      let merged : Map[String, Bool] = Map([])
      for child in children {
        match self.eval_bool(child) {
          Ok(hits) =>
            for hit in hits {
              merged.set(hit.id, true)
            }
          Err(err) => return Err(err)
        }
      }
      // 并集 ⊆ 全集——按 hits_all 序输出（确定性）
      let all = self.search_index()
      let out : Array[SearchHit] = []
      for hit in all {
        match merged.get(hit.id) {
          Some(_) => out.push(hit)
          None => ()
        }
      }
      Ok(out)
    }
    Not(child) => {
      let excluded = match self.eval_bool(child) {
        Ok(hits) => hits_by_id(hits)
        Err(err) => return Err(err)
      }
      let all = self.search_index()
      let out : Array[SearchHit] = []
      for hit in all {
        match excluded.get(hit.id) {
          Some(_) => ()
          None => out.push(hit)
        }
      }
      Ok(out)
    }
  }
}

///|
pub fn Box::aggregate(
  self : Box,
  group_by : String,
) -> Result[Array[AggregateGroup], LoomError] {
  let allowed = group_by == "kind" ||
    group_by == "tool" ||
    group_by == "status" ||
    group_by == "predicate" ||
    group_by == "subject" ||
    group_by == "choice" ||
    group_by == "dependency" ||
    group_by == "uri"
  if !allowed {
    return Err(InvalidQuery)
  }
  // C8：kind 分组走倒排直取——kind_positions[k] 的位置数组与 search_index
  // 严格同步（upsert 细粒度 patch / remove 惰性重建，box.mbt upsert_search_hit
  // / remove_search_hit），数组长度即该 kind 命中数，O(kind 数) 替代
  // O(命中数) 全量遍历（10k 盒 ~5 键 vs 10k hits）。等价性：index_insert_hit
  // 对每个 hit 的 kind（单值）恰记一次位置——计数与遍历 hits 逐键一致。
  // 其余字段分组维持全量遍历：field_positions 是 "field|value" 拼接键 Map
  //（无按字段分组结构），高基数字段（如 10k 唯一 predicate → 30k 键）的
  // 前缀枚举反比 O(hits) 慢，不做无谓劣化。
  let counts : Map[String, Int32] = Map([])
  if group_by == "kind" {
    profile_hit("aggregate.kind_inverted")
    let inverted = self.inverted_index()
    for kv in inverted.kind_positions {
      counts.set(kv.0, kv.1.length())
    }
  } else {
    for hit in self.search_index() {
      let key = match hit.fields.get(group_by) {
        Some(value) => value
        None => continue
      }
      let current = match counts.get(key) {
        Some(value) => value
        None => 0
      }
      counts.set(key, current + 1)
    }
  }
  let groups : Array[AggregateGroup] = []
  for key in sorted_keys(counts) {
    match counts.get(key) {
      Some(count) => groups.push({ key, count, })
      None => ()
    }
  }
  Ok(groups)
}

///|
pub fn Box::stream_search(
  self : Box,
  text : String,
  cursor? : String,
) -> Result[SearchHit?, LoomError] {
  if text.is_blank() {
    return Err(InvalidQuery)
  }
  let normalized = search_normalize(text)
  if normalized.length() == 0 {
    return Err(InvalidQuery)
  }
  let position = match cursor {
    Some(value) =>
      match self.cursor_position(value) {
        Ok(result) => result
        Err(error) => return Err(error)
      }
    None => -1
  }
  // C9：长查询走倒排单种子 + 验证早停——替代「全量 search() 构建排序
  // 命中集 + 线性找游标」的每页 O(候选验证 + 命中构建 + 命中 log 命中排序)
  // 成本：
  // - 候选完备性（P1-a 子串性质）：命中 hit 的归一化文本含 query 全部
  //   3-gram → 任一 query gram 的位置数组 ⊇ 命中集，contains 验证过滤
  //   假阳性后即命中集；某 gram 无位置数组 → 必无命中（Ok(None)）；
  // - 序严格等价：位置数组按 hits 下标升序（sorted_insert_pos），与
  //   search() 结果（同一下标序遍历验证）同序——本实现边遍历边验证早停
  //   与「先全验证构建 result 再线性找」同构（同序同谓词同 cursor 判断），
  //   hits 下标序经 LWW 原地替换可能 position 局部乱序，故不做二分；
  // - 成本：cursor 之前候选仅整数比较跳过（不验证），验证量 = cursor 后
  //   候选数 → 分页遍历总验证量 O(总候选)（旧路径每页全候选验证 + 每页
  //   排序），验证成本域严格 O(N) 达 PLAN 验收；排序消除为最大收益项。
  if normalized.length() >= 3 {
    profile_hit("stream.inverted")
    let inverted = self.inverted_index()
    // 种子 = 最短 gram 位置数组（与 search() 同选择，平手取先见 gram——
    // inverted_grams 顺序确定性）
    let mut seed : Array[Int32]? = None
    let mut seed_len = -1
    for gram in inverted_grams(normalized) {
      match inverted.gram_positions.get(gram) {
        Some(arr) =>
          if seed_len < 0 || arr.length() < seed_len {
            seed = Some(arr)
            seed_len = arr.length()
          }
        None => return Ok(None)
      }
    }
    match seed {
      Some(arr) => {
        let hits = self.search_index()
        if inverted.position_monotonic {
          // 单调：二分定位第一个 position > cursor 的候选起点（O(log)），
          // 假阳性为零的查询每页验证 O(1) → 分页遍历总验证 O(M) 达 PLAN
          // 验收「O(N·页数) → O(N)」
          let mut low = 0
          let mut high = arr.length()
          while low < high {
            let mid = (low + high) / 2
            if hits[arr[mid]].position <= position {
              low = mid + 1
            } else {
              high = mid
            }
          }
          for idx in low..<arr.length() {
            let hit = hits[arr[idx]]
            if search_normalize(hit.text).contains(normalized) {
              return Ok(Some(hit))
            }
          }
          return Ok(None)
        }
        // 失序兜底：线性全扫（下标序），cursor 前仅整数比较跳过（不验证）
        profile_hit("stream.linear")
        for idx in 0..<arr.length() {
          let hit = hits[arr[idx]]
          if hit.position <= position {
            continue
          }
          if search_normalize(hit.text).contains(normalized) {
            return Ok(Some(hit))
          }
        }
        return Ok(None)
      }
      None => return Ok(None)
    }
  }
  // 短查询（<3 字符）无 gram 可用 → 全量 fallback（原语义，归一化对称）
  profile_hit("stream.fallback")
  let hits = match self.search(text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  for hit in hits {
    if hit.position > position {
      return Ok(Some(hit))
    }
  }
  Ok(None)
}

///|
pub fn Box::recursive_dependencies(
  self : Box,
  max_depth : Int32,
) -> Result[Array[DependencyHop], LoomError] {
  if max_depth < 0 {
    return Err(InvalidQuery)
  }
  let hops : Array[DependencyHop] = []
  let seen : Map[String, Bool] = Map([])
  for start in self.decision_ids {
    let decision = match self.decisions.get(start) {
      Some(value) => value
      None => continue
    }
    let decision_display = decision.id
    let frontier : Array[(String, Int32)] = []
    for dependency in decision.depends_on {
      frontier.push((dependency, 1))
    }
    let visited : Map[String, Int32] = Map([])
    let mut index = 0
    while index < frontier.length() {
      let (dependency, depth) = frontier[index]
      index = index + 1
      if depth > max_depth {
        continue
      }
      let skip = match visited.get(dependency) {
        Some(previous) => previous <= depth
        None => false
      }
      if skip {
        continue
      }
      visited.set(dependency, depth)
      let key = decision_display + "\u{1f}" + dependency
      if !seen.contains(key) {
        seen.set(key, true)
        hops.push({ from: decision_display, to: dependency, depth, })
      }
      if depth < max_depth {
        match self.decision_by_id(dependency) {
          Some(next) =>
            for nested in next.depends_on {
              frontier.push((nested, depth + 1))
            }
          None => ()
        }
      }
    }
  }
  hops.sort_by(fn(a, b) {
    let by_from = a.from.compare(b.from)
    if by_from != 0 {
      by_from
    } else {
      let by_depth = a.depth.compare(b.depth)
      if by_depth != 0 {
        by_depth
      } else {
        a.to.compare(b.to)
      }
    }
  })
  Ok(hops)
}

///|

///|
/// C5：VectorHit 排序键（score 降序、id 升序 tie-break——确定性输出契约）
fn vector_hit_rank(a : VectorHit, b : VectorHit) -> Int32 {
  if a.score > b.score {
    -1
  } else if a.score < b.score {
    1
  } else {
    a.id.compare(b.id)
  }
}

///|
/// C5：VectorHit 优劣序（worse = 排序更靠后）——堆选择的比较基准，与
/// vector_hit_rank 同一优劣序（保证堆保留集与全量排序截断一致）
fn vector_hit_worse(a : VectorHit, b : VectorHit) -> Bool {
  vector_hit_rank(a, b) > 0
}

///|
/// C5：k 容量小顶堆（堆顶 = 保留集中最差者）——top-k 选择 O(N log k)
/// 替代全量排序 O(N log N)。集合等价：经典「优于堆顶则替换」保留的正是
/// 全量排序的前 k 个（比较基准与排序键同一优劣序）；调用方输出前按排序
/// 键重排 O(k log k)——与全量排序截断逐元素一致（wbtest 对照锁死）。
fn vector_hit_heap_offer(
  heap : Array[VectorHit],
  capacity : Int32,
  hit : VectorHit,
) -> Unit {
  if heap.length() < capacity {
    heap.push(hit)
    let mut i = heap.length() - 1
    while i > 0 {
      let parent = (i - 1) / 2
      if vector_hit_worse(heap[i], heap[parent]) {
        let tmp = heap[i]
        heap[i] = heap[parent]
        heap[parent] = tmp
        i = parent
      } else {
        break
      }
    }
    return
  }
  if heap.length() == 0 {
    return
  }
  if !vector_hit_worse(heap[0], hit) {
    return
  }
  heap[0] = hit
  let n = heap.length()
  let mut i = 0
  let mut moving = true
  while moving {
    let left = i * 2 + 1
    let right = i * 2 + 2
    let mut worst = i
    if left < n && vector_hit_worse(heap[left], heap[worst]) {
      worst = left
    }
    if right < n && vector_hit_worse(heap[right], heap[worst]) {
      worst = right
    }
    if worst == i {
      moving = false
    } else {
      let tmp = heap[i]
      heap[i] = heap[worst]
      heap[worst] = tmp
      i = worst
    }
  }
}

///|
/// C5：点积（分量求和顺序固定——确定性）
fn vector_dot(a : Array[Double], b : Array[Double]) -> Double {
  let mut score = 0.0
  for index in 0..<a.length() {
    score = score + a[index] * b[index]
  }
  score
}

///|
pub fn search_by_vector(
  query : Array[Double],
  vectors : Array[VectorEntry],
  limit? : Int32,
) -> Result[Array[VectorHit], LoomError] {
  if query.is_empty() {
    return Err(InvalidVector)
  }
  let maximum = match limit {
    Some(value) =>
      if value <= 0 {
        return Err(InvalidVector)
      } else {
        Some(value)
      }
    None => None
  }
  for entry in vectors {
    if entry.vector.length() != query.length() {
      return Err(InvalidVector)
    }
  }
  let hits : Array[VectorHit] = []
  for entry in vectors {
    hits.push({ id: entry.id, score: vector_dot(query, entry.vector), })
  }
  match maximum {
    Some(maximum) => {
      // C5：top-k 堆选择 O(N log k) 替代全量排序 O(N log N)——堆保留集
      // 与全量排序截断一致（vector_hit_worse 与排序键同一优劣序），输出
      // 前重排 O(k log k)，逐元素等价（wbtest 对照锁死）
      let heap : Array[VectorHit] = []
      for hit in hits {
        vector_hit_heap_offer(heap, maximum, hit)
      }
      heap.sort_by(vector_hit_rank)
      Ok(heap)
    }
    None => {
      hits.sort_by(vector_hit_rank)
      Ok(hits)
    }
  }
}

///|
pub fn Store::search(
  self : Store,
  task_id : String,
  text : String,
) -> Result[Array[SearchHit], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.search(text)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::query(
  self : Store,
  task_id : String,
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.query(options)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::aggregate(
  self : Store,
  task_id : String,
  group_by : String,
) -> Result[Array[AggregateGroup], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.aggregate(group_by)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::stream_search(
  self : Store,
  task_id : String,
  text : String,
  cursor? : String,
) -> Result[SearchHit?, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      match cursor {
        Some(value) => box.stream_search(text, cursor=value)
        None => box.stream_search(text)
      }
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::recursive_dependencies(
  self : Store,
  task_id : String,
  max_depth : Int32,
) -> Result[Array[DependencyHop], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.recursive_dependencies(max_depth)
    None => Err(TaskNotFound)
  }
}

///|
/// P1-b 跨盒 cursor 编解码：`<position>:<taskId>`（position 数字前缀，
/// 首个 ":" 切分无歧义——taskId 不以数字冒号开头）。
fn parse_across_cursor(cursor : String) -> (Int32, String)? {
  let idx = cursor.find(":")
  match idx {
    Some(index) =>
      match parse_snapshot_at(cursor[0:index].to_owned()) {
        Some(position) => Some((position, cursor[index + 1:].to_owned()))
        None => None
      }
    None => None
  }
}

// cursor 编码约定：客户端取末尾 hit 自拼 "position:taskId"（bridge 469 行
// 注释、SDK docstring 一致）——encode_across_cursor 无调用方（SDK 直接手
// 拼），已删除避免 unused 警告；parse_across_cursor 保留（query_across
// 内部分页解析在用）。

///|
pub fn Store::query_across(
  self : Store,
  task_ids : Array[String],
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  if options.limit is Some(value) && value <= 0 {
    return Err(InvalidQuery)
  }
  // P1-b filter/limit/cursor 下推：每盒按各自 cursor 取前 limit 个
  // （top-k 并集必含全局 top-k），合并排序后全局截断——避免每盒全量
  // 收集。cursor 格式 `<position>:<taskId>`（下推到对应盒，其余从头）。
  let per_task_limit : Int32? = options.limit
  let hits : Array[SearchHit] = []
  for task_id in task_ids {
    let box = match self.touch_and_get(task_id) {
      Some(value) => value
      None => return Err(TaskNotFound)
    }
    let task_cursor : String? = match options.cursor {
      Some(cursor) =>
        match parse_across_cursor(cursor) {
          Some((_, owner)) => if owner == task_id { Some(cursor) } else { None }
          None => Some(cursor) // 盒内游标格式（position/id）原样透传
        }
      None => None
    }
    let filters : QueryOptions = {
      kind: options.kind,
      field: options.field,
      value: options.value,
      limit: per_task_limit,
      cursor: task_cursor,
      // C3：query_across 透传范围算子（各盒独立应用，合并序不变）。
      range: options.range,
      // C7：query_across 透传布尔表达式（各盒独立 eval_bool 后合并，
      // 全局截断与普通过滤一致）。
      bool_expr: options.bool_expr,
    }
    let found = match box.query(filters) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    for hit in found {
      hits.push(hit)
    }
  }
  hits.sort_by(fn(a, b) {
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
  let result : Array[SearchHit] = []
  for index in 0..<hits.length() {
    match options.limit {
      Some(maximum) =>
        if maximum <= 0 {
          return Err(InvalidQuery)
        } else if index >= maximum {
          break
        }
      None => ()
    }
    result.push(hits[index])
  }
  // P1-b：limit 有值时下轮 cursor 可由调用方取 result 末尾 hit 的
  // position:task_id 构造（top-k 下推保证并集含全局 top-k）。
  Ok(result)
}

///|
/// I8 跨盒联邦查询：自动发现所有 active 盒，按 agent 读权限过滤后，
/// 复用 query_across 的下推合并路径。调用方无需显式传 task_ids——
/// 「按条件自动发现相关盒，带权限过滤」。
pub fn Store::query_across_federated(
  self : Store,
  agent_id : String,
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  let infos = self.list_boxes(include_archived=false)
  let task_ids : Array[String] = []
  for info in infos {
    match self.touch_and_get(info.task_id) {
      Some(box) =>
        if box.can_read(agent_id) {
          task_ids.push(info.task_id)
        }
      None => ()
    }
  }
  if task_ids.is_empty() {
    return Ok([])
  }
  self.query_across(task_ids, options)
}

///|
pub fn Store::common_dependencies(
  self : Store,
  task_ids : Array[String],
) -> Result[Array[String], LoomError] {
  if task_ids.is_empty() {
    return Ok([])
  }
  let common : Map[String, Bool] = Map([])
  for index in 0..<task_ids.length() {
    let box = match self.touch_and_get(task_ids[index]) {
      Some(value) => value
      None => return Err(TaskNotFound)
    }
    let dependencies = box.dependency_views()
    if index == 0 {
      for dependency in dependencies {
        common.set(dependency.dependency, true)
      }
    } else {
      let deps_set : Map[String, Bool] = Map([])
      for dependency in dependencies {
        deps_set.set(dependency.dependency, true)
      }
      for key in sorted_keys(common) {
        if !deps_set.contains(key) {
          common.remove(key)
        }
      }
    }
  }
  Ok(sorted_keys(common))
}
