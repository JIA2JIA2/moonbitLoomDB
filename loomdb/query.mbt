///|
fn Box::field_state(
  self : Box,
  task_id : String,
  field : String,
) -> FieldState? {
  match self.tasks.get(task_id) {
    Some(fields) => fields.get(field)
    None => None
  }
}

///|
fn Box::status_of(self : Box, task_id : String) -> String {
  match self.field_state(task_id, "status") {
    Some(state) =>
      // 完成保护（v1.4 验收「无关成功不能将任务判为完成」）：存在未解决
      // 失败观测时，显式 done 不能把任务判为完成，回落 blocked 供
      // blockers()/next() 继续驱动修复。失败经 retract_observation 撤回
      // 或同 author 同 tool 复测成功（事件日志仍可追溯）后，done 恢复
      // 生效。规则对称且确定性：单盒与合并语义一致，同事件集重放结果
      // 不变。
      if state.value == "done" && self.has_unresolved_failure(task_id) {
        "blocked"
      } else {
        state.value
      }
    None =>
      if self.has_unresolved_failure(task_id) {
        "blocked"
      } else {
        "open"
      }
  }
}

///|
/// 未解决失败观测：存在失败观测，且未被 retract 撤回、其后（事件全序）
/// 也没有同工具的成功观测复测解决。事件全序在 rebuild 末尾写回
/// self.events（同一事件集顺序确定且与合并方向无关），因此解决判定
/// 对称、确定性、重放稳定；「修复后回写同工具成功观测」无论出自哪个
/// 作者（真实协作闭环：Executor 修复 Planner 发现的失败）都能解除阻塞，
/// 而不同工具的成功不计入——无关成功不遮失败（v1.4 验收 4）。
/// 观测存储键定位事件的三条路径：事件坐标 event.id 直取；消解键
/// author#o{clock} 还原 author#clock；旧数据兼容键 o{clock}（compact
/// 基座以逻辑编号为键，无作者信息）以事件 payload 的原始编号唯一命中
/// 定位——同 origin 多条（编号碰撞消解场景）视为歧义，保守按未解决。
fn Box::has_unresolved_failure(self : Box, task_id : String) -> Bool {
  let positions : Map[String, Int32] = Map([])
  let origins : Map[String, Int32?] = Map([])
  for index in 0..<self.events.length() {
    let event = self.events[index]
    if !positions.contains(event.id) {
      positions.set(event.id, index)
    }
    match event.kind {
      ObservationAdded(origin, _, _, _, _, _) =>
        if origins.contains(origin) {
          origins.set(origin, None)
        } else {
          origins.set(origin, Some(index))
        }
      _ => ()
    }
  }
  fn event_position(key : String) -> Int32? {
    match positions.get(key) {
      Some(position) => return Some(position)
      None => ()
    }
    let parts = Array::from_iter(key.split("#"))
    if parts.length() == 2 {
      let segment = parts[1].to_owned()
      if segment.has_prefix("o") {
        match parse_int(segment[1:].to_owned()) {
          Some(clock) =>
            match positions.get(parts[0].to_owned() + "#" + clock.to_string()) {
              Some(position) => return Some(position)
              None => ()
            }
          None => ()
        }
      }
    }
    if parts.length() == 1 && key.has_prefix("o") {
      match origins.get(key) {
        Some(position) => return position
        None => ()
      }
    }
    None
  }
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(observation) =>
        if observation.task_id == task_id && failed_status(observation.status) {
          match event_position(id) {
            Some(failed_at) => {
              let mut resolved = false
              for other in self.observation_ids {
                match self.observations.get(other) {
                  Some(check) =>
                    if check.task_id == task_id &&
                      check.tool == observation.tool &&
                      !failed_status(check.status) {
                      match event_position(other) {
                        Some(later) => if later > failed_at { resolved = true }
                        None => ()
                      }
                    }
                  None => ()
                }
              }
              if !resolved {
                return true
              }
            }
            None => {
              // 事件序证据不可得（事件已随 compact 归入 base）：观测键
              // 本身仍含作者与时钟（author#clock / author#o{clock}）——
              // 同作者下 clock 序=事件序（Lamport 单调），据此判定复测
              // 解决；跨作者时钟因 fork 后并行不可比，保守不判。
              let fail_coords = observation_key_coords(id)
              let mut resolved = false
              for other in self.observation_ids {
                match self.observations.get(other) {
                  Some(check) =>
                    if check.task_id == task_id &&
                      check.tool == observation.tool &&
                      !failed_status(check.status) {
                      match (fail_coords, observation_key_coords(other)) {
                        (
                          Some((fail_author, fail_clock)),
                          Some((other_author, other_clock)),
                        ) =>
                          if other_author == fail_author &&
                            other_clock > fail_clock {
                            resolved = true
                          }
                        _ => ()
                      }
                    }
                  None => ()
                }
              }
              // 真旧逻辑编号键（o{clock}，无作者信息）：键时钟序仅在双方
              // 同为旧键形态时可比（同基座 clock 序=事件序）。
              if !resolved && is_legacy_observation_key(id) {
                let fail_clock = legacy_observation_clock(id)
                for other in self.observation_ids {
                  match self.observations.get(other) {
                    Some(check) =>
                      if check.task_id == task_id &&
                        check.tool == observation.tool &&
                        !failed_status(check.status) &&
                        is_legacy_observation_key(other) &&
                        legacy_observation_clock(other) > fail_clock {
                        resolved = true
                      }
                    None => ()
                  }
                }
              }
              if !resolved {
                return true
              }
            }
          }
        }
      None => ()
    }
  }
  false
}

///|
/// 旧逻辑编号键判定：o{clock} 形态（compact 基座以逻辑编号为观测键，
/// 无作者信息、无事件坐标）。
fn is_legacy_observation_key(key : String) -> Bool {
  !key.contains("#") && key.has_prefix("o")
}

