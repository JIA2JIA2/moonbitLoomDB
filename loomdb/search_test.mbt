///|
test "full text search finds facts decisions and observations" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(
    box.add_decision("use which package manager", "pnpm", "pnpm lockfile"),
  )
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let hits = expect(box.search("pnpm"))
  assert_eq(hits.length(), 3)
  let kinds : Map[String, Bool] = Map([])
  for hit in hits {
    kinds.set(hit.kind, true)
  }
  assert_true(kinds.contains("fact"))
  assert_true(kinds.contains("decision"))
  assert_true(kinds.contains("observation"))
  let again = expect(box.search("pnpm"))
  assert_eq(hits[0].id, again[0].id)
  assert_eq(hits[1].id, again[1].id)
  assert_eq(hits[2].id, again[2].id)
}

///|
test "field query filters facts by predicate" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.put_fact("repo", "testCommand", "pnpm test"))
  let options : @loomdb.QueryOptions = {
    kind: Some("fact"),
    field: Some("predicate"),
    value: Some("buildTool"),
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }
  let hits = expect(box.query(options))
  assert_eq(hits.length(), 1)
  assert_eq(hits[0].kind, "fact")
  assert_eq(hits[0].id, "repo#buildTool")
  assert_eq(hits[0].fields.get("object"), Some("pnpm"))
}

///|
test "aggregate groups observations by tool" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.add_observation("pnpm test", "passed", "green"))
  let _ = expect(box.add_observation("tsc", "passed", "clean"))
  let groups = expect(box.aggregate("tool"))
  assert_eq(groups.length(), 2)
  for group in groups {
    if group.key == "pnpm test" {
      assert_eq(group.count, 2)
    } else {
      assert_eq(group.key, "tsc")
      assert_eq(group.count, 1)
    }
  }
}

///|
test "query pagination uses event cursors" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("a", "one", "1"))
  let _ = expect(box.put_fact("b", "two", "2"))
  let _ = expect(box.put_fact("c", "three", "3"))
  let first_options : @loomdb.QueryOptions = {
    kind: Some("fact"),
    field: None,
    value: None,
    limit: Some(2),
    cursor: None,
    range: None,
    bool_expr: None,
  }
  let first = expect(box.query(first_options))
  assert_eq(first.length(), 2)
  let cursor = "E" + first[1].position.to_string()
  let second_options : @loomdb.QueryOptions = {
    kind: Some("fact"),
    field: None,
    value: None,
    limit: Some(2),
    cursor: Some(cursor),
    range: None,
    bool_expr: None,
  }
  let second = expect(box.query(second_options))
  assert_eq(second.length(), 1)
  assert_eq(second[0].id, "c#three")
}

///|
test "stream search yields one hit at a time" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  let _ = expect(box.add_observation("tsc", "fail", "type error"))
  let first = expect(box.stream_search("fail"))
  let (first_id, first_cursor) = match first {
    Some(hit) => (hit.id, "E" + hit.position.to_string())
    None => abort("expected first hit")
  }
  let second = expect(box.stream_search("fail", cursor=first_cursor))
  let second_cursor = match second {
    Some(hit) => "E" + hit.position.to_string()
    None => abort("expected second hit")
  }
  let third = expect(box.stream_search("fail", cursor=second_cursor))
  assert_true(first_id != "")
  assert_true(third is None)
}

