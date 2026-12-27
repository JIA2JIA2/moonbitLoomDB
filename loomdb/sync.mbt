///|
fn Box::candidates_for_field(
  self : Box,
  field : String,
) -> Array[CandidateView] {
  let seen : Map[String, Bool] = Map([])
  let candidates : Array[CandidateView] = []
  let (ordered, _, _) = self.build_event_index()
  for event in ordered {
    match event.kind {
      TaskFieldSet(task_id, name, value) =>
        if task_id == self.task_id && name == field && !seen.contains(value) {
          seen.set(value, true)
          candidates.push({
            field,
            value,
            event_id: event.id,
            author: event.author,
            clock: event.clock,
          })
        }
      _ => ()
    }
  }
  candidates
}

///|
pub fn Box::merge_candidates(
  self : Box,
  field : String,
) -> Result[Array[CandidateView], LoomError] {
  if field.is_blank() {
    return Err(EmptyField)
  }
  let strategy = self.merge_strategies.get(field)
  let multi = match strategy {
    Some(value) => value == "mvr" || value == "or-set"
    None => false
  }
  if multi {
    let candidates = self.candidates_for_field(field)
    if !candidates.is_empty() {
      return Ok(candidates)
    }
  }
  match self.field_state(self.task_id, field) {
    Some(state) =>
      Ok([
        {
          field,
          value: state.value,
          event_id: state.event_id,
          author: "",
          clock: 0,
        },
      ])
    None => Err(FieldNotFound)
  }
}

///|
pub fn Box::set_merge_strategy(
  self : Box,
  field : String,
  strategy : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if strategy != "lww" &&
    strategy != "mvr" &&
    strategy != "or-set" &&
    strategy != "counter" &&
    strategy != "max" {
    return Err(InvalidMergeStrategy)
  }
  Ok(self.append(MergeStrategySet(field, strategy)))
}

///|
/// E6 PN-Counter 减量：与 increment 对称（delta 语义为正数，写入负增量
/// 事件）。counter 归约 parse_int 累加天然支持负号——双向 merge 序无关
/// 收敛（e_sync 测试锁死）。
pub fn Box::decrement(
  self : Box,
  counter : String,
  amount? : Int32,
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if counter.is_blank() {
    return Err(EmptyField)
  }
  let delta = amount.unwrap_or(1)
  if delta <= 0 {
    return Err(InvalidIncrement)
  }
  let events : Array[Event] = []
  let already = match self.merge_strategies.get(counter) {
    Some(strategy) => strategy == "counter"
    None => false
  }
  if !already {
    events.push(self.append(MergeStrategySet(counter, "counter")))
  }
  events.push(
    self.append(TaskFieldSet(self.task_id, counter, (-delta).to_string())),
  )
  Ok(events)
}

///|
pub fn Box::increment(
  self : Box,
  counter : String,
  amount? : Int32,
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if counter.is_blank() {
    return Err(EmptyField)
  }
  let delta = amount.unwrap_or(1)
  if delta <= 0 {
    return Err(InvalidIncrement)
  }
  let events : Array[Event] = []
  let already = match self.merge_strategies.get(counter) {
    Some(strategy) => strategy == "counter"
    None => false
  }
  if !already {
    events.push(self.append(MergeStrategySet(counter, "counter")))
  }
  events.push(
    self.append(TaskFieldSet(self.task_id, counter, delta.to_string())),
  )
  Ok(events)
}

///|
pub fn Box::version_vector(self : Box) -> Array[VersionEntry] {
  // E2：P1-c agent_clocks_cache 接线——增量同步握手 O(作者数) 而非
  // O(事件数) 全扫。增量维护在 apply_one_event（author → max clock O(1)，
  // box.mbt:1232）；缓存缺失时惰性全量构建并并入 base 段——base 只在
  // compact 时替换（走 rebuild → invalidate_caches 清缓存），缓存生命周期
  // 内 base 恒定，故 base 段并入构建一次即可。max clock 与事件序无关，
  // 直接扫 self.events（免 build_event_index 的排序拷贝）。
  let clocks = match self.agent_clocks_cache {
    Some(cached) => cached
    None => {
      let built : Map[String, Int32] = Map([])
      for event in self.events {
        let current = match built.get(event.author) {
          Some(value) => value
          None => 0
        }
        if event.clock > current {
          built.set(event.author, event.clock)
        }
      }
      match self.base {
        Some(base) =>
          if !base.last_event_id.is_blank() {
            let parts = Array::from_iter(base.last_event_id.split("#"))
            if parts.length() > 0 {
              let author = parts[0].to_owned()
              let current = match built.get(author) {
                Some(value) => value
                None => 0
              }
              if base.clock > current {
                built.set(author, base.clock)
              }
            }
          }
        None => ()
      }
      self.agent_clocks_cache = Some(built)
      built
    }
  }
  let entries : Array[VersionEntry] = []
  for agent in sorted_keys(clocks) {
    match clocks.get(agent) {
      Some(clock) => entries.push({ agent, clock, })
      None => ()
    }
  }
  entries
}

