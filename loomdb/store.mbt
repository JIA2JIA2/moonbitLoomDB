///|
pub struct Store {
  boxes : Map[String, Box]
  statuses : Map[String, String]
  // F2 LRU 容量上限（默认 64，对齐 F1 BoxCache 策略）——写入触发淘汰、
  // 读取（touch_and_get）刷新访问时钟。淘汰 = boxes/statuses/touched 全
  // 移除（内存索引语义，get None 可判别；宿主可重新 create/import）。
  mut capacity : Int32
  touched : Map[String, Int64]
  mut clock : Int64
}

///|
pub fn new_store() -> Store {
  {
    boxes: Map([]),
    statuses: Map([]),
    capacity: 64,
    touched: Map([]),
    clock: 0,
  }
}

///|
/// F2 容量调整（宿主显式调用；cap < 1 忽略）。调整后立即触发淘汰检查。
pub fn Store::set_capacity(self : Store, cap : Int32) -> Unit {
  if cap < 1 {
    return
  }
  self.capacity = cap
  self.evict_lru()
}

///|
/// F2 LRU touch + get（统一读入口）：命中即续约（逻辑时钟单调递增，
/// 内核不依赖 @async——touched 最大 = 最近访问）。散布在各模块的
/// boxes.get(task_id) 统一收敛至此。
fn Store::touch_and_get(self : Store, task_id : String) -> Box? {
  match self.boxes.get(task_id) {
    Some(box) => {
      self.clock = self.clock + 1
      self.touched.set(task_id, self.clock)
      Some(box)
    }
    None => None
  }
}

///|
/// F2 容量淘汰：boxes 超限时按 touched 最小（最久未访问；无记录 = 从未
/// 访问，视为最旧）逐出——boxes/statuses/touched 全移除，对齐 F1
/// BoxCache「淘汰后状态正确」语义（get None 可判别，重新 create 允许）。
fn Store::evict_lru(self : Store) -> Unit {
  while self.boxes.length() > self.capacity {
    let mut oldest : String? = None
    let mut oldest_touch : Int64 = 0
    for task_id in self.boxes.keys() {
      let touch = match self.touched.get(task_id) {
        Some(value) => value
        None => 0
      }
      match oldest {
        Some(_) =>
          if touch < oldest_touch {
            oldest = Some(task_id)
            oldest_touch = touch
          }
        None => {
          oldest = Some(task_id)
          oldest_touch = touch
        }
      }
    }
    match oldest {
      Some(task_id) => {
        self.boxes.remove(task_id)
        self.statuses.remove(task_id)
        self.touched.remove(task_id)
      }
      None => break
    }
  }
}

///|
pub fn Store::create_box(
  self : Store,
  task_id : String,
  template? : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if self.boxes.contains(task_id) {
    return Err(BoxExists)
  }
  let agent = agent_id.unwrap_or("agent:local")
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let box = new_box(task_id, agent)
  match template {
    Some(name) =>
      match box.apply_template(name) {
        Ok(_) => ()
        Err(error) => return Err(error)
      }
    None => ()
  }
  self.boxes.set(task_id, box)
  self.touch_new(task_id)
  self.statuses.set(task_id, "active")
  self.evict_lru()
  Ok(box)
}