///|
test "query across tasks and common dependencies" {
  let store = @loomdb.new_store()
  let _ = expect(store.create_box("issue-42", agent_id="agent:a"))
  let _ = expect(store.create_box("issue-43", agent_id="agent:b"))
  let _ = expect(store.add_dep("issue-42", "shared"))
  let _ = expect(store.add_dep("issue-42", "only-42"))
  let _ = expect(store.add_dep("issue-43", "shared"))
  let common = expect(store.common_dependencies(["issue-42", "issue-43"]))
  assert_eq(common, ["shared"])
  let options : @loomdb.QueryOptions = {
    kind: Some("dependency"),
    field: None,
    value: None,
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }
  let hits = expect(store.query_across(["issue-42", "issue-43"], options))
  assert_eq(hits.length(), 3)
  assert_eq(hits[0].task_id, "issue-42")
  assert_eq(hits[2].task_id, "issue-43")
  assert_eq(
    store.query_across(["issue-42", "issue-404"], options).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}

///|
test "recursive dependency search respects depth limits" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  let first = expect(box.add_decision("q1", "c1", "r1"))
  let first_id = match first.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let second = expect(box.add_decision("q2", "c2", "r2"))
  let second_id = match second.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let third = expect(box.add_decision("q3", "c3", "r3"))
  let third_id = match third.kind {
    DecisionAdded(id, _, _, _, _) => id
    _ => abort("expected decision event")
  }
  let _ = expect(box.link_decision(first_id, second_id))
  let _ = expect(box.link_decision(second_id, third_id))
  let _ = expect(box.link_decision(third_id, "fact:repo#buildTool"))
  let hops = expect(box.recursive_dependencies(3))
  let mut depth_three = false
  for hop in hops {
    if hop.from == first_id && hop.to == "fact:repo#buildTool" {
      depth_three = true
      assert_eq(hop.depth, 3)
    }
  }
  assert_true(depth_three)
  let shallow = expect(box.recursive_dependencies(1))
  for hop in shallow {
    if hop.from == first_id {
      assert_eq(hop.depth, 1)
    }
  }
}

///|
test "vector search is deterministic and honors limits" {
  let vectors : Array[@loomdb.VectorEntry] = [
    { id: "a", vector: [1.0, 0.0], },
    { id: "b", vector: [0.0, 1.0], },
    { id: "c", vector: [1.0, 0.0], },
  ]
  let query : Array[Double] = [1.0, 0.0]
  let first = expect(@loomdb.search_by_vector(query, vectors, limit=2))
  assert_eq(first.length(), 2)
  assert_eq(first[0].id, "a")
  assert_eq(first[1].id, "c")
  let second = expect(@loomdb.search_by_vector(query, vectors, limit=2))
  assert_eq(first[0].id, second[0].id)
  assert_eq(first[1].id, second[1].id)
  let bad : Array[@loomdb.VectorEntry] = [{ id: "bad", vector: [1.0], }]
  assert_eq(
    @loomdb.search_by_vector(query, bad).unwrap_err().code(),
    "E_INVALID_VECTOR",
  )
  assert_eq(
    @loomdb.search_by_vector([], vectors).unwrap_err().code(),
    "E_INVALID_VECTOR",
  )
}

///|
test "search and query validate options" {
  let box = expect(@loomdb.create_box("issue-42", agent_id="agent:planner"))
  assert_eq(box.search(" ").unwrap_err().code(), "E_INVALID_QUERY")
  assert_eq(box.aggregate("unknown").unwrap_err().code(), "E_INVALID_QUERY")
  let bad_cursor : @loomdb.QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: None,
    cursor: Some("bad"),
    range: None,
    bool_expr: None,
  }
  assert_eq(box.query(bad_cursor).unwrap_err().code(), "E_INVALID_QUERY")
  let zero_limit : @loomdb.QueryOptions = {
    kind: None,
    field: None,
    value: None,
    limit: Some(0),
    cursor: None,
    range: None,
    bool_expr: None,
  }
  assert_eq(box.query(zero_limit).unwrap_err().code(), "E_INVALID_QUERY")
}

///|
test "store search wrappers cover lookups and missing tasks" {
  let store = @loomdb.new_store()
  let box = expect(store.create_box("issue-42", agent_id="agent:planner"))
  let _ = expect(box.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect(box.add_observation("pnpm test", "fail", "3 failed"))
  assert_eq(expect(store.search("issue-42", "pnpm")).length(), 2)
  let options : @loomdb.QueryOptions = {
    kind: Some("fact"),
    field: Some("predicate"),
    value: Some("buildTool"),
    limit: None,
    cursor: None,
    range: None,
    bool_expr: None,
  }
  assert_eq(expect(store.query("issue-42", options)).length(), 1)
  assert_eq(expect(store.aggregate("issue-42", "tool")).length(), 1)
  assert_true(expect(store.stream_search("issue-42", "pnpm")) is Some(_))
  assert_eq(expect(store.recursive_dependencies("issue-42", 2)).length(), 0)
  assert_eq(
    store.search("issue-404", "pnpm").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.query("issue-404", options).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.aggregate("issue-404", "tool").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.stream_search("issue-404", "pnpm").unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.recursive_dependencies("issue-404", 2).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
  assert_eq(
    store.common_dependencies(["issue-404"]).unwrap_err().code(),
    "E_TASK_NOT_FOUND",
  )
}