///|
/// H2 乐观并发：写前版本向量校验。客户端写前先快照基线版本向量
/// `baseline`，写时带回；若**当前**向量对任一 agent 的 clock 已**超过**
/// 基线该 agent 的 clock——说明基线之后有别的进程/作者抢先写入，本写
/// 可能造成 lost update，返回 true（冲突）。无冲突返回 false。
///
/// 纯只读校验（不改变归约态、不进 canonical），stateHash 零影响。
/// 基线缺失的 agent 视为 0（新作者首次写不判冲突）。
pub fn Box::check_version_conflict(
  self : Box,
  baseline : Array[VersionEntry],
) -> Bool {
  let baseline_map : Map[String, Int32] = Map([])
  for entry in baseline {
    baseline_map.set(entry.agent, entry.clock)
  }
  let current = self.version_vector()
  for entry in current {
    let base_clock = match baseline_map.get(entry.agent) {
      Some(value) => value
      None => 0
    }
    // 当前已超过基线 → 基线后有新写 → 冲突。
    if entry.clock > base_clock {
      return true
    }
  }
  false
}

///|
pub fn Box::delta_sync(
  self : Box,
  vector : Array[VersionEntry],
) -> Array[Event] {
  let known : Map[String, Int32] = Map([])
  for entry in vector {
    known.set(entry.agent, entry.clock)
  }
  let events : Array[Event] = []
  for event in self.build_event_index().0 {
    let baseline = match known.get(event.author) {
      Some(value) => value
      None => 0
    }
    if event.clock > baseline {
      events.push(event)
    }
  }
  events
}

///|
/// E3 冲突日志增量维护状态：entries + 两个键域的 last value/event 追踪。
/// 与全扫（build_conflict_log_state）同一判定语义，增量推进 O(1)/事件。
struct ConflictLogState {
  entries : Array[ConflictEntry]
  field_values : Map[String, String]
  field_events : Map[String, String]
  fact_values : Map[String, String]
  fact_events : Map[String, String]
}

///|
/// E3 冲突日志全量构建（缓存 miss 时的权威路径）：按事件序维护两键域的
/// last value/event 追踪并收集冲突。counter 策略 field 读取**最终态**
/// merge_strategies——调用方须保证在派生状态就绪（replay/merge 完成）后
/// 调用；增量维护路径（conflict_log_track）的同款终态判定见各调用点注释。
fn Box::build_conflict_log_state(self : Box) -> ConflictLogState {
  let conflicts : Array[ConflictEntry] = []
  let field_values : Map[String, String] = Map([])
  let field_events : Map[String, String] = Map([])
  let fact_values : Map[String, String] = Map([])
  let fact_events : Map[String, String] = Map([])
  for event in self.build_event_index().0 {
    match event.kind {
      TaskFieldSet(task_id, field, value) =>
        if task_id == self.task_id {
          let counter = is_monotonic_strategy(self.merge_strategies.get(field))
          match field_values.get(field) {
            Some(previous) =>
              if !counter && previous != value {
                conflicts.push({
                  kind: "field",
                  key: field,
                  old_value: previous,
                  new_value: value,
                  old_event_id: match field_events.get(field) {
                    Some(id) => id
                    None => ""
                  },
                  new_event_id: event.id,
                })
              }
            None => ()
          }
          field_values.set(field, value)
          field_events.set(field, event.id)
        }
      FactSet(subject, predicate, object, _, _, _, _) => {
        let key = subject + "#" + predicate
        match fact_values.get(key) {
          Some(previous) =>
            if previous != object {
              conflicts.push({
                kind: "fact",
                key,
                old_value: previous,
                new_value: object,
                old_event_id: match fact_events.get(key) {
                  Some(id) => id
                  None => ""
                },
                new_event_id: event.id,
              })
            }
          None => ()
        }
        fact_values.set(key, object)
        fact_events.set(key, event.id)
      }
      FactRetracted(subject, predicate) => {
        let key = subject + "#" + predicate
        match fact_values.get(key) {
          Some(previous) =>
            conflicts.push({
              kind: "fact",
              key,
              old_value: previous,
              new_value: "",
              old_event_id: match fact_events.get(key) {
                Some(id) => id
                None => ""
              },
              new_event_id: event.id,
            })
          None => ()
        }
      }
      _ => ()
    }
  }
  { entries: conflicts, field_values, field_events, fact_values, fact_events, }
}

