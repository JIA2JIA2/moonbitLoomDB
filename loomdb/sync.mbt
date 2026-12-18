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
    strategy != "counter" {
    return Err(InvalidMergeStrategy)
  }
  Ok(self.append(MergeStrategySet(field, strategy)))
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
  let clocks : Map[String, Int32] = Map([])
  for event in self.build_event_index().0 {
    let current = match clocks.get(event.author) {
      Some(value) => value
      None => 0
    }
    if event.clock > current {
      clocks.set(event.author, event.clock)
    }
  }
  match self.base {
    Some(base) =>
      if !base.last_event_id.is_blank() {
        let parts = Array::from_iter(base.last_event_id.split("#"))
        if parts.length() > 0 {
          let author = parts[0].to_owned()
          let current = match clocks.get(author) {
            Some(value) => value
            None => 0
          }
          if base.clock > current {
            clocks.set(author, base.clock)
          }
        }
      }
    None => ()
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
pub fn Box::conflict_log(self : Box) -> Array[ConflictEntry] {
  let conflicts : Array[ConflictEntry] = []
  let field_values : Map[String, String] = Map([])
  let field_events : Map[String, String] = Map([])
  let fact_values : Map[String, String] = Map([])
  let fact_events : Map[String, String] = Map([])
  for event in self.build_event_index().0 {
    match event.kind {
      TaskFieldSet(task_id, field, value) =>
        if task_id == self.task_id {
          let counter = match self.merge_strategies.get(field) {
            Some(strategy) => strategy == "counter"
            None => false
          }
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
  conflicts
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
pub fn merge_three_way(base : Box, a : Box, b : Box) -> Result[Box, LoomError] {
  if a.template != b.template || a.template != base.template {
    return Err(TemplateMismatch)
  }
  if a.base is Some(_) || b.base is Some(_) {
    return Err(CompactedSource)
  }
  let a_set = event_set(a.events)
  let b_set = event_set(b.events)
  for event in base.events {
    if !a_set.contains(event.id) || !b_set.contains(event.id) {
      return Err(ImportFailed)
    }
  }
  // 跨 taskId：rewrite b 的 task kind 事件归 a.task_id
  let events_to_merge = if a.task_id != b.task_id {
    b.events.map(fn(e) { rewrite_event_for_task(e, "", a.task_id) })
  } else {
    b.events
  }
  // B2：后缀判定（与 merge_events 内部同输入同口径）——纯新增形态
  // deep 拷贝派生状态走增量免 rebuild，否则现状全量路径。
  let deep = merge_suffix_eligible(a.events, events_to_merge)
  let merged = a.copy_box_for_merge(deep=deep)
  match merged.merge_events(events_to_merge) {
    Ok(_) => Ok(merged)
    Err(error) => Err(error)
  }
}

///|
pub fn sign_event(event : Event, secret : String) -> String {
  "sig:sha256:" + sha256_hex(encode_event(event) + "\u{1f}" + secret)
}

///|
pub fn verify_event(event : Event, signature : String, secret : String) -> Bool {
  signature == sign_event(event, secret)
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
    let event : Event = { id, author, clock, kind, }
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
  let base = match self.boxes.get(base_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let a = match self.boxes.get(a_id) {
    Some(value) => value
    None => return Err(TaskNotFound)
  }
  let b = match self.boxes.get(b_id) {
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
  match self.boxes.get(task_id) {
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
  match self.boxes.get(task_id) {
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
  match self.boxes.get(task_id) {
    Some(box) => box.merge_candidates(field)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::version_vector(
  self : Store,
  task_id : String,
) -> Result[Array[VersionEntry], LoomError] {
  match self.boxes.get(task_id) {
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
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.delta_sync(vector))
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::conflict_log(
  self : Store,
  task_id : String,
) -> Result[Array[ConflictEntry], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.conflict_log())
    None => Err(TaskNotFound)
  }
}