///|
/// 旧逻辑编号键的时钟：去掉 "o" 前缀后的数字。
fn legacy_observation_clock(key : String) -> Int32 {
  match parse_int(key[1:].to_owned()) {
    Some(value) => value
    None => 0
  }
}

///|
/// 观测键的作者与时钟：事件坐标 author#clock 与消解键 author#o{clock}
/// 均可解析（观测键中事件已归入 base 时序证据仍留存于键内）；旧逻辑
/// 编号键 o{clock} 无作者信息，返回 None。
fn observation_key_coords(key : String) -> (String, Int32)? {
  let parts = Array::from_iter(key.split("#"))
  if parts.length() == 2 {
    let segment = parts[1].to_owned()
    if segment.has_prefix("o") {
      match parse_int(segment[1:].to_owned()) {
        Some(clock) => return Some((parts[0].to_owned(), clock))
        None => ()
      }
    } else {
      match parse_int(segment) {
        Some(clock) => return Some((parts[0].to_owned(), clock))
        None => ()
      }
    }
  }
  None
}

///|
fn DecisionState::view(self : DecisionState) -> DecisionView {
  {
    id: self.id,
    question: self.question,
    choice: self.choice,
    rationale: self.rationale,
    supersedes: self.supersedes,
    superseded_by: self.superseded_by,
    depends_on: self.depends_on.copy(),
  }
}

///|
fn observation_text(summary : String, output_ref : String?) -> String {
  match output_ref {
    Some(value) => summary + " (output: " + value + ")"
    None => summary
  }
}

///|
fn ObservationState::view(self : ObservationState) -> ObservationView {
  {
    id: self.id,
    tool: self.tool,
    status: self.status,
    summary: self.summary,
    task_id: self.task_id,
    output_ref: self.output_ref,
  }
}

///|
fn ArtifactState::view(self : ArtifactState) -> ArtifactView {
  {
    id: self.id,
    name: self.name,
    uri: self.uri,
    content_hash: self.content_hash,
  }
}

///|
fn PolicyState::view(self : PolicyState) -> PolicyView {
  {
    scope: self.scope,
    key: self.key,
    value: self.value,
    enabled: self.enabled,
  }
}

///|
fn Box::policy_for(self : Box, task_id : String, key : String) -> PolicyState? {
  let task_scope = "task:" + task_id
  match self.policies.get(policy_storage_key(task_scope, key)) {
    Some(policy) => return Some(policy)
    None => ()
  }
  self.policies.get(policy_storage_key("box", key))
}

///|
pub fn Box::list_policies(self : Box) -> Array[PolicyView] {
  let views : Array[PolicyView] = []
  for storage_key in sorted_keys(self.policies) {
    match self.policies.get(storage_key) {
      Some(policy) => views.push(policy.view())
      None => ()
    }
  }
  views
}

///|
fn FactState::valid_at(self : FactState, as_of : String) -> Bool {
  let after_start = match self.valid_from {
    Some(value) => value <= as_of
    None => true
  }
  let before_end = match self.valid_to {
    Some(value) => as_of <= value
    None => true
  }
  after_start && before_end
}

///|
fn confidence_display(confidence : Double?) -> String? {
  match confidence {
    Some(value) => Some((value * 100.0 + 0.5).to_int().to_string() + "%")
    None => None
  }
}

///|
fn fact_key(view : FactView) -> String {
  view.subject + "\u{1f}" + view.predicate
}

///|
fn compare_fact_confidence(a : FactView, b : FactView) -> Int32 {
  let left = match a.confidence {
    Some(value) => value
    None => -1.0
  }
  let right = match b.confidence {
    Some(value) => value
    None => -1.0
  }
  if left > right {
    -1
  } else if left < right {
    1
  } else {
    fact_key(a).compare(fact_key(b))
  }
}

///|
fn Box::dependency_views(self : Box) -> Array[DependencyView] {
  if self.dependencies.is_empty() {
    return []
  }
  let idx = self.build_reference_index()
  let views : Array[DependencyView] = []
  for key in self.dependencies.keys() {
    match self.dependencies.get(key) {
      Some(state) => {
        let display = resolve_typed_reference(
          idx.observation_candidates,
          idx.observation_display,
          idx.decision_candidates,
          idx.decision_display,
          idx.artifact_candidates,
          idx.artifact_display,
          idx.action_candidates,
          idx.action_display,
          key,
          storage_key_author(state.event_id),
        )
        let value = if display == "" { key } else { display }
        views.push({ dependency: value, event_id: state.event_id, })
      }
      None => ()
    }
  }
  views.sort_by(fn(a, b) { a.dependency.compare(b.dependency) })
  views
}

///|
fn Box::fact_views(
  self : Box,
  as_of : String,
  sort_order : String,
) -> Array[FactView] {
  let entries = self.facts.to_array()
  entries.sort_by(fn(a, b) { a.0.compare(b.0) })
  let views : Array[FactView] = []
  for entry in entries {
    let (key, state) = entry
    let parts = Array::from_iter(key.split("\u{1f}"))
    if parts.length() == 2 && !state.retracted && state.valid_at(as_of) {
      views.push({
        subject: parts[0].to_owned(),
        predicate: parts[1].to_owned(),
        object: state.object,
        event_id: state.event_id,
        clock: event_clock_of(state.event_id),
        valid_from: state.valid_from,
        valid_to: state.valid_to,
        source: state.source,
        confidence: state.confidence,
        confidence_display: confidence_display(state.confidence),
      })
    }
  }
  if sort_order == "confidence" {
    views.sort_by(compare_fact_confidence)
  }
  views
}

///|
/// P2-11：event_id（"agent#clock"）的 clock 段解析——agent_id 不含 #
/// （valid_agent_id 校验），单 # 定界；解析失败防御 0。
fn event_clock_of(event_id : String) -> Int32 {
  let parts = Array::from_iter(event_id.split("#"))
  if parts.length() >= 2 {
    match parse_int(parts[parts.length() - 1].to_owned()) {
      Some(value) => return value
      None => ()
    }
  }
  0
}