///|
pub fn Box::conflict_log(self : Box) -> Array[ConflictEntry] {
  // E3：缓存命中 O(1) 返回（增量维护见 conflict_log_track——append 单事件
  // 与 merge 增量路径在 merge_strategies 终态下推进，与全扫逐条等价）；
  // miss 时全量构建并填缓存。事件集被替换/重排（merge 全量路径/compact/
  // import/restore）走 invalidate_caches 清缓存 → 下次惰性全扫。
  match self.conflict_log_cache {
    Some(state) => state.entries
    None => {
      let state = self.build_conflict_log_state()
      self.conflict_log_cache = Some(state)
      state.entries
    }
  }
}

///|
/// E3 冲突日志增量推进：单事件 O(1) 判定与两键域 last 值更新。判定读
/// **当前** merge_strategies——调用点约束：仅在 merge_strategies 达到与
/// 全扫同源的终态后调用（append 单事件尾 / merge_events 增量路径收尾），
/// 与 build_conflict_log_state 的终态判定逐条等价（wbtest 对照锁死，
/// 含「策略设置晚于同 field 多值写入」的分歧场景）。缓存缺失时零开销跳过。
fn Box::conflict_log_track(self : Box, event : Event) -> Unit {
  let state = match self.conflict_log_cache {
    Some(value) => value
    None => return
  }
  match event.kind {
    TaskFieldSet(task_id, field, value) =>
      if task_id == self.task_id {
        let counter = is_monotonic_strategy(self.merge_strategies.get(field))
        match state.field_values.get(field) {
          Some(previous) =>
            if !counter && previous != value {
              state.entries.push({
                kind: "field",
                key: field,
                old_value: previous,
                new_value: value,
                old_event_id: match state.field_events.get(field) {
                  Some(id) => id
                  None => ""
                },
                new_event_id: event.id,
              })
            }
          None => ()
        }
        state.field_values.set(field, value)
        state.field_events.set(field, event.id)
      }
    FactSet(subject, predicate, object, _, _, _, _) => {
      let key = subject + "#" + predicate
      match state.fact_values.get(key) {
        Some(previous) =>
          if previous != object {
            state.entries.push({
              kind: "fact",
              key,
              old_value: previous,
              new_value: object,
              old_event_id: match state.fact_events.get(key) {
                Some(id) => id
                None => ""
              },
              new_event_id: event.id,
            })
          }
        None => ()
      }
      state.fact_values.set(key, object)
      state.fact_events.set(key, event.id)
    }
    FactRetracted(subject, predicate) => {
      let key = subject + "#" + predicate
      match state.fact_values.get(key) {
        Some(previous) =>
          state.entries.push({
            kind: "fact",
            key,
            old_value: previous,
            new_value: "",
            old_event_id: match state.fact_events.get(key) {
              Some(id) => id
              None => ""
            },
            new_event_id: event.id,
          })
        None => ()
      }
    }
    _ => ()
  }
}

///|
fn event_set(events : Array[Event]) -> Map[String, Unit] {
  let set : Map[String, Unit] = Map([])
  for event in events {
    set.set(event.id, ())
  }
  set
}

