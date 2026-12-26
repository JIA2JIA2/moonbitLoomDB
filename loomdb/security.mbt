///|
pub fn Box::permission(self : Box, agent_id : String) -> String {
  match self.permissions.get(agent_id) {
    Some(value) => value
    None => "write"
  }
}

///|
pub fn Box::can_read(self : Box, agent_id : String) -> Bool {
  self.permission(agent_id) != "none"
}

///|
pub fn Box::can_write(self : Box, agent_id : String) -> Bool {
  let access = self.permission(agent_id)
  access != "read" && access != "none"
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
