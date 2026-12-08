///|
fn Box::search_index(self : Box) -> Array[SearchHit] {
  match self.search_index_cache {
    Some(cached) => cached
    None => {
      let result = self.build_search_index_inner()
      self.search_index_cache = Some(result)
      // 填充 id_index 供后续增量 patch 使用
      self.search_index_id_index = Map([])
      for index in 0..<result.length() {
        let hit = result[index]
        let key = hit.kind + ":" + hit.id
        self.search_index_id_index.set(key, index)
      }
      result
    }
  }
}

///|
fn Box::build_search_index_inner(self : Box) -> Array[SearchHit] {
  let (ordered, event_positions, _) = self.build_event_index()
  let source_positions : Map[String, (String, Int32)] = Map([])
  for event in ordered {
    let position = match event_positions.get(event.id) {
      Some(p) => p
      None => 0
    }
    match event.kind {
      FactSet(subject, predicate, _, _, _, _, _) =>
        source_positions.set(
          "fact:" + subject + "\u{1f}" + predicate,
          (event.id, position),
        )
      DecisionAdded(_, _, _, _, _) => ()
      DependencyAdded(_, dependency) =>
        source_positions.set("dependency:" + dependency, (event.id, position))
      _ => ()
    }
  }
  let hits : Array[SearchHit] = []
  for fact in self.fact_views(self.now, "key") {
    let fields : Map[String, String] = Map([])
    fields.set("subject", fact.subject)
    fields.set("predicate", fact.predicate)
    fields.set("object", fact.object)
    let source = match
      source_positions.get("fact:" + fact.subject + "\u{1f}" + fact.predicate) {
      Some(value) => value
      None => (fact.event_id, 0)
    }
    let (event_id, position) = source
    hits.push({
      kind: "fact",
      id: fact.subject + "#" + fact.predicate,
      text: fact.subject + "#" + fact.predicate + "=" + fact.object,
      task_id: self.task_id,
      event_id,
      position,
      fields,
    })
  }
  for storage_key in self.decision_ids {
    match self.decisions.get(storage_key) {
      Some(decision) => {
        let fields : Map[String, String] = Map([])
        fields.set("question", decision.question)
        fields.set("choice", decision.choice)
        fields.set("rationale", decision.rationale)
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        let mut text = decision.id +
          ": " +
          decision.question +
          " -> " +
          decision.choice
        if !decision.rationale.is_blank() {
          text = text + " (" + decision.rationale + ")"
        }
        hits.push({
          kind: "decision",
          id: decision.id,
          text,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for storage_key in self.observation_ids {
    match self.observations.get(storage_key) {
      Some(observation) => {
        let fields : Map[String, String] = Map([])
        fields.set("tool", observation.tool)
        fields.set("status", observation.status)
        fields.set("summary", observation.summary)
        // storage_key 是事件坐标（旧 compact base 为逻辑编号），
        // event 位置按它查找；对外展示 id 用消解后的逻辑编号。
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        hits.push({
          kind: "observation",
          id: observation.id,
          text: observation.id +
          ": " +
          observation.tool +
          " " +
          observation.status +
          " " +
          observation.summary,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for storage_key in self.artifact_ids {
    match self.artifacts.get(storage_key) {
      Some(artifact) => {
        let fields : Map[String, String] = Map([])
        fields.set("name", artifact.name)
        fields.set("uri", artifact.uri)
        fields.set("contentHash", artifact.content_hash)
        let position = match event_positions.get(storage_key) {
          Some(p) => p
          None => 0
        }
        hits.push({
          kind: "artifact",
          id: artifact.id,
          text: artifact.id + ": " + artifact.name + " -> " + artifact.uri,
          task_id: self.task_id,
          event_id: storage_key,
          position,
          fields,
        })
      }
      None => ()
    }
  }
  for dependency in self.dependency_views() {
    let fields : Map[String, String] = Map([])
    fields.set("dependency", dependency.dependency)
    let position = match event_positions.get(dependency.event_id) {
      Some(value) => value
      None => 0
    }
    hits.push({
      kind: "dependency",
      id: dependency.dependency,
      text: dependency.dependency,
      task_id: self.task_id,
      event_id: dependency.event_id,
      position,
      fields,
    })
  }
  hits.sort_by(fn(a, b) {
    let by_position = a.position.compare(b.position)
    if by_position != 0 {
      by_position
    } else {
      let by_kind = a.kind.compare(b.kind)
      if by_kind != 0 {
        by_kind
      } else {
        a.id.compare(b.id)
      }
    }
  })
  hits
}

///|
pub fn Box::search(
  self : Box,
  text : String,
) -> Result[Array[SearchHit], LoomError] {
  if text.is_blank() {
    return Err(InvalidQuery)
  }
  let hits : Array[SearchHit] = []
  for hit in self.search_index() {
    if hit.text.contains(text) {
      hits.push(hit)
    }
  }
  Ok(hits)
}

///|
fn Box::cursor_position(
  self : Box,
  cursor : String,
) -> Result[Int32, LoomError] {
  if cursor.is_blank() {
    return Ok(-1)
  }
  match parse_snapshot_at(cursor) {
    Some(value) => Ok(value)
    None => {
      let (_, positions, _) = self.build_event_index()
      match positions.get(cursor) {
        Some(pos) => Ok(pos)
        None => Err(InvalidQuery)
      }
    }
  }
}

///|
fn Box::build_event_index(
  self : Box,
) -> (Array[Event], Map[String, Int32], Int32) {
  match self.event_index_cache {
    Some(cached) => cached
    None => {
      let ordered = sorted_events(self.events)
      let dropped = match self.base {
        Some(base) => base.events_dropped
        None => 0
      }
      let positions : Map[String, Int32] = Map([])
      for index in 0..<ordered.length() {
        positions.set(ordered[index].id, dropped + index + 1)
      }
      let result = (ordered, positions, dropped)
      self.event_index_cache = Some(result)
      result
    }
  }
}

///|
pub fn Box::query(
  self : Box,
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  let limit = match options.limit {
    Some(value) =>
      if value <= 0 {
        return Err(InvalidQuery)
      } else {
        Some(value)
      }
    None => None
  }
  let cursor = match options.cursor {
    Some(value) =>
      match self.cursor_position(value) {
        Ok(position) => position
        Err(error) => return Err(error)
      }
    None => -1
  }
  let hits : Array[SearchHit] = []
  let mut taken = 0
  for hit in self.search_index() {
    if hit.position <= cursor {
      continue
    }
    let kind_match = match options.kind {
      Some(kind) => hit.kind == kind
      None => true
    }
    if !kind_match {
      continue
    }
    let field_match = match options.field {
      Some(field) =>
        match hit.fields.get(field) {
          Some(value) =>
            match options.value {
              Some(expected) => value == expected
              None => true
            }
          None => false
        }
      None => true
    }
    if !field_match {
      continue
    }
    hits.push(hit)
    taken = taken + 1
    match limit {
      Some(maximum) => if taken >= maximum { break }
      None => ()
    }
  }
  Ok(hits)
}

///|
pub fn Box::aggregate(
  self : Box,
  group_by : String,
) -> Result[Array[AggregateGroup], LoomError] {
  let allowed = group_by == "kind" ||
    group_by == "tool" ||
    group_by == "status" ||
    group_by == "predicate" ||
    group_by == "subject" ||
    group_by == "choice" ||
    group_by == "dependency" ||
    group_by == "uri"
  if !allowed {
    return Err(InvalidQuery)
  }
  let counts : Map[String, Int32] = Map([])
  for hit in self.search_index() {
    let key = if group_by == "kind" {
      hit.kind
    } else {
      match hit.fields.get(group_by) {
        Some(value) => value
        None => continue
      }
    }
    let current = match counts.get(key) {
      Some(value) => value
      None => 0
    }
    counts.set(key, current + 1)
  }
  let groups : Array[AggregateGroup] = []
  for key in sorted_keys(counts) {
    match counts.get(key) {
      Some(count) => groups.push({ key, count, })
      None => ()
    }
  }
  Ok(groups)
}

///|
pub fn Box::stream_search(
  self : Box,
  text : String,
  cursor? : String,
) -> Result[SearchHit?, LoomError] {
  let hits = match self.search(text) {
    Ok(value) => value
    Err(error) => return Err(error)
  }
  let position = match cursor {
    Some(value) =>
      match self.cursor_position(value) {
        Ok(result) => result
        Err(error) => return Err(error)
      }
    None => -1
  }
  for hit in hits {
    if hit.position > position {
      return Ok(Some(hit))
    }
  }
  Ok(None)
}

///|
pub fn Box::recursive_dependencies(
  self : Box,
  max_depth : Int32,
) -> Result[Array[DependencyHop], LoomError] {
  if max_depth < 0 {
    return Err(InvalidQuery)
  }
  let hops : Array[DependencyHop] = []
  let seen : Map[String, Bool] = Map([])
  for start in self.decision_ids {
    let decision = match self.decisions.get(start) {
      Some(value) => value
      None => continue
    }
    let decision_display = decision.id
    let frontier : Array[(String, Int32)] = []
    for dependency in decision.depends_on {
      frontier.push((dependency, 1))
    }
    let visited : Map[String, Int32] = Map([])
    let mut index = 0
    while index < frontier.length() {
      let (dependency, depth) = frontier[index]
      index = index + 1
      if depth > max_depth {
        continue
      }
      let skip = match visited.get(dependency) {
        Some(previous) => previous <= depth
        None => false
      }
      if skip {
        continue
      }
      visited.set(dependency, depth)
      let key = decision_display + "\u{1f}" + dependency
      if !seen.contains(key) {
        seen.set(key, true)
        hops.push({ from: decision_display, to: dependency, depth, })
      }
      if depth < max_depth {
        match self.decision_by_id(dependency) {
          Some(next) =>
            for nested in next.depends_on {
              frontier.push((nested, depth + 1))
            }
          None => ()
        }
      }
    }
  }
  hops.sort_by(fn(a, b) {
    let by_from = a.from.compare(b.from)
    if by_from != 0 {
      by_from
    } else {
      let by_depth = a.depth.compare(b.depth)
      if by_depth != 0 {
        by_depth
      } else {
        a.to.compare(b.to)
      }
    }
  })
  Ok(hops)
}

///|
pub fn search_by_vector(
  query : Array[Double],
  vectors : Array[VectorEntry],
  limit? : Int32,
) -> Result[Array[VectorHit], LoomError] {
  if query.is_empty() {
    return Err(InvalidVector)
  }
  let maximum = match limit {
    Some(value) =>
      if value <= 0 {
        return Err(InvalidVector)
      } else {
        Some(value)
      }
    None => None
  }
  for entry in vectors {
    if entry.vector.length() != query.length() {
      return Err(InvalidVector)
    }
  }
  let hits : Array[VectorHit] = []
  for entry in vectors {
    let mut score = 0.0
    for index in 0..<query.length() {
      score = score + query[index] * entry.vector[index]
    }
    hits.push({ id: entry.id, score, })
  }
  hits.sort_by(fn(a, b) {
    if a.score > b.score {
      -1
    } else if a.score < b.score {
      1
    } else {
      a.id.compare(b.id)
    }
  })
  let result : Array[VectorHit] = []
  for index in 0..<hits.length() {
    match maximum {
      Some(maximum) => if index >= maximum { break }
      None => ()
    }
    result.push(hits[index])
  }
  Ok(result)
}

///|
pub fn Store::search(
  self : Store,
  task_id : String,
  text : String,
) -> Result[Array[SearchHit], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.search(text)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::query(
  self : Store,
  task_id : String,
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.query(options)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::aggregate(
  self : Store,
  task_id : String,
  group_by : String,
) -> Result[Array[AggregateGroup], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.aggregate(group_by)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::stream_search(
  self : Store,
  task_id : String,
  text : String,
  cursor? : String,
) -> Result[SearchHit?, LoomError] {
  match self.boxes.get(task_id) {
    Some(box) =>
      match cursor {
        Some(value) => box.stream_search(text, cursor=value)
        None => box.stream_search(text)
      }
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::recursive_dependencies(
  self : Store,
  task_id : String,
  max_depth : Int32,
) -> Result[Array[DependencyHop], LoomError] {
  match self.boxes.get(task_id) {
    Some(box) => box.recursive_dependencies(max_depth)
    None => Err(TaskNotFound)
  }
}

///|
pub fn Store::query_across(
  self : Store,
  task_ids : Array[String],
  options : QueryOptions,
) -> Result[Array[SearchHit], LoomError] {
  let hits : Array[SearchHit] = []
  for task_id in task_ids {
    let box = match self.boxes.get(task_id) {
      Some(value) => value
      None => return Err(TaskNotFound)
    }
    let filters : QueryOptions = {
      kind: options.kind,
      field: options.field,
      value: options.value,
      limit: None,
      cursor: None,
    }
    let found = match box.query(filters) {
      Ok(value) => value
      Err(error) => return Err(error)
    }
    for hit in found {
      hits.push(hit)
    }
  }
  hits.sort_by(fn(a, b) {
    let by_task = a.task_id.compare(b.task_id)
    if by_task != 0 {
      by_task
    } else {
      let by_position = a.position.compare(b.position)
      if by_position != 0 {
        by_position
      } else {
        let by_kind = a.kind.compare(b.kind)
        if by_kind != 0 {
          by_kind
        } else {
          a.id.compare(b.id)
        }
      }
    }
  })
  let result : Array[SearchHit] = []
  for index in 0..<hits.length() {
    match options.limit {
      Some(maximum) =>
        if maximum <= 0 {
          return Err(InvalidQuery)
        } else if index >= maximum {
          break
        }
      None => ()
    }
    result.push(hits[index])
  }
  Ok(result)
}

///|
pub fn Store::common_dependencies(
  self : Store,
  task_ids : Array[String],
) -> Result[Array[String], LoomError] {
  if task_ids.is_empty() {
    return Ok([])
  }
  let common : Map[String, Bool] = Map([])
  for index in 0..<task_ids.length() {
    let box = match self.boxes.get(task_ids[index]) {
      Some(value) => value
      None => return Err(TaskNotFound)
    }
    let dependencies = box.dependency_views()
    if index == 0 {
      for dependency in dependencies {
        common.set(dependency.dependency, true)
      }
    } else {
      let deps_set : Map[String, Bool] = Map([])
      for dependency in dependencies {
        deps_set.set(dependency.dependency, true)
      }
      for key in sorted_keys(common) {
        if !deps_set.contains(key) {
          common.remove(key)
        }
      }
    }
  }
  Ok(sorted_keys(common))
}