///|
/// E1/E7 共用：三方合并前置校验与合入事件构造。
///
/// compact 源支持（E1）：吸收量推断 x = min(dropped, base.events.length)
/// （compact 前缀吸收：吸收段 = base 事件流前缀，fork 独有事件可能随
/// 全量 compact 一并吸收）。校验：
///   - 切点对齐：dropped ≤ base.events.length 时，吸收段末事件 id 必须
///     等于 base.events[dropped-1].id（同一祖先流的前缀吸收）
///   - a 侧全吸收+独有（dropped > base.events.length）合法——merged 状态
///     基座就是 a，独有增量已在 a.base 归约态内
///   - b 侧全吸收+独有 → Err(CompactedSource)：b 的独有增量只存在于
///     b.base 归约态（BaseState 无事件列表），无法经事件合并传递给 a
/// 覆盖检查（∪ 语义）：base.events[i] 落在吸收段之外须双方显式持有；
/// b 侧合入事件过滤 a 吸收段（id ∈ base.events[0..x_a)）——防 base 覆盖
/// 事件重复 apply（counter 累加双计）。
///
/// 等价性：归约结合性——merged 状态 = 归约(a.base态 ⊕ a.events ⊕ b.events)
/// = 归约(base.events[0..x_a) ⊕ a.events ⊕ b.events)，与全量合并
/// 归约(base.events ∪ a.events ∪ b.events) 在「base.events ⊆ a∪b 视图」
/// fork 前提下事件集一致 → stateHash 逐字节一致（e_sync 测试对照锁死）。
fn merge_three_way_prepare(
  base : Box,
  a : Box,
  b : Box,
) -> Result[Array[Event], LoomError] {
  if a.template != b.template || a.template != base.template {
    return Err(TemplateMismatch)
  }
  // base 参数须为完整共同祖先事件流（自身不得 compact——无再上层切点可校验）
  if base.base is Some(_) {
    return Err(CompactedSource)
  }
  let dropped_a = match a.base {
    Some(base_state) => base_state.events_dropped
    None => 0
  }
  let dropped_b = match b.base {
    Some(base_state) => base_state.events_dropped
    None => 0
  }
  let base_len = base.events.length()
  // 吸收段中来自 base.events 的部分（前缀吸收语义）
  let x_a = if dropped_a <= base_len { dropped_a } else { base_len }
  let x_b = if dropped_b <= base_len { dropped_b } else { base_len }
  // a 侧切点对齐：部分吸收时吸收段末事件 id 必须与 base.events 切点一致
  if dropped_a > 0 && dropped_a <= base_len {
    let a_last_id = match a.base {
      Some(base_state) => base_state.last_event_id
      None => ""
    }
    if base.events[dropped_a - 1].id != a_last_id {
      return Err(ImportFailed)
    }
  }
  // b 侧切点对齐 + 独有吸收拒绝（独有增量不可经事件合并传递）
  if dropped_b > 0 {
    if dropped_b > base_len {
      return Err(CompactedSource)
    }
    let b_last_id = match b.base {
      Some(base_state) => base_state.last_event_id
      None => ""
    }
    if base.events[dropped_b - 1].id != b_last_id {
      return Err(ImportFailed)
    }
  }
  let a_set = event_set(a.events)
  let b_set = event_set(b.events)
  // 覆盖检查（∪ 语义）：base.events[i] 落在吸收段之外须双方显式持有
  for index in 0..<base_len {
    let event_id = base.events[index].id
    let a_ok = index < x_a || a_set.contains(event_id)
    let b_ok = index < x_b || b_set.contains(event_id)
    if !a_ok || !b_ok {
      return Err(ImportFailed)
    }
  }
  // b 侧合入事件：过滤 a 吸收段；跨 taskId 时 rewrite task kind 归 a
  let absorbed : Map[String, Unit] = Map([])
  for index in 0..<x_a {
    absorbed.set(base.events[index].id, ())
  }
  let rewrite = a.task_id != b.task_id
  let events_to_merge : Array[Event] = []
  for event in b.events {
    if absorbed.contains(event.id) {
      continue
    }
    if rewrite {
      events_to_merge.push(rewrite_event_for_task(event, b.task_id, a.task_id))
    } else {
      events_to_merge.push(event)
    }
  }
  Ok(events_to_merge)
}

///|
/// E7 合并 dry-run 预览构造：MergeReport → MergePreview（新增冲突 =
/// 合并后冲突表中 new_event_id 归属本次合入事件的条目）。
fn merge_preview_from_report(report : MergeReport) -> MergePreview {
  let new_ids : Array[String] = []
  let new_set : Map[String, Unit] = Map([])
  for event in report.new_events {
    new_ids.push(event.id)
    new_set.set(event.id, ())
  }
  let new_conflicts : Array[ConflictEntry] = []
  for entry in report.conflicts {
    if new_set.contains(entry.new_event_id) {
      new_conflicts.push(entry)
    }
  }
  {
    new_event_count: report.added,
    new_event_ids: new_ids,
    new_conflicts,
    state_hash_after: report.state_hash,
  }
}

