///|
/// 内核级 profiler：LOOMBOX_PROFILE=1 时启用热点阶段耗时/计数埋点。
///
/// 设计：
/// - 门控延迟初始化——get_env_var 仅首次 mark 探测一次，未开启时 mark 直接
///   返回（近零开销；浏览器/wasm 产物 env 缺失天然关闭）
/// - 计时源 @env.now() 为 ms 精度：毫秒级以上阶段（canonical/rebuild/index
///   构建）可测；亚 ms 粒度阶段（upsert/patch 每事件一次）只记 calls
/// - 嵌套不校正：rebuild 内部的 state_hash→canonical/sha256 会双重计入
///   外层 dt，报告口径按「含嵌套」解读
/// - 数据读取：profile_report_json()（bridge profile op 透出）、profile_reset()

///|
priv struct ProfileStage {
  mut calls : Int32
  mut elapsed_ms : UInt64
}

///|
let profile_gate : Ref[Bool] = Ref(false)

///|
let profile_probed : Ref[Bool] = Ref(false)

///|
let profile_stages : Ref[Map[String, ProfileStage]] = Ref(Map([]))

///|
fn profile_on() -> Bool {
  if !profile_probed.val {
    profile_probed.val = true
    match @env.get_env_var("LOOMBOX_PROFILE") {
      Some(v) => profile_gate.val = v == "1"
      None => ()
    }
  }
  profile_gate.val
}

///|
fn profile_record(name : String, dt : UInt64) -> Unit {
  let stages = profile_stages.val
  match stages.get(name) {
    Some(st) => {
      st.calls = st.calls + 1
      st.elapsed_ms = st.elapsed_ms + dt
    }
    None => stages.set(name, { calls: 1, elapsed_ms: dt, })
  }
}

///|
/// 计时入口：执行 f 并按 name 累计耗时（ms）。gate 关闭时直接执行 f。
pub fn[T] profile_stage(name : String, f : () -> T) -> T {
  if !profile_on() {
    return f()
  }
  let t0 = @env.now()
  let result = f()
  profile_record(name, @env.now() - t0)
  result
}

///|
/// 只计次数不计时（亚 ms 粒度阶段）。gate 关闭时零开销。
pub fn profile_hit(name : String) -> Unit {
  if profile_on() {
    profile_record(name, 0UL)
  }
}

///|
/// JSON 报告（按 elapsed 降序）：{"canonical":{"calls":N,"elapsedMs":M},...}
pub fn profile_report_json() -> String {
  if profile_stages.val.is_empty() {
    return "{}"
  }
  let entries : Array[(String, ProfileStage)] = []
  for kv in profile_stages.val {
    entries.push((kv.0, kv.1))
  }
  entries.sort_by(fn(a, b) { b.1.elapsed_ms.compare(a.1.elapsed_ms) })
  let parts : Array[String] = []
  for entry in entries {
    let name = entry.0
    let st = entry.1
    parts.push(
      "\n  \"" +
      name +
      "\": {\"calls\": " +
      st.calls.to_string() +
      ", \"elapsedMs\": " +
      st.elapsed_ms.to_string() +
      "}",
    )
  }
  "{" + parts.join(",") + "\n}"
}

///|
/// 清零累计表（跨场景隔离）
pub fn profile_reset() -> Unit {
  profile_stages.val = Map([])
}
