///|
pub fn Box::permission(self : Box, agent_id : String) -> String {
  // 优先级：直接权限 > 所属组权限（继承）> 角色默认 > 默认 write。
  match self.permissions.get(agent_id) {
    Some(value) => return value
    None => ()
  }
  // G5：组继承——agent 所属组里最高权限的组权限（write > read > none）。
  let group_access = self.group_access_for(agent_id)
  if group_access.is_some() {
    return group_access.unwrap()
  }
  // G5：角色默认——admin=write，其余角色默认 read。
  match self.agent_roles.get(agent_id) {
    Some(role) if role == "admin" => return "write"
    Some(_) => return "read"
    None => ()
  }
  "write"
}

///|
/// G5：agent 所属组的最高权限。遍历 group_members 找所有含 agent 的组，
/// 取这些组权限里最高的（write > read > none）。
fn Box::group_access_for(self : Box, agent_id : String) -> String? {
  let mut best : String? = None
  for key in self.group_members.keys() {
    // key = group + "\u{1f}" + agent
    let parts = key.split("\u{1f}").to_array()
    if parts.length() == 2 && parts[1].to_string() == agent_id {
      let group = parts[0].to_string()
      match self.group_perms.get(group) {
        Some(access) => best = higher_access(best, access)
        None => ()
      }
    }
  }
  best
}

///|
fn higher_access(current : String?, candidate : String) -> String? {
  // 优先级 write > read > none。
  let rank = fn(a : String) -> Int32 {
    if a == "write" {
      2
    } else if a == "read" {
      1
    } else {
      0
    }
  }
  match current {
    Some(existing) =>
      if rank(candidate) > rank(existing) {
        Some(candidate)
      } else {
        Some(existing)
      }
    None => Some(candidate)
  }
}

///|
pub fn Box::can_read(self : Box, agent_id : String) -> Bool {
  self.permission(agent_id) != "none"
}

///|
pub fn Box::can_write(self : Box, agent_id : String) -> Bool {
  // H4：盒级只读副本标志优先——无论 agent 权限如何，只读副本拒绝所有用户写。
  if self.read_only {
    return false
  }
  let access = self.permission(agent_id)
  access != "read" && access != "none"
}

///|
/// H4：设置/清除盒级只读副本标志。只读标志为旁路归约态，**不进 canonical、
/// 不进 stateHash**——纯本地策略。设置后所有用户写路径（can_write 检查点）
/// 返回 PermissionDenied；内部再同步路径（apply_events_incremental / merge_events /
/// apply_one_event）不经 can_write，仍可把源端事件重放进副本。
pub fn Box::set_read_only(self : Box, flag : Bool) -> Unit {
  self.read_only = flag
}

///|
/// H4：查询盒是否为只读副本。
pub fn Box::is_read_only(self : Box) -> Bool {
  self.read_only
}

///|
pub fn Box::set_permission(
  self : Box,
  agent_id : String,
  access : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if agent_id.is_blank() {
    return Err(EmptyAgentId)
  }
  if access != "read" && access != "write" && access != "none" {
    return Err(InvalidAccess)
  }
  Ok(self.append(SecuritySet("permission", agent_id, "", access)))
}

///|
/// G5：给 agent 赋角色（如 "admin"/"viewer"）。角色映射为默认 access：
/// admin=write，其余角色=read。角色表是旁路归约态，不进 canonical。
pub fn Box::set_role(
  self : Box,
  agent_id : String,
  role : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if agent_id.is_blank() || role.is_blank() {
    return Err(EmptyAgentId)
  }
  Ok(self.append(SecuritySet("role", agent_id, "", role)))
}

///|
/// G5：把 agent 加入组。组权限由 set_group_permission 定义，成员继承组权限。
pub fn Box::add_to_group(
  self : Box,
  group : String,
  agent_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if group.is_blank() || agent_id.is_blank() {
    return Err(EmptyAgentId)
  }
  Ok(self.append(SecuritySet("group_member", group, agent_id, "1")))
}

///|
/// G5：给组授权（read/write/none）。组成员继承该权限（取最高）。
pub fn Box::set_group_permission(
  self : Box,
  group : String,
  access : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if group.is_blank() {
    return Err(EmptyAgentId)
  }
  if access != "read" && access != "write" && access != "none" {
    return Err(InvalidAccess)
  }
  Ok(self.append(SecuritySet("group_perm", group, "", access)))
}