///|
pub fn merge_three_way(base : Box, a : Box, b : Box) -> Result[Box, LoomError] {
  let events_to_merge = match merge_three_way_prepare(base, a, b) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  // B2：后缀判定（与 merge_events 内部同输入同口径）——纯新增形态
  // deep 拷贝派生状态走增量免 rebuild，否则现状全量路径。
  let deep = merge_suffix_eligible(a.events, events_to_merge)
  let merged = a.copy_box_for_merge(deep~)
  match merged.merge_events(events_to_merge) {
    Ok(_) => Ok(merged)
    Err(error) => Err(error)
  }
}

///|
/// E7 合并 dry-run：副本上执行与 merge_three_way 完全同一条合并路径
/// （同 prepare 校验、同 merge_events 实现、同 stateHash 计算），预览将
/// 合入的事件与新增冲突，不落盘——a/b 不变异，结果与实际合并一致。
pub fn merge_three_way_dry_run(
  base : Box,
  a : Box,
  b : Box,
) -> Result[MergePreview, LoomError] {
  let events_to_merge = match merge_three_way_prepare(base, a, b) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let deep = merge_suffix_eligible(a.events, events_to_merge)
  let merged = a.copy_box_for_merge(deep~)
  let report = match merged.merge_events(events_to_merge) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok(merge_preview_from_report(report))
}

///|
/// G1：事件签名改用 HMAC-SHA256（RFC 2104），替代原先
/// `sha256(event + "\u{1f}" + secret)` 的非 MAC 构造——后者存在长度扩展
/// 与混淆密钥拼接的伪造风险。密钥与消息分离：key = utf8(secret)，
/// message = utf8(encode_event(event))。新签名前缀为 `sig:hmac:`。
///
/// 旧 `sig:sha256:` 前缀的签名由 `verify_event` 按旧算法兼容校验，
/// 作为迁移路径（旧盒中已落盘的签名仍可验证；重写事件后即升级为
/// HMAC 签名）。
pub fn sign_event(event : Event, secret : String) -> String {
  let key = utf8_encode(secret)
  let message = utf8_encode(encode_event(event))
  "sig:hmac:" + hex_encode(hmac_sha256(key, message))
}

///|
/// G1 兼容校验：`sig:hmac:` 走 HMAC-SHA256；`sig:sha256:`（旧格式）
/// 按原拼接算法校验，保证迁移期不破坏历史签名。未知前缀一律判伪。
pub fn verify_event(event : Event, signature : String, secret : String) -> Bool {
  if signature.has_prefix("sig:hmac:") {
    signature == sign_event(event, secret)
  } else if signature.has_prefix("sig:sha256:") {
    // 旧迁移路径：原样重算旧算法，逐字节比对。
    signature ==
    "sig:sha256:" + sha256_hex(encode_event(event) + "\u{1f}" + secret)
  } else {
    false
  }
}

///|
/// G1 迁移路径：按旧算法（`sha256(event + "\u{1f}" + secret)`）构造一份
/// `sig:sha256:` 签名。仅用于验证 `verify_event` 能接受历史旧签名——
/// 新事件一律走 `sign_event`（HMAC）。生产路径不应主动调用此函数签发签名。
pub fn legacy_sign_event(event : Event, secret : String) -> String {
  "sig:sha256:" + sha256_hex(encode_event(event) + "\u{1f}" + secret)
}

///|
/// G1 生产接入（旁路签名表）：对盒内全量事件按确定性序逐条用 HMAC-SHA256
/// 签发，拼成 `event_id|sig:hmac:...` 行的 ledger。**纯派生、不入事件流、
/// 不进 canonical、不进 stateHash**——与 integrity ledger 同性质（可重算），
/// 但带密钥，能区分「合法签发者」与「伪造者」（integrity ledger 的自哈希
/// 无密钥，任何人可重算伪造）。密钥由调用方传入，本函数不落盘密钥。
///
/// 签名不签 SecuritySet("sig",...) 类事件本身（本就没有该类事件），
/// 也不签已 compact 进 base 的前缀事件（其事件体不在 events() 内）。
pub fn Box::sign_event_ledger(self : Box, secret : String) -> String {
  let ordered = sorted_events(self.events())
  let lines : Array[String] = []
  for event in ordered {
    lines.push(event.id + "|" + sign_event(event, secret))
  }
  lines.join("\n")
}

