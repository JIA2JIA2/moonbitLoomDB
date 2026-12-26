///|
// 事实事件是否在给定 now 下处于有效期（用于矛盾检测排除过期/未生效写入）。
fn fact_event_valid(
  valid_from : String?,
  valid_to : String?,
  now : String,
) -> Bool {
  let from_ok = match valid_from {
    Some(value) => now.compare(value) >= 0
    None => true
  }
  let to_ok = match valid_to {
    Some(value) => now.compare(value) <= 0
    None => true
  }
  from_ok && to_ok
}

///|
fn fact_event_value(event : Event) -> String {
  match event.kind {
    FactSet(_, _, object, _, _, _, _) => object
    _ => ""
  }
}

///|
fn fact_event_source(event : Event) -> String? {
  match event.kind {
    FactSet(_, _, _, _, _, source, _) => source
    _ => None
  }
}

///|
/// 矛盾检测：在同一 (subject,predicate) 下，按 owner(source 优先，否则 author)
/// 归并“最后有效写入”，应用 retraction 与 now 时效过滤后，若仍有 >=2 个不同取值
/// 则视为矛盾。避免把同 owner 覆盖掉的旧值、已撤回/过期值误报为冲突。
pub fn Box::contradictions(self : Box) -> Array[FactContradiction] {
  // key -> (owner -> 最后有效写入事件)
  let by_key : Map[String, Map[String, Event]] = Map([])
  for event in self.build_event_index().0 {
    match event.kind {
      FactSet(subject, predicate, _, valid_from, valid_to, source, _) => {
        if !fact_event_valid(valid_from, valid_to, self.now) {
          continue
        }
        let key = subject + "\u{1f}" + predicate
        let owners = by_key.get_or_init(key, fn() {
          let inner : Map[String, Event] = Map([])
          inner
        })
        let owner = match source {
          Some(value) => value
          None => event.author
        }
        owners.set(owner, event)
      }
      FactRetracted(subject, predicate) =>
        // 撤回清除该键所有 owner 的写入（后续新写入仍会重新计入）。
        by_key.set(subject + "\u{1f}" + predicate, Map([]))
      _ => ()
    }
  }
  let keys = Array::from_iter(by_key.keys())
  keys.sort_by(fn(a, b) { a.compare(b) })
  let result : Array[FactContradiction] = []
  for key in keys {
    let owners = match by_key.get(key) {
      Some(value) => value
      None => continue
    }
    // 按取值归并，保留该取值下最新的写入事件。
    let value_events : Map[String, Event] = Map([])
    for owner in owners.keys() {
      match owners.get(owner) {
        Some(event) => {
          let object = fact_event_value(event)
          let keep = match value_events.get(object) {
            Some(existing) =>
              event.clock > existing.clock ||
              (
                event.clock == existing.clock &&
                event.id.compare(existing.id) > 0
              )
            None => true
          }
          if keep {
            value_events.set(object, event)
          }
        }
        None => ()
      }
    }
    if value_events.length() < 2 {
      continue
    }
    let values = Array::from_iter(value_events.keys())
    values.sort_by(fn(a, b) { a.compare(b) })
    let event_ids : Array[String] = []
    let sources : Array[String?] = []
    let authors : Array[String] = []
    for value in values {
      match value_events.get(value) {
        Some(event) => {
          event_ids.push(event.id)
          sources.push(fact_event_source(event))
          authors.push(event.author)
        }
        None => ()
      }
    }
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
  result
}

///|
pub fn Store::contradictions(
  self : Store,
  task_id : String,
) -> Result[Array[FactContradiction], LoomError] {
  match self.touch_and_get(task_id) {
    Some(box) => Ok(box.contradictions())
    None => Err(TaskNotFound)
  }
}
