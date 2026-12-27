///|
fn action_depends_csv(depends : Array[String]) -> String {
  let mut output = ""
  for index in 0..<depends.length() {
    if index > 0 {
      output = output + ","
    }
    output = output +
      depends[index]
      .replace_all(old="%", new="%25")
      .replace_all(old=",", new="%2C")
  }
  output
}

///|
fn action_retry_plan(state : ActionState) -> Array[String] {
  if state.status == "done" {
    return []
  }
  let plan : Array[String] = []
  let remaining = state.retry_max - state.attempts
  let mut index = 0
  while index < remaining {
    let attempt = state.attempts + index + 1
    plan.push(
      "retry " +
      attempt.to_string() +
      " after " +
      state.retry_delay.to_string() +
      "m",
    )
    index = index + 1
  }
  plan
}

///|
fn Box::derived_action_views(self : Box, agent_id : String) -> Array[Action] {
  let task_id = self.task_id
  let status = self.status_of(task_id)
  let owner = match self.field_state(task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  let actions : Array[Action] = []
  if status == "blocked" {
    let mut failure = ""
    for observation in self.observation_views(task_id) {
      if failed_status(observation.status) {
        failure = observation.summary
      }
    }
    let mut reason = "task " + task_id + " is blocked"
    match self.current_decision() {
      Some(decision) =>
        reason = "decision " + decision.id + " (" + decision.choice + ")"
      None => ()
    }
    if failure != "" {
      reason = reason + "; latest failure: " + failure
    }
    actions.push({
      id: "a1",
      description: "write regression test for " + task_id,
      reason,
      assignee: owner,
      key: "write-regression-test",
      priority: "P0",
      status: "pending",
      depends_on: [],
      requires_approval: false,
      retry_plan: [],
      storage_key: "",
      completion: None,
      milestone: None,
      due_at: None,
    })
    let suggest = match self.policy_for(task_id, "action") {
      Some(policy) => policy.enabled && policy.value == "suggest_fix_on_failure"
      None => false
    }
    if suggest {
      let suggest_reason = if failure == "" {
        "failed observation"
      } else {
        "failed observation: " + failure
      }
      actions.push({
        id: "a2",
        description: "suggest fix for " + task_id,
        reason: suggest_reason,
        assignee: owner,
        key: "suggest-fix",
        priority: "P0",
        status: "pending",
        depends_on: [],
        requires_approval: false,
        retry_plan: [],
        storage_key: "",
        completion: None,
        milestone: None,
        due_at: None,
      })
    }
  } else if status == "open" {
    let mut reason = "task " + task_id + " has no blocking observation"
    if agent_id != "" {
      reason = reason + " for " + agent_id
    }
    actions.push({
      id: "a1",
      description: "start work on " + task_id,
      reason,
      assignee: owner,
      key: "start-work",
      priority: "P1",
      status: "pending",
      depends_on: [],
      requires_approval: false,
      retry_plan: [],
      storage_key: "",
      completion: None,
      milestone: None,
      due_at: None,
    })
  }
  actions
}

///|
fn Box::persisted_action_views(
  self : Box,
  owner : String?,
) -> Array[(String, Action)] {
  let actions : Array[(String, Action)] = []
  for id in self.action_ids {
    match self.actions.get(id) {
      Some(state) => {
        let mut status = state.status
        let mut reason = if state.plan_id.is_blank() {
          "recorded action"
        } else {
          "plan " + state.plan_id
        }
        if status != "done" {
          let waiting : Array[String] = []
          for dependency in state.depends_on {
            let done = match self.action_by_id(dependency) {
              Some(value) => value.status == "done"
              None => false
            }
            if !done {
              waiting.push(dependency)
            }
          }
          if !waiting.is_empty() {
            status = "blocked"
            let mut joined = ""
            for index in 0..<waiting.length() {
              if index > 0 {
                joined = joined + ", "
              }
              joined = joined + waiting[index]
            }
            reason = "waiting for " + joined
          } else if status == "pending" && state.requires_approval {
            status = "pending_approval"
            reason = "awaiting approval"
          }
        }
        // I5：从旁路表查 completion/milestone/due_at（不进 canonical/stateHash）。
        let completion = match self.action_completions.get(state.id) {
          Some(ratio_str) => action_parse_ratio(ratio_str)
          None => None
        }
        let milestone = match self.action_milestones.get(state.id) {
          Some(name) => Some(name)
          None => None
        }
        let due_at = match self.action_due_dates.get(state.id) {
          Some(iso) => Some(iso)
          None => None
        }
        actions.push(
          (
            id,
            {
              id: state.id,
              description: state.description,
              reason,
              assignee: owner,
              key: state.key,
              priority: state.priority,
              status,
              depends_on: state.depends_on.copy(),
              requires_approval: state.requires_approval,
              retry_plan: action_retry_plan(state),
              storage_key: id,
              completion,
              milestone,
              due_at,
            },
          ),
        )
      }
      None => ()
    }
  }
  actions
}

///|
fn Box::action_views(self : Box, agent_id : String) -> Array[Action] {
  let owner = match self.field_state(self.task_id, "owner") {
    Some(state) => Some(state.value)
    None => None
  }
  let result = self.derived_action_views(agent_id)
  let key_index : Map[String, Int32] = Map([])
  let id_index : Map[String, Int32] = Map([])
  let dedup_keys : Array[String] = []
  for index in 0..<result.length() {
    let dedup_key = result[index].key + "\u{1f}"
    key_index.set(dedup_key, index)
    id_index.set(result[index].id, index)
    dedup_keys.push(dedup_key)
  }
  for item in self.persisted_action_views(owner) {
    let (storage_key, action) = item
    // 同一 key 只有同一创建作者才视为重复：跨 Agent 的相同 key 必须共存，
    // 但保留原有 plan_id / action key 的对外格式不变。
    let dedup_key = action.key + "\u{1f}" + storage_key_author(storage_key)
    let mut target = -1
    match key_index.get(dedup_key) {
      Some(index) => target = index
      None => ()
    }
    if target < 0 {
      match id_index.get(action.id) {
        Some(index) => target = index
        None => ()
      }
    }
    if target >= 0 {
      let old_dedup = dedup_keys[target]
      let old_id = result[target].id
      result[target] = action
      if old_dedup != dedup_key {
        key_index.remove(old_dedup)
        key_index.set(dedup_key, target)
        dedup_keys[target] = dedup_key
      }
      if old_id != action.id {
        id_index.remove(old_id)
        id_index.set(action.id, target)
      }
    } else {
      let index = result.length()
      key_index.set(dedup_key, index)
      id_index.set(action.id, index)
      dedup_keys.push(dedup_key)
      result.push(action)
    }
  }
  result.sort_by(fn(a, b) {
    let order = a.priority.compare(b.priority)
    if order != 0 {
      order
    } else {
      a.key.compare(b.key)
    }
  })
  result
}

///|
pub fn Box::actions(self : Box) -> Array[Action] {
  self.action_views(self.agent_id)
}

///|
fn Box::resolve_action(self : Box, action_id : String) -> ActionState? {
  match self.action_by_id(action_id) {
    Some(state) => return Some(state)
    None => ()
  }
  for action in self.action_views(self.agent_id) {
    if action.id == action_id {
      return Some({
        id: action.id,
        key: action.key,
        description: action.description,
        priority: action.priority,
        depends_on: action.depends_on.copy(),
        requires_approval: action.requires_approval,
        retry_delay: 0,
        retry_max: 0,
        attempts: 0,
        status: "pending",
        observation_id: "",
        plan_id: "",
      })
    }
  }
  None
}

///|
pub fn Box::add_action(
  self : Box,
  key : String,
  description : String,
  priority : String,
  depends_on? : Array[String],
  requires_approval? : Bool,
  retry_delay_minutes? : Int32,
  retry_max_attempts? : Int32,
  plan_id? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if key.is_blank() {
    return Err(EmptyActionKey)
  }
  if description.is_blank() {
    return Err(EmptyActionDescription)
  }
  if priority.is_blank() {
    return Err(EmptyActionPriority)
  }
  let dependencies = depends_on.unwrap_or([])
  for dependency in dependencies {
    if dependency.is_blank() {
      return Err(EmptyDependency)
    }
  }
  let delay = retry_delay_minutes.unwrap_or(0)
  let maximum = retry_max_attempts.unwrap_or(0)
  if delay < 0 || maximum < 0 {
    return Err(InvalidRetryPolicy)
  }
  if maximum > 0 && delay <= 0 {
    return Err(InvalidRetryPolicy)
  }
  let requires = requires_approval.unwrap_or(false)
  let plan = plan_id.unwrap_or("")
  let next_clock = self.clock + 1
  let id = "a" + next_clock.to_string()
  Ok(
    self.append(
      ActionStateSet(
        id,
        key,
        description,
        priority,
        action_depends_csv(dependencies),
        requires,
        delay,
        maximum,
        0,
        "pending",
        "",
        plan,
      ),
    ),
  )
}

///|
pub fn Box::approve_action(
  self : Box,
  action_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let state = match self.resolve_action(action_id) {
    Some(value) => value
    None => return Err(ActionNotFound)
  }
  if state.status == "done" {
    return Err(InvalidActionState)
  }
  Ok(
    self.append(
      ActionStateSet(
        state.id,
        state.key,
        state.description,
        state.priority,
        action_depends_csv(state.depends_on),
        state.requires_approval,
        state.retry_delay,
        state.retry_max,
        state.attempts,
        "approved",
        state.observation_id,
        state.plan_id,
      ),
    ),
  )
}

///|
pub fn Box::complete_action(
  self : Box,
  action_id : String,
  observation : ObservationInput,
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let state = match self.resolve_action(action_id) {
    Some(value) => value
    None => return Err(ActionNotFound)
  }
  if state.status == "done" {
    return Err(InvalidActionState)
  }
  if state.requires_approval && state.status != "approved" {
    return Err(InvalidActionState)
  }
  let task = observation.task_ref.unwrap_or(self.task_id)
  let observation_event = match
    self.add_observation(
      observation.tool,
      observation.status,
      observation.summary,
      task_id=task,
      output_ref=observation.output_ref.unwrap_or(""),
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let (observation_id, observation_status) = match observation_event.kind {
    ObservationAdded(id, _, status, _, _, _) => (id, status)
    _ => return Err(InvalidEvent)
  }
  let failed = failed_status(observation_status)
  let status = if failed { "failed" } else { "done" }
  let attempts = if failed { state.attempts + 1 } else { state.attempts }
  let status_event = self.append(
    ActionStateSet(
      state.id,
      state.key,
      state.description,
      state.priority,
      action_depends_csv(state.depends_on),
      state.requires_approval,
      state.retry_delay,
      state.retry_max,
      attempts,
      status,
      observation_id,
      state.plan_id,
    ),
  )
  Ok([observation_event, status_event])
}

///|
pub fn Box::plan(self : Box, goal : String) -> Result[PlanView, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if goal.is_blank() {
    return Err(EmptyGoal)
  }
  let plan_id = "plan:p" + (self.clock + 1).to_string()
  let first_event = match
    self.add_action(
      "plan:" + plan_id + ":write-test",
      "write test for " + goal,
      "P0",
      plan_id~,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let first_storage = first_event.id
  let first_id = match first_event.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => return Err(InvalidEvent)
  }
  let second_event = match
    self.add_action(
      "plan:" + plan_id + ":fix-code",
      "fix code for " + goal,
      "P0",
      depends_on=[first_id],
      plan_id~,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let second_storage = second_event.id
  let second_id = match second_event.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => return Err(InvalidEvent)
  }
  let third_event = match
    self.add_action(
      "plan:" + plan_id + ":rerun-tests",
      "rerun tests for " + goal,
      "P0",
      depends_on=[second_id],
      plan_id~,
    ) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let third_storage = third_event.id
  let third_id = match third_event.kind {
    ActionStateSet(id, _, _, _, _, _, _, _, _, _, _, _) => id
    _ => return Err(InvalidEvent)
  }
  // 用实际展示编号填充 PlanView，保证返回当刻与 actions() 一致；
  // 若该 action 因同号冲突已被改名，也反映为当前展示编号而非过期载荷编号。
  let first_display = match self.action_by_id(first_id) {
    Some(state) => state.id
    None => first_id
  }
  let second_display = match self.action_by_id(second_id) {
    Some(state) => state.id
    None => second_id
  }
  let third_display = match self.action_by_id(third_id) {
    Some(state) => state.id
    None => third_id
  }
  let nodes : Array[PlanNode] = [
    {
      action_id: first_display,
      description: "write test for " + goal,
      priority: "P0",
      status: "pending",
      depends_on: [],
      storage_key: first_storage,
    },
    {
      action_id: second_display,
      description: "fix code for " + goal,
      priority: "P0",
      status: "blocked",
      depends_on: [first_display],
      storage_key: second_storage,
    },
    {
      action_id: third_display,
      description: "rerun tests for " + goal,
      priority: "P0",
      status: "blocked",
      depends_on: [second_display],
      storage_key: third_storage,
    },
  ]
  Ok({ id: plan_id, goal, nodes, })
}

///|
pub fn Store::add_action(
  self : Store,
  task_id : String,
  key : String,
  description : String,
  priority : String,
  depends_on? : Array[String],
  requires_approval? : Bool,
  retry_delay_minutes? : Int32,
  retry_max_attempts? : Int32,
  plan_id? : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) =>
      box.add_action(
        key,
        description,
        priority,
        depends_on?,
        requires_approval?,
        retry_delay_minutes?,
        retry_max_attempts?,
        plan_id?,
      )
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::approve_action(
  self : Store,
  task_id : String,
  action_id : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.approve_action(action_id)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::complete_action(
  self : Store,
  task_id : String,
  action_id : String,
  observation : ObservationInput,
) -> Result[Array[Event], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.complete_action(action_id, observation)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::actions(
  self : Store,
  task_id : String,
) -> Result[Array[Action], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.actions())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::plan(
  self : Store,
  task_id : String,
  goal : String,
) -> Result[PlanView, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.plan(goal)
    None => Err(TaskNotFound)
  }
}

// ──────────────────────────────────────────────────────────────
// I5：行动/计划增强——子任务完成度、里程碑、截止时间。
// 三者均走 SecuritySet 旁路（与 I2 named_refs 同模式），不进
// canonical、不进 stateHash——stateHash 契约零影响。
// ──────────────────────────────────────────────────────────────

///|
/// I5 helper：把旁路表里的 ratio 字符串解析为 Double，失败返回 None。
fn action_parse_ratio(text : String) -> Double? {
  Some(@string.parse_double(text)) catch {
    _ => None
  }
}

///|
/// I5：设置行动完成度（0.0-1.0）。归约进旁路表
/// `action_completions`，不进 canonical/stateHash。
pub fn Box::set_action_completion(
  self : Box,
  action_id : String,
  ratio : Double,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if ratio < 0.0 || ratio > 1.0 {
    return Err(InvalidCompletion)
  }
  // 校验 action 存在（resolve_action 会派生 derived actions，所以
  // 必须查持久表——只有持久 action 才能设旁路属性）。
  match self.action_by_id(action_id) {
    Some(_) => ()
    None => return Err(ActionNotFound)
  }
  Ok(
    self.append(
      SecuritySet("action_completion", action_id, "", ratio.to_string()),
    ),
  )
}

///|
/// I5：设置行动里程碑名。归约进旁路表 `action_milestones`，
/// 不进 canonical/stateHash。
pub fn Box::set_action_milestone(
  self : Box,
  action_id : String,
  milestone : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if milestone.is_blank() {
    return Err(EmptyMilestone)
  }
  match self.action_by_id(action_id) {
    Some(_) => ()
    None => return Err(ActionNotFound)
  }
  Ok(self.append(SecuritySet("action_milestone", action_id, "", milestone)))
}

///|
/// I5：设置行动截止时间（ISO 8601 字符串）。归约进旁路表
/// `action_due_dates`，不进 canonical/stateHash。
pub fn Box::set_action_due(
  self : Box,
  action_id : String,
  due_at : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if due_at.is_blank() {
    return Err(EmptyDueDate)
  }
  match self.action_by_id(action_id) {
    Some(_) => ()
    None => return Err(ActionNotFound)
  }
  Ok(self.append(SecuritySet("action_due", action_id, "", due_at)))
}

///|
/// I5：查询计划的整体完成度 = 该 plan 下所有行动完成度的均值
/// （未设置完成度的行动按 0.0 计入；done 状态的行动按 1.0 计入）。
/// 纯只读派生，不写事件。
pub fn Box::plan_completion(self : Box, plan_id : String) -> Double {
  let mut sum = 0.0
  let mut count = 0
  for id in self.action_ids {
    match self.actions.get(id) {
      Some(state) =>
        if state.plan_id == plan_id {
          count = count + 1
          if state.status == "done" {
            sum = sum + 1.0
          } else {
            match self.action_completions.get(state.id) {
              Some(ratio_str) =>
                match action_parse_ratio(ratio_str) {
                  Some(ratio) => sum = sum + ratio
                  None => ()
                }
              None => ()
            }
          }
        }
      None => ()
    }
  }
  if count == 0 {
    0.0
  } else {
    sum / count.to_double()
  }
}
