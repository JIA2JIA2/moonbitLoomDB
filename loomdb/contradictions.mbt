///|
pub fn Box::contradictions(self : Box) -> Array[FactContradiction] {
  let grouped : Map[String, Map[String, Event]] = Map([])
  for event in sorted_events(self.events) {
    match event.kind {
      FactSet(subject, predicate, object, _, _, _, _) => {
        let key = subject + "\u{1f}" + predicate
        let entries = grouped.get_or_init(key, fn() {
          let inner : Map[String, Event] = Map([])
          inner
        })
        entries.set(object, event)
      }
      _ => ()
    }
  }
  let keys = Array::from_iter(grouped.keys())
  keys.sort_by(fn(a, b) { a.compare(b) })
  let result : Array[FactContradiction] = []
  for key in keys {
    let state = self.facts.get(key)
    let hidden = match state {
      Some(value) => value.retracted
      None => true
    }
    if hidden {
      continue
    }
    let entries = match grouped.get(key) {
      Some(value) => value
      None => continue
    }
    if entries.length() < 2 {
      continue
    }
    let values = Array::from_iter(entries.keys())
    values.sort_by(fn(a, b) { a.compare(b) })
    let owners : Map[String, Unit] = Map([])
    let event_ids : Array[String] = []
    let sources : Array[String?] = []
    let authors : Array[String] = []
    for value in values {
      let event = match entries.get(value) {
        Some(value) => value
        None => continue
      }
      let source = match event.kind {
        FactSet(_, _, _, _, _, source, _) => source
        _ => None
      }
      let owner = match source {
        Some(value) => value
        None => event.author
      }
      owners.set(owner, ())
      event_ids.push(event.id)
      sources.push(source)
      authors.push(event.author)
    }
    if owners.length() >= 2 {
      let parts = Array::from_iter(key.split("\u{1f}"))
      if parts.length() == 2 {
        result.push({
          subject: parts[0].to_owned(),
          predicate: parts[1].to_owned(),
          event_ids,
          values,
          sources,
          authors,
        })
      }
    }
  }
  result
}

///|
pub fn Store::contradictions(
  self : Store,
  task_id : String,
) -> Result[Array[FactContradiction], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => Ok(box.contradictions())
    None => Err(TaskNotFound)
  }
}
