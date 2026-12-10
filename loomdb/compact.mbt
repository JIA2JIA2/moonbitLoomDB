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
  // P2-9：三次 rebuild → 两次。原流程为 prefix_box（独立盒归约前缀态产
  // new_base）→ check（独立盒验证切分 hash）→ self.rebuild()（同 check 输入
  // 的重复归约）——check 与 self 的输入完全相同（同 base/events/task/agent），
  // 归约结果必然一致，重复跑一遍。现由 self 直接做前缀归约（省 prefix_box）
  // 并在其派生状态上构造 new_base，suffix 归约后验证 hash——失败回滚完整
  // 状态（old_base/old_events 引用 + rebuild 重归约，确定性归约保证恢复）。
  // clock 为分配计数器（max(全部事件)），归约过程不动、无需回滚。
  let old_base = self.base
  let old_events = self.events
  self.base = old_base
  let prefix : Array[Event] = []
  for index in 0..<prefix_count {
    prefix.push(ordered[index])
  }
  self.events = prefix
  self.rebuild()
  let new_base : BoxBase = {
    events_dropped: dropped_before + prefix_count,
    last_event_id: ordered[prefix_count - 1].id,
    clock: ordered[prefix_count - 1].clock,
    vectors: copy_vectors(self.vectors),
    facts: copy_facts(self.facts),
    tasks: copy_tasks(self.tasks),
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations: copy_observations(self.observations),
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies: copy_policies(self.policies),
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
  let suffix : Array[Event] = []
  for index in prefix_count..<ordered.length() {
    suffix.push(ordered[index])
  }
  self.base = Some(new_base)
  self.events = suffix
  self.rebuild()
  if self.state_hash() != before_hash {
    // 切分验证失败：完整回滚（确定性归约保证 old_base+old_events 重归约
    // 恢复原状态），语义与原独立 check 盒验证一致。
    self.base = old_base
    self.events = old_events
    self.rebuild()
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
  let box = match self.boxes.get(task_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  box.compact(at?)
}
