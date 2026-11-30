///|
fn escape_field(value : String) -> String {
  value
  .replace_all(old="%", new="%25")
  .replace_all(old="|", new="%7C")
  .replace_all(old="\n", new="%0A")
  .replace_all(old="\r", new="%0D")
}

///|
fn compare_event(a : Event, b : Event) -> Int32 {
  let by_clock = a.clock.compare(b.clock)
  if by_clock != 0 {
    return by_clock
  }
  let by_author = a.author.compare(b.author)
  if by_author != 0 {
    return by_author
  }
  a.id.compare(b.id)
}

///|
fn sorted_events(events : Array[Event]) -> Array[Event] {
  let ordered = events.copy()
  ordered.sort_by(compare_event)
  ordered
}

///|
fn encode_kind(kind : EventKind) -> String {
  match kind {
    FactSet(subject, predicate, object) =>
      "fact|" +
      escape_field(subject) +
      "|" +
      escape_field(predicate) +
      "|" +
      escape_field(object)
    TaskFieldSet(task_id, field, value) =>
      "task|" +
      escape_field(task_id) +
      "|" +
      escape_field(field) +
      "|" +
      escape_field(value)
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      let previous = match supersedes {
        Some(value) => escape_field(value)
        None => ""
      }
      "decision|" +
      escape_field(id) +
      "|" +
      escape_field(question) +
      "|" +
      escape_field(choice) +
      "|" +
      escape_field(rationale) +
      "|" +
      previous
    }
    ObservationAdded(id, tool, status, summary, task_id) =>
      "obs|" +
      escape_field(id) +
      "|" +
      escape_field(tool) +
      "|" +
      escape_field(status) +
      "|" +
      escape_field(summary) +
      "|" +
      escape_field(task_id)
  }
}

///|
fn encode_event(event : Event) -> String {
  event.clock.to_string() +
  "|" +
  escape_field(event.author) +
  "|" +
  escape_field(event.id) +
  "|" +
  encode_kind(event.kind)
}

///|
fn fnv1a(text : String) -> UInt32 {
  let mut hash : UInt32 = 2166136261U
  for code_unit in text {
    hash = hash ^ code_unit.to_uint()
    hash = hash * 16777619U
  }
  hash
}

///|
fn hash_hex(text : String) -> String {
  let raw = fnv1a(text).to_string(radix=16)
  let mut prefix = ""
  for _ in 0..<(8 - raw.length()) {
    prefix = prefix + "0"
  }
  prefix + raw
}

///|
fn Box::canonical(self : Box) -> String {
  let ordered = sorted_events(self.events)
  let mut output = "loomdb:v1|" + escape_field(self.task_id)
  for event in ordered {
    output = output + "|" + encode_event(event)
  }
  output
}

///|
pub fn Box::state_hash(self : Box) -> String {
  hash_hex(self.canonical())
}
