///|
test "create rejects invalid agent ids" {
  for bad in ["bad agent", "a#b", "bad\tagent"] {
    let error = @loomdb.create_box("agent-test", agent_id=bad).unwrap_err()
    assert_eq(error.code(), "E_INVALID_AGENT_ID")
  }
  let box = expect(@loomdb.create_box("agent-test", agent_id="agent:planner"))
  assert_eq(box.agent_id(), "agent:planner")
}

///|
test "import rejects invalid agent id" {
  let invalid = @loomdb.import_events_jsonl(
    "",
    "agent-import",
    agent_id="bad agent",
  ).unwrap_err()
  assert_eq(invalid.code(), "E_INVALID_AGENT_ID")
  let empty = @loomdb.import_events_jsonl("", "agent-import", agent_id="").unwrap_err()
  assert_eq(empty.code(), "E_EMPTY_AGENT_ID")
  let box = expect(
    @loomdb.import_events_jsonl("", "agent-import", agent_id="agent:copy"),
  )
  assert_eq(box.agent_id(), "agent:copy")
}

///|
test "fork validates explicit agent and keeps valid default agent" {
  let box = expect(@loomdb.create_box("agent-fork", agent_id="agent:planner"))
  let invalid = box.fork("agent-fork-child", agent_id="bad agent").unwrap_err()
  assert_eq(invalid.code(), "E_INVALID_AGENT_ID")
  let forked = expect(box.fork("agent-fork-child"))
  assert_eq(forked.agent_id(), "agent:planner-agent-fork-child")
}