///|
/// P2-11 字段级范围索引条目：valid_from 为排序键（None → ""，字典序最前；
/// 范围过滤时字段缺失语义对齐 query 字段过滤——有约束端存在则 None 不
/// 匹配），过滤维度 = valid_to（None=无终点直通，对齐 valid_at）/
/// confidence（None=-1.0，对齐 compare_fact_confidence）/ clock。
struct FactRangeEntry {
  valid_from_key : String
  key : String
  valid_to : String?
  confidence : Double?
  clock : Int32
}

///|
/// 范围索引：按 valid_from 升序的条目数组——invalidate 后惰性重建
/// （同 inverted_index 缓存模式），retracted 事实不入索引。
fn Box::fact_range_index(self : Box) -> Array[FactRangeEntry] {
  match self.fact_range_index_cache {
    Some(cached) => cached
    None => {
      let entries : Array[FactRangeEntry] = []
      for entry in self.facts.to_array() {
        let (key, state) = entry
        if !state.retracted {
          entries.push({
            valid_from_key: match state.valid_from {
              Some(value) => value
              None => ""
            },
            key,
            valid_to: state.valid_to,
            confidence: state.confidence,
            clock: event_clock_of(state.event_id),
          })
        }
      }
      entries.sort_by(fn(a, b) { a.valid_from_key.compare(b.valid_from_key) })
      self.fact_range_index_cache = Some(entries)
      entries
    }
  }
}

///|
/// 四维度范围过滤（双端闭区间）：valid_from 的字段缺失语义对齐 query
/// 字段过滤（有约束端存在则 None 不匹配）；valid_to None=无终点直通
/// （对齐 valid_at）；confidence None=-1.0 直通值域（对齐 compare_fact_
/// confidence 排序语义——confidence_min>0 时无置信度事实不命中）。
fn fact_range_matches(entry : FactRangeEntry, range : FactRange) -> Bool {
  match range.valid_from_from {
    Some(from) =>
      match entry.valid_from_key {
        "" => return false
        value => if value.compare(from) < 0 { return false }
      }
    None => ()
  }
  match range.valid_from_to {
    Some(to) =>
      match entry.valid_from_key {
        "" => return false
        value => if value.compare(to) > 0 { return false }
      }
    None => ()
  }
  // valid_to 的字段缺失语义与 valid_from 同构：字段值范围查询（valid_to ∈
  // [X,Y]）中 None（永续/无到期时间）在有约束端不匹配——对齐 query 字段
  // 过滤先例（fields.get None→false），而非 valid_at 的直通语义（那是
  // 时间窗判定，与字段值范围查询是两个维度）。
  match range.valid_to_from {
    Some(from) =>
      match entry.valid_to {
        Some(value) => if value.compare(from) < 0 { return false }
        None => return false
      }
    None => ()
  }
  match range.valid_to_to {
    Some(to) =>
      match entry.valid_to {
        Some(value) => if value.compare(to) > 0 { return false }
        None => return false
      }
    None => ()
  }
  let confidence = match entry.confidence {
    Some(value) => value
    None => -1.0
  }
  match range.confidence_min {
    Some(min) => if confidence < min { return false }
    None => ()
  }
  match range.confidence_max {
    Some(max) => if confidence > max { return false }
    None => ()
  }
  match range.clock_from {
    Some(from) => if entry.clock < from { return false }
    None => ()
  }
  match range.clock_to {
    Some(to) => if entry.clock > to { return false }
    None => ()
  }
  true
}

///|
/// P2-11 字段级范围查询：valid_from/valid_to/clock/confidence 双端闭区间
/// 过滤。输出按 fact key 排序（对齐 fact_views 默认序，确定性）；
/// sort_order="confidence" 时按置信度降序对齐 fact_views。
pub fn Box::query_facts(
  self : Box,
  range : FactRange,
  sort_order : String,
) -> Array[FactView] {
  let index = self.fact_range_index()
  let views : Array[FactView] = []
  for entry in index {
    if !fact_range_matches(entry, range) {
      continue
    }
    match self.facts.get(entry.key) {
      Some(state) =>
        if !state.retracted {
          let parts = Array::from_iter(entry.key.split("\u{1f}"))
          if parts.length() == 2 {
            views.push({
              subject: parts[0].to_owned(),
              predicate: parts[1].to_owned(),
              object: state.object,
              event_id: state.event_id,
              clock: entry.clock,
              valid_from: state.valid_from,
              valid_to: state.valid_to,
              source: state.source,
              confidence: state.confidence,
              confidence_display: confidence_display(state.confidence),
            })
          }
        }
      None => ()
    }
  }
  if sort_order == "confidence" {
    views.sort_by(compare_fact_confidence)
  } else {
    views.sort_by(fn(a, b) { fact_key(a).compare(fact_key(b)) })
  }
  views
}

///|
/// I3：判断两个有效期窗口是否重叠。窗口为 [from, to] 闭区间（字典序 ISO
/// 时间串）。任一端为 None 视为开放端（无界）。重叠条件：A.from <= B.to
/// 且 B.from <= A.to。两个无有效期的事实（均 None）视为不重叠（恒真）。
fn windows_overlap(
  a_from : String?,
  a_to : String?,
  b_from : String?,
  b_to : String?,
) -> Bool {
  // 任一事实无有效期（两端均 None）→ 不参与重叠判定（视为无时间约束）。
  if a_from is None {
    if a_to is None {
      return false
    }
  }
  if b_from is None {
    if b_to is None {
      return false
    }
  }
  // 区间比较：A.from <= B.to 且 B.from <= A.to。
  // None 端视为开放（无界），只要另一端满足约束即重叠。
  let a_le_b_to = match a_from {
    Some(from) =>
      match b_to {
        Some(to) => from.compare(to) <= 0
        None => true // b 无到期 → a 起点永远在 b 终点之前
      }
    None =>
      match b_to {
        Some(_) => true // a 无起点 → a.from <= b.to 恒真
        None => true // 双方均无界
      }
  }
  let b_le_a_to = match b_from {
    Some(from) =>
      match a_to {
        Some(to) => from.compare(to) <= 0
        None => true
      }
    None =>
      match a_to {
        Some(_) => true
        None => true
      }
  }
  a_le_b_to && b_le_a_to
}

