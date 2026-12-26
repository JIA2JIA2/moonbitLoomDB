///|
fn parse_snapshot_at(at : String) -> Int32? {
  if at.length() < 2 {
    return None
  }
  let first = match at.get_char(0) {
    Some(char) => char
    None => return None
  }
  if first != 'E' {
    return None
  }
  match parse_int(at[1:].to_owned()) {
    Some(index) => if index > 0 { Some(index) } else { None }
    None => None
  }
}

///|
fn snapshot_from_box(box : Box, at : String, position : Int32) -> BoxSnapshot {
  {
    task_id: box.task_id,
    at,
    position,
    event_count: box.event_count(),
    state_hash: box.state_hash(),
    content: box.export_text(),
  }
}

///|
/// B6 asOf 游标续放：把 ordered[base_count..target_count] 逐事件追加到前缀盒
/// （直接 apply_one_event，免 rebuild 全量重建），收尾与 rebuild_inner /
/// apply_events_incremental 完全对齐（编号规范化 → ids 排序 → 引用重写 →
/// replayed 维护 → 缓存失效）。前缀盒事件与续放段共同构成 ordered
/// [0..target_count] 按 compare_event 的全序——续放含同 clock 跨 author
/// （序由 compare_event 次键保证，不走 apply_events_incremental 的
/// clock > baseline 守卫）→ 与全量 replay 的逐事件 apply 序列完全一致
/// → 派生状态逐字段一致 → state_hash/content 逐字节一致（B6 wbtest 对照）。
fn asof_extend_prefix_box(
  prefix_box : Box,
  ordered : Array[Event],
  base_count : Int32,
  target_count : Int32,
) -> Unit {
  let mut offset = base_count
  while offset < target_count {
    let event = ordered[offset]
    prefix_box.events.push(event)
    prefix_box.apply_one_event(event)
    if event.clock > prefix_box.clock {
      prefix_box.clock = event.clock
    }
    offset = offset + 1
  }
  prefix_box.normalize_observation_ids()
  prefix_box.decision_ids.sort_by(compare_storage_key)
  prefix_box.artifact_ids.sort_by(compare_storage_key)
  prefix_box.action_ids.sort_by(compare_storage_key)
  prefix_box.rewrite_references()
  prefix_box.replayed_clock = prefix_box.clock
  prefix_box.replayed_count = prefix_box.events.length()
  prefix_box.invalidate_caches()
}

///|
pub fn Box::snapshot_at(
  self : Box,
  at : String,
) -> Result[BoxSnapshot, LoomError] {
  let (ordered, _, dropped) = self.build_event_index()
  // 解析目标前缀长度（count = ordered 前 count 条事件构成前缀态）
  let target_count : Int32 = match parse_snapshot_at(at) {
    Some(index) => {
      if index <= dropped || index > dropped + ordered.length() {
        return Err(UnknownEvent)
      }
      index - dropped
    }
    None => {
      let mut found = -1
      for offset in 0..<ordered.length() {
        if ordered[offset].id == at {
          found = offset + 1
          break
        }
      }
      if found < 0 {
        return Err(UnknownEvent)
      }
      found
    }
  }
  let position = dropped + target_count
  let event_id = ordered[target_count - 1].id
  // B6：at 对齐当前末位（prefix == 全部事件）时，prefix 状态 == 主盒状态
  // （events/base/now/template/slots 全同，hash/content 逐字节一致）——快照
  // 直接从主盒构造，零重放零拷贝。diff 的 to=当前末位、history 的 E{末位}
  // 为常态命中。末位不落游标（主盒不可被游标持有续放）。
  if target_count == ordered.length() {
    return Ok(snapshot_from_box(self, event_id, position))
  }
  // B6 asOf 重放游标：历史中点的前缀状态提取必须重放（LWW 覆盖不可逆，
  // 语义必需），但重复/序列查询无需每次全量重放——
  //   同时点重复查询：游标盒即目标前缀态，零重放；
  //   顺序/递增查询：O(增量) 续放（asof_extend_prefix_box）；
  //   倒退查询：游标不可倒放，走下方全量重建并换新游标。
  // 游标为纯缓存（写路径 invalidate_caches/incremental_update_caches 清空），
  // 前缀盒独立于主盒，续放不触碰主盒状态。
  match self.asof_cursor {
    Some((cursor_count, cursor_box)) => {
      if cursor_count == target_count {
        return Ok(snapshot_from_box(cursor_box, event_id, position))
      }
      if cursor_count < target_count {
        asof_extend_prefix_box(cursor_box, ordered, cursor_count, target_count)
        self.asof_cursor = Some((target_count, cursor_box))
        return Ok(snapshot_from_box(cursor_box, event_id, position))
      }
    }
    None => ()
  }
  let prefix_box = new_box(self.task_id, self.agent_id)
  prefix_box.template = self.template
  prefix_box.slots = self.slots.copy()
  // P2-9：base 只读共享（省 O(base) copy）——prefix_box 是临时盒，其操作
  // （rebuild 归约/export_text/state_hash）对 base 全程只读（rebuild 的
  // base 遍历/rebuild_entity_indexes/export_base_text 均无 mutate），与
  // compact 的 old_base 共享同模式（df6a329）。rebuild 本身语义必要
  // （snapshot 的 hash/content 依赖前缀归约态——canonical 基于派生状态，
  // 事件集无法直接算），不可省略。
  prefix_box.base = match self.base {
    Some(base) => Some(base)
    None => None
  }
  prefix_box.now = self.now
  prefix_box.events = []
  for offset in 0..<target_count {
    prefix_box.events.push(ordered[offset])
  }
  prefix_box.clock = ordered[target_count - 1].clock
  prefix_box.rebuild()
  self.asof_cursor = Some((target_count, prefix_box))
  Ok(snapshot_from_box(prefix_box, event_id, position))
}

///|
pub fn Store::snapshot(
  self : Store,
  task_id : String,
  at? : String,
) -> Result[BoxSnapshot, LoomError] {
  let box = match self.touch_and_get(task_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  match at {
    Some(value) => box.snapshot_at(value)
    None => {
      let ordered = sorted_events(box.events)
      let position = box.event_count()
      let event_id = if ordered.length() > 0 {
        ordered[ordered.length() - 1].id
      } else {
        match box.base {
          Some(base) => base.last_event_id
          None => ""
        }
      }
      Ok(snapshot_from_box(box, event_id, position))
    }
  }
}

///|
pub fn BoxSnapshot::restore(
  self : BoxSnapshot,
  agent_id? : String,
) -> Result[Box, LoomError] {
  let agent = agent_id.unwrap_or("agent:local")
  let box = match restore_snapshot(self.content, agent) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  if box.task_id != self.task_id ||
    box.event_count() != self.event_count ||
    box.state_hash() != self.state_hash {
    return Err(ImportFailed)
  }
  Ok(box)
}
