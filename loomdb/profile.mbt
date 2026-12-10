///|
/// 内核级 profiler：宿主经 profile_set_enabled 开启热点阶段耗时/计数埋点
/// （native bridge 由 profile op 的 enable 字段触发；协议级开关不依赖
/// 宿主 env 能力）。
///
/// 设计：
/// - gate 关闭时 mark 直接返回（近零开销）；wasm/js 产物默认关闭
///   （计时源未注入时只计 calls，elapsed_ms 停留 0——三 target 一致）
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
/// 计时源由宿主注入（native bridge 注 @env.now()）。内核不 import env——
/// 包级 env import 会把 wasm/js 产物宿主依赖面扩大（bindings/loomdb.mjs
/// 空 import 对象契约被破坏：ffi.wasm 引入 moonbitlang/async 模块致
/// WebAssembly.instantiate 失败——跨 target 差分测试实证）。未注入时
/// profile_stage 只计 calls 不计时（elapsed_ms 停留 0），三 target 一致。
let profile_clock : Ref[(() -> UInt64)?] = Ref(None)

///|
let profile_stages : Ref[Map[String, ProfileStage]] = Ref(Map([]))

///|
/// 宿主显式开启/关闭埋点（bridge 由 profile op 的 enable 字段触发——
/// 协议级开关，不依赖宿主 env 能力，三 target 行为一致）。
pub fn profile_set_enabled(on : Bool) -> Unit {
  profile_gate.val = on
}

///|
/// 宿主注入计时源（native bridge 注 @env.now()）。
pub fn profile_set_clock(f : () -> UInt64) -> Unit {
  profile_clock.val = Some(f)
}

///|
fn profile_on() -> Bool {
  profile_gate.val
}

///|
fn profile_tick() -> UInt64 {
  match profile_clock.val {
    Some(f) => f()
    None => 0UL
  }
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
  let t0 = profile_tick()
  let result = f()
  profile_record(name, profile_tick() - t0)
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