///|
/// I3：有效期冲突检测——返回所有时间窗口与给定窗口重叠的事实（跨全盒
/// subject#predicate）。**只读查询，不改归约态、不进 stateHash**。
/// 调用者可据此在 put_fact 前检测潜在时间区间冲突。
pub fn Box::find_overlapping_facts(
  self : Box,
  valid_from : String?,
  valid_to : String?,
) -> Array[FactView] {
  let overlaps : Array[FactView] = []
  for entry in self.fact_range_index() {
    match self.facts.get(entry.key) {
      Some(state) =>
        if !state.retracted {
          if windows_overlap(
              valid_from,
              valid_to,
              state.valid_from,
              state.valid_to,
            ) {
            let parts = Array::from_iter(entry.key.split("\u{1f}"))
            if parts.length() == 2 {
              overlaps.push({
                subject: parts[0].to_owned(),
                predicate: parts[1].to_owned(),
                object: state.object,
                event_id: state.event_id,
                clock: entry.clock,
                valid_from: state.valid_from,
                valid_to: state.valid_to,
                source: state.source,
                confidence: state.confidence,
                confidence_display: confidence_display(state.confidence),
              })
            }
          }
        }
      None => ()
    }
  }
  overlaps
}

///|
fn Box::decision_views(self : Box) -> Array[DecisionView] {
  let views : Array[DecisionView] = []
  for id in self.decision_ids {
    match self.decisions.get(id) {
      Some(state) => views.push(state.view())
      None => ()
    }
  }
  views
}

///|
fn Box::current_decision(self : Box) -> DecisionView? {
  let length = self.decision_ids.length()
  let mut index = length - 1
  while index >= 0 {
    let id = self.decision_ids[index]
    match self.decisions.get(id) {
      Some(state) =>
        if state.superseded_by is None {
          return Some(state.view())
        }
      None => ()
    }
    index = index - 1
  }
  if length > 0 {
    match self.decisions.get(self.decision_ids[length - 1]) {
      Some(state) => Some(state.view())
      None => None
    }
  } else {
    None
  }
}

///|
fn failed_status(status : String) -> Bool {
  status == "failed" ||
  status == "fail" ||
  status == "failure" ||
  status == "error" ||
  status == "blocked"
}

///|
fn Box::observation_views(
  self : Box,
  task_id : String,
) -> Array[ObservationView] {
  let views : Array[ObservationView] = []
  for id in self.observation_ids {
    match self.observations.get(id) {
      Some(state) => if state.task_id == task_id { views.push(state.view()) }
      None => ()
    }
  }
  views
}

///|
fn Box::artifact_views(self : Box) -> Array[ArtifactView] {
  let views : Array[ArtifactView] = []
  for id in self.artifact_ids {
    match self.artifacts.get(id) {
      Some(state) => views.push(state.view())
      None => ()
    }
  }
  views
}

///|
fn Box::field_views(self : Box, task_id : String) -> Array[FieldView] {
  let views : Array[FieldView] = []
  match self.tasks.get(task_id) {
    Some(fields) => {
      let entries = fields.to_array()
      entries.sort_by(fn(a, b) { a.0.compare(b.0) })
      for entry in entries {
        let (field, state) = entry
        let is_multi = match self.merge_strategies.get(field) {
          Some(strategy) => strategy == "mvr" || strategy == "or-set"
          None => false
        }
        if is_multi {
          let candidates = self.candidates_for_field(field)
          if candidates.is_empty() {
            views.push({ field, value: state.value, event_id: state.event_id, })
          } else {
            for candidate in candidates {
              views.push({
                field,
                value: candidate.value,
                event_id: candidate.event_id,
              })
            }
          }
        } else {
          views.push({ field, value: state.value, event_id: state.event_id, })
        }
      }
    }
    None => ()
  }
  views
}