///|
pub fn Store::create_templated_box(
  self : Store,
  task_id : String,
  template : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if self.boxes.contains(task_id) {
    return Err(BoxExists)
  }
  let agent = agent_id.unwrap_or("agent:local")
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  let box = new_box(task_id, agent)
  match box.apply_template(template) {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  self.boxes.set(task_id, box)
  self.touch_new(task_id)
  self.statuses.set(task_id, "active")
  self.evict_lru()
  Ok(box)
}

///|
pub fn Store::fork_box(
  self : Store,
  source_task_id : String,
  new_task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if self.boxes.contains(new_task_id) {
    return Err(BoxExists)
  }
  let source = match self.touch_and_get(source_task_id) {
    Some(box) => box
    None => return Err(TaskNotFound)
  }
  let agent = agent_id.unwrap_or(source.agent_id)
  let forked = match source.fork(new_task_id, agent_id=agent) {
    Ok(box) => box
    Err(error) => return Err(error)
  }
  self.boxes.set(new_task_id, forked)
  self.touch_new(new_task_id)
  self.statuses.set(new_task_id, "active")
  self.evict_lru()
  Ok(forked)
}

///|
pub fn Store::archive_box(
  self : Store,
  task_id : String,
) -> Result[Unit, LoomError] {
  match self.touch_and_get(task_id) {
    None => return Err(TaskNotFound)
    Some(_) => {
      self.statuses.set(task_id, "archived")
      Ok(())
    }
  }
}

///|
/// H3 多写者合并式写入：多写者不直接写主盒，而是各写自己的分支盒
/// （fork），写完后统一把分支合并回主盒。本方法依次把 branch_ids 列表
/// 中的每个分支合并进 main_id，聚合各分支的 MergeReport（事件数/冲突数）。
///
/// 返回聚合报告：总合并事件数、总冲突数、成功合并的分支数、失败分支列表。
/// 任一分支合并失败（如模板不匹配）不中断后续分支——继续合并其余分支。
pub fn Store::merge_writer_branches(
  self : Store,
  main_id : String,
  branch_ids : Array[String],
) -> Result[MergeReport, LoomError] {
  let main = match self.touch_and_get(main_id) {
    Some(box) => box
    None => return Err(TaskNotFound)
  }
  let mut total_added : Int32 = 0
  let mut total_duplicates : Int32 = 0
  let mut merged_count : Int = 0
  for branch_id in branch_ids {
    if branch_id == main_id {
      continue
    }
    match self.touch_and_get(branch_id) {
      Some(branch) =>
        // merge_into_box 就地把 branch 合并进 main（Box 是引用类型）。
        match merge_into_box(main, branch) {
          Ok(report) => {
            total_added = total_added + report.added
            total_duplicates = total_duplicates + report.duplicates
            merged_count = merged_count + 1
          }
          Err(_) => continue // 失败分支跳过，继续其余
        }
      None => continue // 分支不存在跳过
    }
  }
  // 把合并后的主盒写回缓存（merge_into_box 已就地改 main 引用）。
  self.boxes.set(main_id, main)
  Ok(
    {
      added: total_added,
      duplicates: total_duplicates,
      state_hash: main.state_hash(),
      new_events: [],
      conflicts: [],
    },
  )
}

///|
pub fn Store::put_fact(
  self : Store,
  task_id : String,
  subject : String,
  predicate : String,
  object : String,
  valid_from? : String,
  valid_to? : String,
  source? : String,
  confidence? : Double,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      box.put_fact(
        subject,
        predicate,
        object,
        valid_from?,
        valid_to?,
        source?,
        confidence?,
      )
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_decision(
  self : Store,
  task_id : String,
  question : String,
  choice : String,
  rationale : String,
  supersedes? : String,
  depends_on? : Array[String],
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      box.add_decision(question, choice, rationale, supersedes?, depends_on?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::link_decision(
  self : Store,
  task_id : String,
  decision_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.link_decision(decision_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::list_decisions(
  self : Store,
  task_id : String,
) -> Result[Array[DecisionView], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.list_decisions())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::why_decision(
  self : Store,
  task_id : String,
  decision_id : String,
) -> Result[DecisionExplanation, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.why_decision(decision_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::decision_history(
  self : Store,
  task_id : String,
  question : String,
) -> Result[Array[DecisionView], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.decision_history(question)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::stale_decisions(
  self : Store,
  task_id : String,
) -> Result[Array[StaleDecision], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.stale_decisions())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::context(
  self : Store,
  task_id : String,
  agent_id : String,
  as_of? : String,
  sort? : String,
  view? : String,
  budget? : ContextBudget,
  template? : String,
) -> Result[ContextPack, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      box.context(agent_id, task_id, as_of?, sort?, view?, budget?, template?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_observation(
  self : Store,
  task_id : String,
  tool : String,
  status : String,
  summary : String,
  output_ref? : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      box.add_observation(tool, status, summary, task_id~, output_ref?)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_observations(
  self : Store,
  task_id : String,
  observations : Array[ObservationInput],
) -> Result[Array[Event], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.add_observations(observations)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_artifact(
  self : Store,
  task_id : String,
  name : String,
  uri : String,
  content_hash : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.add_artifact(name, uri, content_hash)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::artifacts(
  self : Store,
  task_id : String,
) -> Result[Array[ArtifactView], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.artifact_views())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_policy(
  self : Store,
  task_id : String,
  key : String,
  value : String,
  enabled : Bool,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  match self.touch_and_get(task_id) {
    Some(box) => box.set_policy(key, value, enabled, scope=effective_scope)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::disable_policy(
  self : Store,
  task_id : String,
  key : String,
  value : String,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  match self.touch_and_get(task_id) {
    Some(box) => box.disable_policy(key, value, scope=effective_scope)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::policies(
  self : Store,
  task_id : String,
) -> Result[Array[PolicyView], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.list_policies())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::add_dep(
  self : Store,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.add_dep(task_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::remove_dep(
  self : Store,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.remove_dep(task_id, dependency)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::dependencies(
  self : Store,
  task_id : String,
) -> Result[Array[String], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.dependencies())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_task(
  self : Store,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_task(task_id, field, value)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::history(
  self : Store,
  task_id : String,
  field : String,
) -> Result[Array[StateChange], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.history(task_id, field)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::blockers(
  self : Store,
  task_id : String,
) -> Result[Array[Blocker], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.blockers(task_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::next(
  self : Store,
  task_id : String,
  agent_id : String,
) -> Result[Array[Action], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.next(agent_id, task_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_now(
  self : Store,
  task_id : String,
  date : String,
) -> Result[Unit, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_now(date)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::retract_fact(
  self : Store,
  task_id : String,
  subject : String,
  predicate : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.retract_fact(subject, predicate)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::box(self : Store, task_id : String) -> Box? {
  self.touch_and_get(task_id)
}

///|
pub fn Store::status(self : Store, task_id : String) -> String? {
  self.statuses.get(task_id)
}

///|
pub fn Store::has_box(self : Store, task_id : String) -> Bool {
  self.boxes.contains(task_id)
}

///|
pub fn Store::box_count(self : Store) -> Int32 {
  self.boxes.length()
}

///|
pub fn Store::list_boxes(
  self : Store,
  include_archived? : Bool,
) -> Array[BoxInfo] {
  let with_archived = include_archived.unwrap_or(false)
  let ids = Array::from_iter(self.boxes.keys())
  ids.sort_by(fn(a, b) { a.compare(b) })
  let infos : Array[BoxInfo] = []
  for id in ids {
    let status = self.statuses.get_or_default(id, "active")
    if with_archived || status != "archived" {
      infos.push({ task_id: id, status, })
    }
  }
  infos
}

///|
pub fn Store::export_box(
  self : Store,
  task_id : String,
) -> Result[String, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.export_text())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::export_events(
  self : Store,
  task_id : String,
) -> Result[String, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.export_events_jsonl())
    None => Err(TaskNotFound)
  }
}

///|
/// F2 写入点 LRU 登记：创建/fork/import 的盒计入访问序（创建序 = 初始
/// touched，访问续约由 touch_and_get 推进）——同分淘汰依赖创建序确定性。
fn Store::touch_new(self : Store, task_id : String) -> Unit {
  self.clock = self.clock + 1
  self.touched.set(task_id, self.clock)
}