///|
pub fn Box::set_field_visibility(
  self : Box,
  field : String,
  agent_id : String,
  visible : Bool,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if contains_unit_separator(field) {
    return Err(InvalidKey)
  }
  if agent_id.is_blank() {
    return Err(EmptyAgentId)
  }
  Ok(
    self.append(
      SecuritySet(
        "visibility",
        field,
        agent_id,
        if visible {
          "1"
        } else {
          "0"
        },
      ),
    ),
  )
}

///|
pub fn Box::set_sensitive(
  self : Box,
  field : String,
  sensitive : Bool,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if contains_unit_separator(field) {
    return Err(InvalidKey)
  }
  Ok(
    self.append(
      SecuritySet("sensitive", field, "", if sensitive { "1" } else { "0" }),
    ),
  )
}

///|
/// G7：设置字段的脱敏策略。mode ∈
/// - `full`（默认，等同 set_sensitive 的 `***` 全遮）
/// - `partial`（首尾各保留最多 2 字符，中间 `*`）
/// - `hash`（输出 `sha256(value)` 前 12 hex，可比对不可逆）
/// 策略为旁路归约态（SecuritySet("smode",...) 事件派生），不进 canonical、
/// 不进 stateHash。未设策略时敏感字段按 `full` 处理（向后兼容旧行为）。
pub fn Box::set_sensitive_mode(
  self : Box,
  field : String,
  mode : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if contains_unit_separator(field) {
    return Err(InvalidKey)
  }
  if mode != "full" && mode != "partial" && mode != "hash" {
    return Err(InvalidAccess)
  }
  Ok(self.append(SecuritySet("smode", field, "", mode)))
}

///|
/// G7：取字段脱敏策略（缺省 `full`）。
fn Box::sensitive_mode(self : Box, field : String) -> String {
  match self.sensitive_modes.get(field) {
    Some(value) => value
    None => "full"
  }
}

///|
/// G7：纯脱敏函数。按 mode 把敏感值打码——
/// - full → `***`
/// - partial → 首尾各保留最多 2 字符，中间以 `*` 连接（短串全遮）
/// - hash → `sha256(value)` 前 12 hex 前缀 `hash:`
fn redact_value(value : String, mode : String) -> String {
  if mode == "partial" {
    let len = value.length()
    if len <= 4 {
      "***"
    } else {
      let head = value[0:2].to_owned()
      let tail = value[len - 2:].to_owned()
      head + "***" + tail
    }
  } else if mode == "hash" {
    "hash:" + sha256_hex(value)[0:12].to_owned()
  } else {
    "***"
  }
}

///|
fn Box::is_field_visible(self : Box, field : String, agent_id : String) -> Bool {
  match self.field_visibility.get(field + "\u{1f}" + agent_id) {
    Some(value) => value
    None => true
  }
}

///|
fn Box::is_sensitive_field(self : Box, field : String) -> Bool {
  match self.sensitive_fields.get(field) {
    Some(value) => value
    None => false
  }
}

///|
fn Box::build_integrity_ledger(self : Box) -> String {
  let (ordered, _, _) = self.build_event_index()
  // P2-10：Array 收集 + join 替代循环内 String 累加——原 `output = output +`
  // 每次拼接分配新串（长度递增），n 条事件的字节拷贝总量 O(n²)
  // （10k 盒 ≈ GB 级内存流量）；join 为 O(n) 总量。语义等价：join("\n")
  // 与「行间插 \n」逐字节一致。
  let lines : Array[String] = []
  for index in 0..<ordered.length() {
    lines.push(
      ordered[index].id + "|" + sha256_hex(encode_event(ordered[index])),
    )
  }
  lines.join("\n")
}

///|
pub fn Box::seal_integrity(self : Box) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let ledger = self.build_integrity_ledger()
  Ok(self.append(SecuritySet("seal", "", "", ledger)))
}