///|
pub fn Box::context(
  self : Box,
  agent_id : String,
  task_id : String,
  as_of? : String,
  sort? : String,
  view? : String,
  budget? : ContextBudget,
  template? : String,
) -> Result[ContextPack, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if !self.can_read(agent_id) {
    return Err(PermissionDenied)
  }
  let effective = as_of.unwrap_or(self.now)
  let event_point = match as_of {
    Some(value) =>
      match parse_snapshot_at(value) {
        Some(_) => true
        None => self.find_event(value) is Some(_)
      }
    None => false
  }
  if event_point {
    let snapshot = match self.snapshot_at(effective) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    let historical = match snapshot.restore(agent_id=self.agent_id) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    return historical.context(
      agent_id,
      task_id,
      sort?,
      view?,
      budget?,
      template?,
    )
  }
  let sort_order = sort.unwrap_or("key")
  if sort_order != "key" && sort_order != "confidence" {
    return Err(InvalidSort)
  }
  if !valid_date(effective) {
    return Err(InvalidDate)
  }
  let view_name = view.unwrap_or("full")
  let mut include_fields = true
  let mut include_facts = true
  let mut include_dependencies = true
  let mut include_decisions = true
  let mut include_current = true
  let mut include_observations = true
  let mut include_artifacts = true
  let mut include_policies = true
  let mut include_slots = true
  let mut include_owner = true
  let mut include_priority = true
  let include_blocked = true
  let mut failed_only = false
  if view_name == "reviewer" {
    include_fields = false
    include_facts = false
    include_dependencies = false
    include_decisions = false
    include_current = false
    include_artifacts = false
    include_policies = false
    include_slots = false
    include_owner = false
    include_priority = false
  } else if view_name == "planner" {
    include_observations = false
    include_artifacts = false
  } else if view_name != "full" {
    return Err(InvalidView)
  }
  match template {
    Some(name) =>
      if name == "bugfix" {
        include_fields = false
        include_facts = false
        include_dependencies = false
        include_decisions = false
        include_current = true
        include_observations = true
        failed_only = true
        include_artifacts = false
        include_policies = false
        include_slots = false
        include_owner = false
        include_priority = false
      } else {
        return Err(UnknownTemplate)
      }
    None => ()
  }
  let raw_status = self.status_of(task_id)
  // status 同样遵守字段可见性 / 敏感字段，避免经 context 泄露被隐藏或敏感的状态。
  let status = if !self.is_field_visible("status", agent_id) {
    ""
  } else if self.is_sensitive_field("status") {
    "***"
  } else {
    raw_status
  }
  let owner = if include_owner && self.is_field_visible("owner", agent_id) {
    match self.field_state(task_id, "owner") {
      Some(state) =>
        Some(if self.is_sensitive_field("owner") { "***" } else { state.value })
      None => None
    }
  } else {
    None
  }
  let priority = if include_priority &&
    self.is_field_visible("priority", agent_id) {
    match self.field_state(task_id, "priority") {
      Some(state) =>
        Some(
          if self.is_sensitive_field("priority") {
            "***"
          } else {
            state.value
          },
        )
      None => None
    }
  } else {
    None
  }
  let all_observations = self.observation_views(task_id)
  let observations : Array[ObservationView] = []
  if include_observations {
    for observation in all_observations {
      if !failed_only || failed_status(observation.status) {
        observations.push(observation)
      }
    }
  }
  let reasons : Array[String] = []
  if include_blocked && raw_status == "blocked" {
    for observation in all_observations {
      if failed_status(observation.status) {
        reasons.push(observation.summary)
      }
    }
    if reasons.is_empty() {
      reasons.push("task status is blocked")
    }
  }
  let slots : Array[BoxSlot] = if include_slots {
    self.slots.copy()
  } else {
    []
  }
  let fields : Array[FieldView] = if include_fields {
    let visible_fields : Array[FieldView] = []
    for field in self.field_views(task_id) {
      if self.is_field_visible(field.field, agent_id) {
        visible_fields.push({
          field: field.field,
          value: if self.is_sensitive_field(field.field) {
            "***"
          } else {
            field.value
          },
          event_id: field.event_id,
        })
      }
    }
    visible_fields
  } else {
    []
  }
  let facts : Array[FactView] = if include_facts {
    self.fact_views(effective, sort_order)
  } else {
    []
  }
  let dependencies : Array[DependencyView] = if include_dependencies {
    self.dependency_views()
  } else {
    []
  }
  let decisions : Array[DecisionView] = if include_decisions {
    self.decision_views()
  } else {
    []
  }
  let artifacts : Array[ArtifactView] = if include_artifacts {
    self.artifact_views()
  } else {
    []
  }
  let policies : Array[PolicyView] = if include_policies {
    self.list_policies()
  } else {
    []
  }
  let pack = {
    agent_id,
    task_id,
    as_of: effective,
    sort: sort_order,
    template: self.template,
    status,
    owner,
    priority,
    slots,
    fields,
    facts,
    dependencies,
    current_decision: if include_current {
      self.current_decision()
    } else {
      None
    },
    decisions,
    observations,
    artifacts,
    policies,
    blocked_reasons: reasons,
  }
  match budget {
    Some(limit) => {
      let invalid_items = match limit.max_items {
        Some(value) => value <= 0
        None => false
      }
      let invalid_chars = match limit.max_chars {
        Some(value) => value <= 0
        None => false
      }
      if invalid_items || invalid_chars {
        return Err(InvalidBudget)
      }
      let trimmed = pack.trim(limit)
      // 硬地板：裁剪后仍超出 max_chars（固定头部不可再删）应报错而非静默超预算。
      let over_chars = match limit.max_chars {
        Some(value) => trimmed.render().length() > value
        None => false
      }
      if over_chars {
        return Err(InvalidBudget)
      }
      Ok(trimmed)
    }
    None => Ok(pack)
  }
}

///|
fn render_optional(value : String?) -> String {
  match value {
    Some(text) => text
    None => ""
  }
}

///|
/// 逐行渲染函数：render() 与 trim() 的增量字符计数共用同一格式，
/// 避免重复实现导致预算判断与实际输出不一致。
fn render_slot_line(slot : BoxSlot) -> String {
  "slot|" + slot.kind + "|" + slot.name + "\n"
}

///|
fn render_field_line(field : FieldView) -> String {
  "field|" + field.field + "|" + field.value + "|" + field.event_id + "\n"
}

///|
fn render_fact_line(fact : FactView) -> String {
  "fact|" +
  fact.subject +
  "|" +
  fact.predicate +
  "|" +
  fact.object +
  "|" +
  fact.event_id +
  "|" +
  render_optional(fact.valid_from) +
  "|" +
  render_optional(fact.valid_to) +
  "|" +
  render_optional(fact.source) +
  "|" +
  render_optional(fact.confidence_display) +
  "\n"
}

///|
fn render_dependency_line(dependency : DependencyView) -> String {
  "dependency|" + dependency.dependency + "|" + dependency.event_id + "\n"
}

///|
fn render_decision_line(decision : DecisionView) -> String {
  let mut dependencies = ""
  for index in 0..<decision.depends_on.length() {
    if index > 0 {
      dependencies = dependencies + ","
    }
    dependencies = dependencies + decision.depends_on[index]
  }
  "decision|" +
  decision.id +
  "|" +
  decision.question +
  "|" +
  decision.choice +
  "|" +
  decision.rationale +
  "|" +
  render_optional(decision.supersedes) +
  "|" +
  render_optional(decision.superseded_by) +
  "|" +
  dependencies +
  "\n"
}

