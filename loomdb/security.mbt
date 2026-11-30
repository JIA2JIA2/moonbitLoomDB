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
  let ordered = sorted_events(self.events)
  let mut output = ""
  for index in 0..<ordered.length() {
    if index > 0 {
      output = output + "\n"
    }
    output = output +
      ordered[index].id +
      "|" +
      sha256_hex(encode_event(ordered[index]))
  }
  output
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
fn hex_value(code : Int32) -> Int32? {
  let zero = '0'.to_int()
  let nine = '9'.to_int()
  let lower_a = 'a'.to_int()
  let lower_f = 'f'.to_int()
  if code >= zero && code <= nine {
    Some(code - zero)
  } else if code >= lower_a && code <= lower_f {
    Some(code - lower_a + 10)
  } else {
    None
  }
}

///|
pub fn Box::encrypt(self : Box, key : String) -> Result[String, LoomError] {
  if key.is_blank() {
    return Err(InvalidKey)
  }
  let plaintext = self.export_text()
  let payload = "sha256:" + sha256_hex(plaintext) + "\n" + plaintext
  let key_hex = sha256_hex(key)
  let key_length = key_hex.length()
  let mut cipher = "LOOMENC1\n"
  let mut index = 0
  for char in payload {
    let code = char.to_int()
    for shift in [20, 16, 12, 8, 4, 0] {
      let plain_digit = (code >> shift) & 0xF
      let key_char = key_hex[index % key_length]
      let key_digit = match hex_value(key_char.to_int()) {
        Some(value) => value
        None => return Err(IntegrityFailed)
      }
      cipher = cipher + hex_digit(plain_digit ^ key_digit).to_string()
      index = index + 1
    }
  }
  Ok(cipher)
}

///|
pub fn decrypt_box(
  data : String,
  key : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if key.is_blank() {
    return Err(InvalidKey)
  }
  if !data.has_prefix("LOOMENC1\n") {
    return Err(IntegrityFailed)
  }
  let body = data[9:].to_owned()
  if body.length() % 6 != 0 {
    return Err(IntegrityFailed)
  }
  let key_hex = sha256_hex(key)
  let key_length = key_hex.length()
  let mut payload = ""
  let mut index = 0
  let mut offset = 0
  while offset < body.length() {
    let mut code = 0
    for digit_index in 0..<6 {
      let cipher_char = body[offset + digit_index]
      let cipher_digit = match hex_value(cipher_char.to_int()) {
        Some(value) => value
        None => return Err(IntegrityFailed)
      }
      let key_digit = match hex_value(key_hex[index % key_length].to_int()) {
        Some(value) => value
        None => return Err(IntegrityFailed)
      }
      code = (code << 4) | (cipher_digit ^ key_digit)
      index = index + 1
    }
    let char = match code.to_char() {
      Some(value) => value
      None => return Err(IntegrityFailed)
    }
    payload = payload + char.to_string()
    offset = offset + 6
  }
  if payload.length() < 72 || payload[71].to_int() != '\n'.to_int() {
    return Err(IntegrityFailed)
  }
  let expected = payload[0:71].to_owned()
  let plaintext = payload[72:].to_owned()
  if expected != "sha256:" + sha256_hex(plaintext) {
    return Err(IntegrityFailed)
  }
  match agent_id {
    Some(value) => import_box(plaintext, value)
    None => import_box(plaintext, "agent:restored")
  }
}

///|
pub fn Store::set_permission(
  self : Store,
  task_id : String,
  agent_id : String,
  access : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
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
  match self.boxes.get(task_id) {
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
  match self.boxes.get(task_id) {
    Some(box) => box.set_sensitive(field, sensitive)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::seal_integrity(
  self : Store,
  task_id : String,
) -> Result[Event, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.seal_integrity()
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::verify_integrity(
  self : Store,
  task_id : String,
) -> Result[IntegrityReport, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.verify_integrity())
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::encrypt_box(
  self : Store,
  task_id : String,
  key : String,
) -> Result[String, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.encrypt(key)
    None => Err(TaskNotFound)
  }
}
