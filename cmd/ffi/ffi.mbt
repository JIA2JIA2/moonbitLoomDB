///|
#export_name("loomdb_abi_version")
pub fn abi_version() -> Int32 {
  1
}

///|
#export_name("loomdb_selftest")
pub fn selftest() -> Int32 {
  match run_selftest() {
    Ok(_) => 1
    Err(_) => 0
  }
}

///|
fn run_selftest() -> Result[Unit, @loomdb.LoomError] {
  let planner = match @loomdb.create_box("issue-42", agent_id="agent:planner") {
    Ok(box) => box
    Err(error) => return Err(error)
  }
  match planner.put_fact("repo:loombot", "buildTool", "pnpm") {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let reviewer = match
    @loomdb.create_box("issue-42", agent_id="agent:reviewer") {
    Ok(box) => box
    Err(error) => return Err(error)
  }
  match reviewer.set_task("issue-42", "status", "blocked") {
    Ok(_) => ()
    Err(error) => return Err(error)
  }
  let merged = match @loomdb.merge_to_box(planner, reviewer) {
    Ok(box) => box
    Err(error) => return Err(error)
  }
  let context = match merged.context("agent:reviewer", "issue-42") {
    Ok(pack) => pack
    Err(error) => return Err(error)
  }
  if context.status != "blocked" {
    return Err(@loomdb.TaskMismatch)
  }
  Ok(())
}