///|
fn render_observation_line(observation : ObservationView) -> String {
  "observation|" +
  observation.id +
  "|" +
  observation.tool +
  "|" +
  observation.status +
  "|" +
  observation.summary +
  "|" +
  observation.task_id +
  "|" +
  render_optional(observation.output_ref) +
  "\n"
}

///|
fn render_artifact_line(artifact : ArtifactView) -> String {
  "artifact|" +
  artifact.id +
  "|" +
  artifact.name +
  "|" +
  artifact.uri +
  "|" +
  artifact.content_hash +
  "\n"
}

///|
fn render_policy_line(policy : PolicyView) -> String {
  "policy|" +
  policy.scope +
  "|" +
  policy.key +
  "|" +
  policy.value +
  "|" +
  (if policy.enabled { "1" } else { "0" }) +
  "\n"
}

///|
fn render_blocked_line(reason : String) -> String {
  "blocked|" + reason + "\n"
}

///|
pub fn ContextPack::render(self : ContextPack) -> String {
  // 先收集片段再一次性 join，避免 output = output + 的 O(n²) 累积分配。
  let parts : Array[String] = []
  parts.push("agent|" + self.agent_id + "\n")
  parts.push("task|" + self.task_id + "\n")
  parts.push("as_of|" + self.as_of + "\n")
  parts.push("sort|" + self.sort + "\n")
  parts.push("template|" + render_optional(self.template) + "\n")
  parts.push("status|" + self.status + "\n")
  parts.push("owner|" + render_optional(self.owner) + "\n")
  parts.push("priority|" + render_optional(self.priority) + "\n")
  for slot in self.slots {
    parts.push(render_slot_line(slot))
  }
  for field in self.fields {
    parts.push(render_field_line(field))
  }
  for fact in self.facts {
    parts.push(render_fact_line(fact))
  }
  for dependency in self.dependencies {
    parts.push(render_dependency_line(dependency))
  }
  for decision in self.decisions {
    parts.push(render_decision_line(decision))
  }
  match self.current_decision {
    Some(decision) => parts.push("current|" + decision.id + "\n")
    None => ()
  }
  for observation in self.observations {
    parts.push(render_observation_line(observation))
  }
  for artifact in self.artifacts {
    parts.push(render_artifact_line(artifact))
  }
  for policy in self.policies {
    parts.push(render_policy_line(policy))
  }
  for reason in self.blocked_reasons {
    parts.push(render_blocked_line(reason))
  }
  parts.join("")
}

///|
fn ContextPack::item_count(self : ContextPack) -> Int32 {
  self.slots.length() +
  self.fields.length() +
  self.facts.length() +
  self.dependencies.length() +
  self.decisions.length() +
  self.observations.length() +
  self.artifacts.length() +
  self.policies.length() +
  self.blocked_reasons.length()
}

///|
/// 删除最低优先级的一项，返回其渲染字符数（含换行）；0 表示已无可删项。
/// 与 render 共用行渲染函数，trim 可据此增量维护总字符数，避免每轮全量渲染。

///|
/// I6：fact 重要性评分——confidence（None=0.0）。裁剪时选最低分删除。
fn fact_importance(fact : FactView) -> Double {
  match fact.confidence {
    Some(value) => value
    None => 0.0
  }
}

///|
/// I6：observation 新鲜度评分——从 observation_id 派生 clock。
/// id 格式："o{clock}"（逻辑编号）或 "agent#o{clock}"（fallback_key）。
/// 解析失败返回 0（最旧，优先被裁）。
fn observation_freshness(id : String) -> Int32 {
  // 去掉可能的 "agent#" 前缀
  let parts = Array::from_iter(id.split("#"))
  let suffix = parts[parts.length() - 1].to_string()
  // 去掉 "o" 前缀：用 split_at(1) 取后半
  if suffix.length() > 0 && suffix[0] == 'o' {
    let (_, rest) = suffix.split_at(1)
    match parse_int(rest.to_string()) {
      Some(value) => return value
      None => ()
    }
  }
  0
}