///|
pub fn Box::verify_events(self : Box, events : Array[Event]) -> IntegrityReport {
  let ledger = match self.integrity_ledger {
    Some(value) => value
    None =>
      return {
        ok: true,
        tampered_position: 0,
        checked: 0,
        expected_hash: None,
        actual_hash: None,
      }
  }
  let ordered = sorted_events(events)
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  let positions : Map[String, Int32] = Map([])
  let by_id : Map[String, Event] = Map([])
  let dropped_int = dropped.to_int()
  for index in 0..<ordered.length() {
    positions.set(ordered[index].id, dropped + index + 1)
    by_id.set(ordered[index].id, ordered[index])
  }
  let lines = Array::from_iter(ledger.split("\n"))
  let mut checked = 0
  for index in 0..<lines.length() {
    let line = lines[index].trim()
    if line.is_empty() {
      continue
    }
    // 前缀事件已 compact 进 base，无法再逐条校验（其哈希不可得），跳过而非判篡改。
    if index + 1 <= dropped_int {
      continue
    }
    let parts = Array::from_iter(line.split("|"))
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
        let actual = sha256_hex(encode_event(event))
        if actual != expected {
          return {
            ok: false,
            tampered_position: match positions.get(id) {
              Some(value) => value
              None => index + 1
            },
            checked,
            expected_hash: Some("sha256:" + expected),
            actual_hash: Some("sha256:" + actual),
          }
        }
      }
      None =>
        return {
          ok: false,
          tampered_position: index + 1,
          checked,
          expected_hash: Some("sha256:" + expected),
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
pub fn Box::verify_integrity(self : Box) -> IntegrityReport {
  self.verify_events(self.events())
}

///|
/// G8：base 段完整性校验。compact 后前缀事件已从 events() 归约进 base，
/// `verify_events` 无法逐条哈希（其原始事件体不再可得）——此前这些 base
/// 段处于校验盲区。本函数用 stateHash 作 base 段的整体完整性证明：
/// `stateHash = sha256(replay(base 归约态 ++ suffix 事件))`，base 段任何
/// 篡改（facts/tasks/... 任一行被改）都会使 stateHash 漂移。
///
/// 期望 stateHash 由调用方锚定——典型来源：`compact` 返回的
/// `CompactReport.state_hash`，或外部可信快照。纯校验函数，**不改变任何
/// 归约态**，stateHash 契约零影响。与 verify_events 互补：后者管未 compact
/// 的增量事件，本函数管 compact 进 base 的归约态。
pub fn Box::verify_base(
  self : Box,
  expected_state_hash : String,
) -> IntegrityReport {
  let actual = self.state_hash()
  if actual == expected_state_hash {
    {
      ok: true,
      tampered_position: 0,
      checked: 1,
      expected_hash: Some(expected_state_hash),
      actual_hash: Some(actual),
    }
  } else {
    {
      ok: false,
      tampered_position: 0,
      checked: 1,
      expected_hash: Some(expected_state_hash),
      actual_hash: Some(actual),
    }
  }
}

///|
pub fn Store::set_permission(
  self : Store,
  task_id : String,
  agent_id : String,
  access : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_permission(agent_id, access)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_field_visibility(
  self : Store,
  task_id : String,
  field : String,
  agent_id : String,
  visible : Bool,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_field_visibility(field, agent_id, visible)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::set_sensitive(
  self : Store,
  task_id : String,
  field : String,
  sensitive : Bool,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.set_sensitive(field, sensitive)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::seal_integrity(
  self : Store,
  task_id : String,
) -> Result[Event, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => box.seal_integrity()
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::verify_integrity(
  self : Store,
  task_id : String,
) -> Result[IntegrityReport, LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.verify_integrity())
    None => Err(TaskNotFound)
  }
}

///|
/// I2：命名引用——在盒内打一个命名时间点标签（ref_name → event_id）。
/// 与 fork 语义区分：named_ref 是同盒内轻量指针（不复制事件流），fork 是
/// 独立 box 副本。旁路归约态，不进 canonical/stateHash。
pub fn Box::tag_ref(
  self : Box,
  name : String,
  event_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if name.is_blank() || event_id.is_blank() {
    return Err(EmptyAgentId)
  }
  Ok(self.append(SecuritySet("ref", name, "", event_id)))
}

///|
/// I2：解析命名引用 → event_id（None = 未定义）。
pub fn Box::resolve_ref(self : Box, name : String) -> String? {
  self.named_refs.get(name)
}

///|
fn compare_ref_name(a : (String, String), b : (String, String)) -> Int32 {
  a.0.compare(b.0)
}

///|
/// I2：列出所有命名引用（按名称排序，确定性输出）。
pub fn Box::list_refs(self : Box) -> Array[(String, String)] {
  let out : Array[(String, String)] = []
  for kv in self.named_refs {
    out.push((kv.0, kv.1))
  }
  out.sort_by(compare_ref_name)
  out
}

///|
/// I2：按命名引用取快照——先 resolve_ref 得 event_id，再 snapshot_at。
pub fn Box::snapshot_at_ref(
  self : Box,
  name : String,
) -> Result[BoxSnapshot, LoomError] {
  match self.named_refs.get(name) {
    Some(event_id) => self.snapshot_at(event_id)
    None => Err(TaskNotFound)
  }
}
