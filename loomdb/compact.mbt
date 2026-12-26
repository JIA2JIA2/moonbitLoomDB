///|
pub fn Box::compact(
  self : Box,
  at? : String,
) -> Result[CompactReport, LoomError] {
  let before_hash = self.state_hash()
  let dropped_before = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  let (ordered, _, _) = self.build_event_index()
  let mut prefix_count = 0
  match at {
    Some(value) =>
      match parse_snapshot_at(value) {
        Some(position) =>
          if position <= dropped_before ||
            position > dropped_before + ordered.length() {
            return Err(UnknownEvent)
          } else {
            prefix_count = position - dropped_before
          }
        None => {
          let mut index = 0
          let mut found = false
          for event in ordered {
            if event.id == value {
              found = true
              break
            }
            index = index + 1
          }
          if !found {
            return Err(UnknownEvent)
          }
          prefix_count = index + 1
        }
      }
    None => prefix_count = ordered.length()
  }
  let old_base = self.base
  let old_last_id = match old_base {
    Some(base) => base.last_event_id
    None => ""
  }
  if prefix_count == 0 {
    return Ok({
      task_id: self.task_id,
      at: old_last_id,
      removed: 0,
      kept: ordered.length(),
      stored_event_count: ordered.length(),
      event_count: dropped_before + ordered.length(),
      state_hash: before_hash,
    })
  }
  let old_base = self.base
  let old_events = self.events
  // B5：prefix_box 独立归约 + 消除 rebuild #2。
  // 现状（P2-9 后）为两次 rebuild：#1 由 self 重放 prefix 产 new_base（此
  // 过程 clear 派生状态），#2 由 self 重放 suffix 重建最终状态——**#2 的
  // 产出 == 主盒原有派生状态**（replay(new_base ++ suffix) == replay(base
  // ++ ordered)，compact 的 hash 不变契约正是此等价）——#2 是对已有状态的
  // 纯冗余重算。改为：prefix_box 独立归约（主盒派生状态全程不被碰——hash/
  // 搜索/范围/行缓存锚全部保留，state_hash() 缓存命中 O(1)），new_base 构
  // 造后主盒仅切换 events/base；#2 的 suffix 重放与 O(N) base copy 全部消除。
  let prefix : Array[Event] = []
  for index in 0..<prefix_count {
    prefix.push(ordered[index])
  }
  let prefix_box = new_box(self.task_id, self.agent_id)
  prefix_box.now = self.now
  prefix_box.base = match old_base {
    Some(base) => Some(base.copy())
    None => None
  }
  prefix_box.events = prefix
  prefix_box.clock = ordered[prefix_count - 1].clock
  prefix_box.rebuild()
  let new_base : BoxBase = {
    events_dropped: dropped_before + prefix_count,
    last_event_id: ordered[prefix_count - 1].id,
    clock: ordered[prefix_count - 1].clock,
    vectors: copy_vectors(prefix_box.vectors),
    facts: copy_facts(prefix_box.facts),
    tasks: copy_tasks(prefix_box.tasks),
    decisions: copy_decisions(prefix_box.decisions),
    decision_ids: prefix_box.decision_ids.copy(),
    observations: copy_observations(prefix_box.observations),
    observation_ids: prefix_box.observation_ids.copy(),
    artifacts: copy_artifacts(prefix_box.artifacts),
    artifact_ids: prefix_box.artifact_ids.copy(),
    policies: copy_policies(prefix_box.policies),
    actions: copy_actions(prefix_box.actions),
    action_ids: prefix_box.action_ids.copy(),
    merge_strategies: copy_strategies(prefix_box.merge_strategies),
    permissions: copy_strategies(prefix_box.permissions),
    field_visibility: copy_bool_map(prefix_box.field_visibility),
    sensitive_fields: copy_bool_map(prefix_box.sensitive_fields),
    integrity_ledger: prefix_box.integrity_ledger,
    dependencies: copy_dependencies(prefix_box.dependencies),
  }
  let suffix : Array[Event] = []
  for index in prefix_count..<ordered.length() {
    suffix.push(ordered[index])
  }
  // 主盒仅切换事件视图与 base：派生状态 = replay(base ++ ordered) 与
  // replay(new_base ++ suffix) 数学等价，无需任何重算；事件序变化使
  // event_index 缓存失效（position 基于 events 数组）。
  self.base = Some(new_base)
  self.events = suffix
  self.event_index_cache = None
  // B5 切换路径不走 rebuild → invalidate_caches 不执行，依赖 events 视图
  // 的缓存须显式失效：
  //   - asof_cursor（B6）：(count, prefix_box) 是旧序下标语义，dropped 变化
  //     后 count 与新序错位（同 count 对应不同物理前缀 → 错误快照命中）
  //   - conflict_log_cache（E3）：全扫语义只覆盖 delta 段——吸收段的冲突
  //     条目按「未读先 compact」路径的对齐语义丢弃，清缓存惰性重建
  //   - agent_clocks_cache（E2）：author max clock 值层面等价（吸收不改
  //     clock 值），但 base 段并入需重建时才生效——惰性重建保证一致
  self.asof_cursor = None
  self.conflict_log_cache = None
  self.agent_clocks_cache = None

  if self.state_hash() != before_hash {
    // 切分验证失败：回滚——prefix_box 独立归约保证主盒派生状态全程未被
    // 碰，撤 base/events 切换引用即可完整恢复（无重算）。
    self.base = old_base
    self.events = old_events
    self.event_index_cache = None
    return Err(InvalidEvent)
  }
  Ok({
    task_id: self.task_id,
    at: ordered[prefix_count - 1].id,
    removed: prefix_count,
    kept: suffix.length(),
    stored_event_count: suffix.length(),
    event_count: dropped_before + prefix_count + suffix.length(),
    state_hash: before_hash,
  })
}

///|
pub fn Store::compact(
  self : Store,
  task_id : String,
  at? : String,
) -> Result[CompactReport, LoomError] {
  let box = match self.touch_and_get(task_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  box.compact(at?)
}