///|
fn ContextPack::drop_lowest_priority(self : ContextPack) -> Int32 {
  if !self.policies.is_empty() {
    let last = self.policies.length() - 1
    let removed = self.policies[last]
    let _ = self.policies.pop()
    return render_policy_line(removed).length()
  }
  if !self.artifacts.is_empty() {
    let last = self.artifacts.length() - 1
    let removed = self.artifacts[last]
    let _ = self.artifacts.pop()
    return render_artifact_line(removed).length()
  }
  if !self.dependencies.is_empty() {
    let last = self.dependencies.length() - 1
    let removed = self.dependencies[last]
    let _ = self.dependencies.pop()
    return render_dependency_line(removed).length()
  }
  if !self.decisions.is_empty() {
    // 保护 current_decision：优先裁掉非当前决策，避免 current 指向已被移出列表的决策。
    let current_id = match self.current_decision {
      Some(decision) => Some(decision.id)
      None => None
    }
    let mut index = self.decisions.length() - 1
    let mut target = -1
    while index >= 0 {
      let is_current = match current_id {
        Some(id) => self.decisions[index].id == id
        None => false
      }
      if !is_current {
        target = index
        index = -1
      } else {
        index = index - 1
      }
    }
    if target >= 0 {
      let removed = self.decisions[target]
      let _ = self.decisions.remove(target)
      return render_decision_line(removed).length()
    }
  }
  if !self.facts.is_empty() {
    // I6：按重要性裁剪——选 confidence 最低的 fact 删除（None=0.0），
    // 而非原 LIFO pop。同分时保留数组靠前项（确定性稳定）。
    let mut lowest_idx = 0
    let mut lowest_score = fact_importance(self.facts[0])
    for i in 1..<self.facts.length() {
      let score = fact_importance(self.facts[i])
      if score < lowest_score {
        lowest_score = score
        lowest_idx = i
      }
    }
    let removed = self.facts[lowest_idx]
    let _ = self.facts.remove(lowest_idx)
    return render_fact_line(removed).length()
  }
  if !self.observations.is_empty() {
    // I6：保留 failed observations（诊断价值）优先，在非 failed 候选中
    // 按新鲜度裁剪——选 clock 最低（最旧）的删除。clock 从 observation_id
    // 派生（复用 event_clock_of，格式 agent#clock 或 tool:clock）。
    let mut target = -1
    let mut lowest_clock = 0
    for i in 0..<self.observations.length() {
      if failed_status(self.observations[i].status) {
        continue
      }
      let clock = observation_freshness(self.observations[i].id)
      if target < 0 || clock < lowest_clock {
        lowest_clock = clock
        target = i
      }
    }
    if target >= 0 {
      let removed = self.observations[target]
      let _ = self.observations.remove(target)
      return render_observation_line(removed).length()
    }
    // 全是 failed observations：保留诊断价值，但若必须裁剪则 pop 最旧 failed。
    let mut ftarget = -1
    let mut flowest = 0
    for i in 0..<self.observations.length() {
      let clock = observation_freshness(self.observations[i].id)
      if ftarget < 0 || clock < flowest {
        flowest = clock
        ftarget = i
      }
    }
    if ftarget >= 0 {
      let removed = self.observations[ftarget]
      let _ = self.observations.remove(ftarget)
      return render_observation_line(removed).length()
    }
    let last = self.observations.length() - 1
    let removed = self.observations[last]
    let _ = self.observations.pop()
    return render_observation_line(removed).length()
  }
  if !self.fields.is_empty() {
    let last = self.fields.length() - 1
    let removed = self.fields[last]
    let _ = self.fields.pop()
    return render_field_line(removed).length()
  }
  if !self.blocked_reasons.is_empty() {
    let last = self.blocked_reasons.length() - 1
    let removed = self.blocked_reasons[last]
    let _ = self.blocked_reasons.pop()
    return render_blocked_line(removed).length()
  }
  if !self.slots.is_empty() {
    let last = self.slots.length() - 1
    let removed = self.slots[last]
    let _ = self.slots.pop()
    return render_slot_line(removed).length()
  }
  0
}

///|
fn ContextPack::trim(self : ContextPack, budget : ContextBudget) -> ContextPack {
  // 初始渲染一次得到基准长度，之后每删一项减去该项的行长，避免 O(n²) 重复渲染。
  let mut char_count = self.render().length()
  let mut keep_trimming = true
  while keep_trimming {
    let over_items = match budget.max_items {
      Some(limit) => self.item_count() > limit
      None => false
    }
    let over_chars = match budget.max_chars {
      Some(limit) => char_count > limit
      None => false
    }
    if !over_items && !over_chars {
      keep_trimming = false
    } else {
      let removed = self.drop_lowest_priority()
      if removed <= 0 {
        keep_trimming = false
      } else {
        char_count = char_count - removed
      }
    }
  }
  self
}

///|
pub fn Box::why_fact(
  self : Box,
  subject : String,
  predicate : String,
) -> Result[FactExplanation, LoomError] {
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  let key = subject + "\u{1f}" + predicate
  match self.facts.get(key) {
    Some(state) =>
      Ok({
        subject,
        predicate,
        object: state.object,
        source: state.source,
        event_id: state.event_id,
        valid_from: state.valid_from,
        valid_to: state.valid_to,
        confidence: state.confidence,
        retracted: state.retracted,
      })
    None => Err(FactNotFound)
  }
}

///|

///|
/// 按 agent 的 why：字段对该 agent 不可见或被标记敏感时拒绝（FieldNotFound），
/// 避免经解释链接口泄露受限字段原值。
pub fn Box::why_for(
  self : Box,
  agent_id : String,
  task_id : String,
  field : String,
) -> Result[Explanation, LoomError] {
  if !self.is_field_visible(field, agent_id) || self.is_sensitive_field(field) {
    return Err(FieldNotFound)
  }
  self.why(task_id, field)
}

///|
fn explanation_step_key(step : ExplanationStep) -> String {
  step.kind + "\u{1f}" + step.id
}

///|
fn push_explanation_step(
  chain : Array[ExplanationStep],
  seen : Map[String, Bool],
  step : ExplanationStep,
) -> Unit {
  let key = explanation_step_key(step)
  if !seen.contains(key) {
    seen.set(key, true)
    chain.push(step)
  }
}

///|
fn decision_explanation_step(decision : DecisionState) -> ExplanationStep {
  let rationale = decision_rationale(decision)
  let mut text = match rationale {
    Some(value) =>
      decision.question + " -> " + decision.choice + " (reason: " + value + ")"
    None => decision.question + " -> " + decision.choice
  }
  if !decision.depends_on.is_empty() {
    text = text + " (depends on: "
    for index in 0..<decision.depends_on.length() {
      if index > 0 {
        text = text + ", "
      }
      text = text + decision.depends_on[index]
    }
    text = text + ")"
  }
  { kind: "decision", id: decision.id, text, rationale, }
}

///|
/// 从目标决策出发，沿 depends_on 反向收集因果子图：决策本身、直接依赖边及
/// 依赖实体；对决策型依赖递归展开，visited 防止环导致重复/无限递归。
fn Box::append_decision_causality(
  self : Box,
  decision_id : String,
  chain : Array[ExplanationStep],
  seen : Map[String, Bool],
  visited : Map[String, Bool],
) -> Unit {
  if visited.contains(decision_id) {
    return
  }
  visited.set(decision_id, true)
  match self.decision_by_id(decision_id) {
    Some(decision) => {
      push_explanation_step(chain, seen, decision_explanation_step(decision))
      for dependency in decision.depends_on {
        push_explanation_step(chain, seen, {
          kind: "dependency",
          id: dependency,
          text: decision.id + " -> " + dependency,
          rationale: None,
        })
        push_explanation_step(chain, seen, self.dependency_step(dependency))
        if self.decision_by_id(dependency) is Some(_) {
          self.append_decision_causality(dependency, chain, seen, visited)
        }
      }
    }
    None => ()
  }
}