///|
/// G1 生产接入（旁路校验）：对照 `sign_event_ledger` 产出的 ledger，逐条
/// 重算 HMAC 并比对。任一行缺失/不匹配即判伪。返回与 integrity 同构的
/// IntegrityReport（tampered_position = ledger 内行序号，1 起）。
pub fn Box::verify_event_signatures(
  self : Box,
  ledger : String,
  secret : String,
) -> IntegrityReport {
  let ordered = sorted_events(self.events())
  let by_id : Map[String, Event] = Map([])
  for event in ordered {
    by_id.set(event.id, event)
  }
  let lines = Array::from_iter(ledger.split("\n"))
  let mut checked = 0
  for index in 0..<lines.length() {
    let line = lines[index].trim()
    if line.is_empty() {
      continue
    }
    let parts = Array::from_iter(line.split("|"))
    // 格式必须是 id|sig:hmac:...（sig 值内不含 '|'）。
    if parts.length() != 2 {
      return {
        ok: false,
        tampered_position: index + 1,
        checked,
        expected_hash: None,
        actual_hash: None,
      }
    }
    let id = parts[0].to_owned()
    let expected = parts[1].to_owned()
    checked = checked + 1
    match by_id.get(id) {
      Some(event) => {
        let actual = sign_event(event, secret)
        if actual != expected {
          return {
            ok: false,
            tampered_position: index + 1,
            checked,
            expected_hash: Some(expected),
            actual_hash: Some(actual),
          }
        }
      }
      None =>
        return {
          ok: false,
          tampered_position: index + 1,
          checked,
          expected_hash: Some(expected),
          actual_hash: None,
        }
    }
  }
  {
    ok: true,
    tampered_position: 0,
    checked,
    expected_hash: None,
    actual_hash: None,
  }
}

///|
pub fn pack_events(events : Array[Event]) -> EventPack {
  let ordered = sorted_events(events)
  let content_parts : Array[String] = []
  let original_parts : Array[String] = []
  for event in ordered {
    content_parts.push(encode_event(event))
    original_parts.push(event_json(event))
  }
  let content = content_parts.join("\n")
  let original = original_parts.join("\n")
  {
    content,
    hash: "sha256:" + sha256_hex(content),
    original_size: original.length(),
    packed_size: content.length(),
  }
}