///|
/// 沿决策的 supersedes 链补充旧决策，让因果子图保留历史依据。
fn Box::append_superseded_causality(
  self : Box,
  decision : DecisionView,
  chain : Array[ExplanationStep],
  seen : Map[String, Bool],
  visited : Map[String, Bool],
) -> Unit {
  let mut cursor = decision.id
  let mut previous = decision.supersedes
  let mut done = false
  while !done {
    match previous {
      Some(previous_id) =>
        if visited.contains(previous_id) {
          done = true
        } else {
          match self.decision_by_id(previous_id) {
            Some(old) => {
              push_explanation_step(chain, seen, {
                kind: "supersedes",
                id: previous_id,
                text: cursor +
                " supersedes " +
                previous_id +
                " (" +
                old.question +
                " -> " +
                old.choice +
                ")",
                rationale: decision_rationale(old),
              })
              self.append_decision_causality(previous_id, chain, seen, visited)
              cursor = old.id
              previous = old.supersedes
            }
            None => {
              push_explanation_step(chain, seen, {
                kind: "missing",
                id: previous_id,
                text: "missing superseded decision: " + previous_id,
                rationale: None,
              })
              done = true
            }
          }
        }
      None => done = true
    }
  }
}

///|
/// 从目标字段的当前写入出发构建因果子图，而不是罗列全部决策与观测：
/// status=blocked 时纳入当前决策（explains）、其依赖闭包、supersedes 历史，
/// 以及导致阻塞的失败观测（blocks）；其它字段只给出最终写入事件。
pub fn Box::why(
  self : Box,
  task_id : String,
  field : String,
) -> Result[Explanation, LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let state = match self.field_state(task_id, field) {
    Some(state) => state
    None => return Err(FieldNotFound)
  }
  let chain : Array[ExplanationStep] = []
  let seen : Map[String, Bool] = Map([])
  let visited : Map[String, Bool] = Map([])
  if field == "status" && state.value == "blocked" {
    match self.current_decision() {
      Some(decision) => {
        self.append_decision_causality(decision.id, chain, seen, visited)
        self.append_superseded_causality(decision, chain, seen, visited)
        for id in self.observation_ids {
          match self.observations.get(id) {
            Some(observation) =>
              if observation.task_id == task_id &&
                failed_status(observation.status) {
                push_explanation_step(chain, seen, {
                  kind: "observation",
                  id: observation.id,
                  text: observation_text(
                    observation.summary,
                    observation.output_ref,
                  ),
                  rationale: None,
                })
              }
            None => ()
          }
        }
      }
      None =>
        // 没有决策可追溯时，列出全部任务观测作为候选证据（旧行为回退）。
        for id in self.observation_ids {
          match self.observations.get(id) {
            Some(observation) =>
              if observation.task_id == task_id {
                push_explanation_step(chain, seen, {
                  kind: "observation",
                  id: observation.id,
                  text: observation_text(
                    observation.summary,
                    observation.output_ref,
                  ),
                  rationale: None,
                })
              }
            None => ()
          }
        }
    }
  }
  match self.find_event(state.event_id) {
    Some(event) =>
      chain.push({
        kind: "event",
        id: event.id,
        text: "set " + field + "=" + state.value,
        rationale: None,
      })
    None =>
      chain.push({
        kind: "event",
        id: state.event_id,
        text: "set " + field + "=" + state.value,
        rationale: None,
      })
  }
  Ok({ task_id, field, value: Some(state.value), chain, })
}

///|
pub fn Box::history(
  self : Box,
  task_id : String,
  field : String,
) -> Result[Array[StateChange], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  let changes : Array[StateChange] = []
  match self.base {
    Some(base) =>
      match base.tasks.get(task_id) {
        Some(fields) =>
          match fields.get(field) {
            Some(state) =>
              changes.push({
                value: state.value,
                event_id: state.event_id,
                clock: base.clock,
                author: "",
              })
            None => ()
          }
        None => ()
      }
    None => ()
  }
  for event in sorted_events(self.events) {
    match event.kind {
      TaskFieldSet(task, name, value) =>
        if task == task_id && name == field {
          changes.push({
            value,
            event_id: event.id,
            clock: event.clock,
            author: event.author,
          })
        }
      _ => ()
    }
  }
  Ok(changes)
}

///|
pub fn Box::blockers(
  self : Box,
  task_id : String,
) -> Result[Array[Blocker], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let blockers : Array[Blocker] = []
  if self.status_of(task_id) != "blocked" {
    return Ok(blockers)
  }
  for observation in self.observation_views(task_id) {
    if failed_status(observation.status) {
      blockers.push({
        observation_id: observation.id,
        tool: observation.tool,
        status: observation.status,
        summary: observation.summary,
        output_ref: observation.output_ref,
        reason: "observation:" + observation.id + " " + observation.status,
      })
    }
  }
  Ok(blockers)
}

///|
pub fn Box::next(
  self : Box,
  agent_id : String,
  task_id : String,
) -> Result[Array[Action], LoomError] {
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  let owner = match self.field_state(task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  match owner {
    Some(assignee) => if assignee != agent_id { return Ok([]) }
    None => ()
  }
  let status = self.status_of(task_id)
  let only_blocked = match self.policy_for(task_id, "next") {
    Some(policy) => policy.enabled && policy.value == "only_blocked"
    None => false
  }
  if only_blocked && status != "blocked" {
    return Ok([])
  }
  let result : Array[Action] = []
  for action in self.action_views(agent_id) {
    if action.status == "done" || action.status == "pending_approval" {
      continue
    }
    match action.assignee {
      Some(assignee) => if assignee != agent_id { continue }
      None => ()
    }
    result.push(action)
  }
  Ok(result)
}