///|
pub fn unpack_events(pack : EventPack) -> Result[Array[Event], LoomError] {
  let expected = "sha256:" + sha256_hex(pack.content)
  if expected != pack.hash {
    return Err(ImportFailed)
  }
  let events : Array[Event] = []
  for line in pack.content.split("\n") {
    if line.trim().is_empty() {
      continue
    }
    let tokens = split_tokens(line.trim().to_owned())
    if tokens.length() < 4 {
      return Err(ImportFailed)
    }
    let clock = match parse_int(tokens[0]) {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let author = unescape_field(tokens[1])
    let id = unescape_field(tokens[2])
    let kind = match decode_kind(tokens, 3) {
      Some(value) => value
      None => return Err(ImportFailed)
    }
    let event : Event = { id, author, clock, kind, schema_version: 1, }
    if event.id != event.author + "#" + event.clock.to_string() ||
      !valid_event(event) {
      return Err(InvalidEvent)
    }
    events.push(event)
  }
  Ok(events)
}

///|
pub fn Store::merge_three_way(
  self : Store,
  base_id : String,
  a_id : String,
  b_id : String,
) -> Result[Box, LoomError] {
  let base = match self.touch_and_get(base_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let a = match self.touch_and_get(a_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let b = match self.touch_and_get(b_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  merge_three_way(base, a, b)
}

///|
pub fn Store::set_merge_strategy(
  self : Store,
  task_id : String,
  field : String,
  strategy : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_merge_strategy(field, strategy)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::increment(
  self : Store,
  task_id : String,
  counter : String,
  amount? : Int32,
) -> Result[Array[Event], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.increment(counter, amount?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::merge_candidates(
  self : Store,
  task_id : String,
  field : String,
) -> Result[Array[CandidateView], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.merge_candidates(field)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::version_vector(
  self : Store,
  task_id : String,
) -> Result[Array[VersionEntry], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.version_vector())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::delta_sync(
  self : Store,
  task_id : String,
  vector : Array[VersionEntry],
) -> Result[Array[Event], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.delta_sync(vector))
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::conflict_log(
  self : Store,
  task_id : String,
) -> Result[Array[ConflictEntry], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.conflict_log())
    None => Err(TaskNotFound)
  }
}

///|
/// E5 合并冲突可观测：冲突统计 + 解决建议（按 key 字典序确定性输出）。
/// field 冲突（未设显式策略 / lww）建议 merge strategy；fact 冲突建议用
/// retract 显式失效。经 E3 缓存，重复调用 O(冲突数)。
pub fn Box::conflict_stats(self : Box) -> ConflictStats {
  let conflicts = self.conflict_log()
  let field_count : Map[String, Int32] = Map([])
  let fact_count : Map[String, Int32] = Map([])
  let mut fields = 0
  let mut facts = 0
  for entry in conflicts {
    match entry.kind {
      "field" => {
        fields = fields + 1
        let current = match field_count.get(entry.key) {
          Some(value) => value
          None => 0
        }
        field_count.set(entry.key, current + 1)
      }
      _ => {
        facts = facts + 1
        let current = match fact_count.get(entry.key) {
          Some(value) => value
          None => 0
        }
        fact_count.set(entry.key, current + 1)
      }
    }
  }
  let suggestions : Array[String] = []
  for key in sorted_keys(field_count) {
    let strategy = self.merge_strategies.get(key)
    let unmanaged = match strategy {
      Some(value) => value == "lww"
      None => true
    }
    if unmanaged {
      match field_count.get(key) {
        Some(count) =>
          suggestions.push(
            "field '\{key}': \{count} conflicting writes — consider " +
            "set_merge_strategy(\"\{key}\", \"mvr\"|\"or-set\"|\"counter\")",
          )
        None => ()
      }
    }
  }
  for key in sorted_keys(fact_count) {
    match fact_count.get(key) {
      Some(count) =>
        suggestions.push(
          "fact '\{key}': \{count} rewrites (last write wins) — " +
          "prefer retract_fact for explicit invalidation",
        )
      None => ()
    }
  }
  {
    total: conflicts.length(),
    field_conflicts: fields,
    fact_conflicts: facts,
    suggestions,
  }
}

///|
/// E7 二元合并 dry-run：对应 merge_boxes/merge_to_box 的 copy 语义——
/// 副本上执行同一条合并路径，预览将合入的事件与新增冲突，不落盘。
/// 二元合并无共同祖先参照，compact 源保持拒绝（与 merge_boxes 同语义）。
pub fn Box::merge_dry_run(
  self : Box,
  source : Box,
) -> Result[MergePreview, LoomError] {
  if self.template != source.template {
    return Err(TemplateMismatch)
  }
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if self.base is Some(_) || source.base is Some(_) {
    return Err(CompactedSource)
  }
  let events_to_merge = if self.task_id != source.task_id {
    // 跨 taskId 合并：改写 source 事件里的 task kind 字段归 self
    source.events.map(fn(e) {
      rewrite_event_for_task(e, source.task_id, self.task_id)
    })
  } else {
    source.events
  }
  let deep = merge_suffix_eligible(self.events, events_to_merge)
  let merged = self.copy_box_for_merge(deep~)
  let report = match merged.merge_events(events_to_merge) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  Ok(merge_preview_from_report(report))
}

///|
pub fn Store::merge_three_way_dry_run(
  self : Store,
  base_id : String,
  a_id : String,
  b_id : String,
) -> Result[MergePreview, LoomError] {
  let base = match self.touch_and_get(base_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let a = match self.touch_and_get(a_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let b = match self.touch_and_get(b_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  merge_three_way_dry_run(base, a, b)
}

///|
pub fn Store::merge_dry_run(
  self : Store,
  task_id : String,
  source_id : String,
) -> Result[MergePreview, LoomError] {
  let target = match self.touch_and_get(task_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let source = match self.touch_and_get(source_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  target.merge_dry_run(source)
}

// ── E4 同步协议：版本向量 + delta 打包为可传输消息 ──

///|
/// E4 响应端构造同步消息：相对请求向量的 delta（delta_sync 过滤 clock >
/// 请求基线）+ 自身最新版本向量 + 事件内容哈希。request_vector 传空数组
/// = 全量同步（首同步）。与 sync_apply 配对：两端仅交换 delta 即收敛。
pub fn Box::sync_respond(
  self : Box,
  request_vector : Array[VersionEntry],
) -> SyncMessage {
  let events = self.delta_sync(request_vector)
  {
    task_id: self.task_id,
    vector: self.version_vector(),
    events,
    hash: pack_events(events).hash,
  }
}

///|
/// E4 接收端应用同步消息：task 匹配 + 内容哈希校验 + delta/base 重叠防护
/// （compact 目标的 base.clock 之下事件 = 向量协议违约，拒绝——防 base 段
/// 事件重放双计）后 merge_events（id 去重幂等：重复 apply 同消息
/// added=0、stateHash 不变）。
pub fn Box::sync_apply(
  self : Box,
  msg : SyncMessage,
) -> Result[MergeReport, LoomError] {
  if msg.task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if pack_events(msg.events).hash != msg.hash {
    return Err(ImportFailed)
  }
  match self.base {
    Some(base) =>
      for event in msg.events {
        if event.clock <= base.clock {
          return Err(ImportFailed)
        }
      }
    None => ()
  }
  self.merge_events(msg.events)
}

///|
/// E4 消息编码（文本行协议，跨进程/跨机器可传输；| 分隔 + 字段百分号
/// 转义，与 LOOMDB1 快照同风格）：
///   LOOMSYNC1|<escaped task_id>
///   vv|<escaped agent>|<clock>
///   event|<encode_event>
///   hash|<完整性哈希>
pub fn SyncMessage::encode(self : SyncMessage) -> String {
  let lines : Array[String] = []
  lines.push("LOOMSYNC1|" + escape_field(self.task_id))
  for entry in self.vector {
    lines.push(
      "vv|" + escape_field(entry.agent) + "|" + entry.clock.to_string(),
    )
  }
  for event in self.events {
    lines.push("event|" + encode_event(event))
  }
  lines.push("hash|" + self.hash)
  lines.join("\n")
}

///|
/// E4 消息解码：对称解析 + 事件合法性（id == author#clock、valid_event）
/// + 内容哈希校验。解析失败/非法事件/篡改一律 ImportFailed（模糊输入
/// 不 panic，K3 风格）。
pub fn sync_message_decode(text : String) -> Result[SyncMessage, LoomError] {
  let lines = Array::from_iter(text.split("\n"))
  if lines.length() < 2 {
    return Err(ImportFailed)
  }
  let header = split_tokens(lines[0].to_owned())
  if header.length() != 2 || header[0] != "LOOMSYNC1" {
    return Err(ImportFailed)
  }
  let task_id = unescape_field(header[1])
  let vector : Array[VersionEntry] = []
  let events : Array[Event] = []
  let mut hash = ""
  for index in 1..<lines.length() {
    let line = lines[index].trim().to_owned()
    if line.is_empty() {
      continue
    }
    let tokens = split_tokens(line)
    if tokens[0] == "vv" {
      if tokens.length() != 3 {
        return Err(ImportFailed)
      }
      let clock = match parse_int(tokens[2]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      vector.push({ agent: unescape_field(tokens[1]), clock, })
    } else if tokens[0] == "event" {
      if tokens.length() < 5 {
        return Err(ImportFailed)
      }
      let clock = match parse_int(tokens[1]) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let author = unescape_field(tokens[2])
      let id = unescape_field(tokens[3])
      let kind = match decode_kind(tokens, 4) {
        Some(value) => value
        None => return Err(ImportFailed)
      }
      let event : Event = { id, author, clock, kind, schema_version: 1, }
      if event.id != event.author + "#" + event.clock.to_string() ||
        !valid_event(event) {
        return Err(InvalidEvent)
      }
      events.push(event)
    } else if tokens[0] == "hash" {
      if tokens.length() != 2 {
        return Err(ImportFailed)
      }
      hash = tokens[1]
    } else {
      return Err(ImportFailed)
    }
  }
  if hash.is_empty() {
    return Err(ImportFailed)
  }
  let msg : SyncMessage = { task_id, vector, events, hash, }
  if pack_events(msg.events).hash != msg.hash {
    return Err(ImportFailed)
  }
  Ok(msg)
}

///|
pub fn Store::sync_respond(
  self : Store,
  task_id : String,
  request_vector : Array[VersionEntry],
) -> Result[SyncMessage, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.sync_respond(request_vector))
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::sync_apply(
  self : Store,
  task_id : String,
  msg : SyncMessage,
) -> Result[MergeReport, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.sync_apply(msg)
    None => Err(TaskNotFound)
  }
}
