// ──────────────────────────────────────────────────────────────
// P0-b sorted_events 尾部乱序段归并：纯算法优化（compare_event 以唯一
// id 收尾全序无并列 → 归并与 sort_by 结果逐元素一致）。测试以「参考
// 实现对照 + 形态覆盖」锁等价性。
// ──────────────────────────────────────────────────────────────

///|
/// 参考实现：直接全排序（旧行为）
fn reference_sort(events : Array[Event]) -> Array[Event] {
  let copy = events.copy()
  copy.sort_by(compare_event)
  copy
}

///|
/// 确定性伪随机（LCG），构造多形态测试数据
fn lcg(seed : Int64) -> (Int64, Int32) {
  let next = seed * 6364136223846793005L + 1442695040888963407L
  (next, ((next >> 33) & 0x7FFFFFFFL).to_int())
}

///|
fn make_probe_event(clock : Int32, author : String, seq : Int32) -> Event {
  {
    id: author + "#" + clock.to_string() + "-" + seq.to_string(),
    author,
    clock,
    kind: FactSet("s\{seq}", "p", "v\{seq}", None, None, None, None),
    schema_version: 1,
  }
}

///|
test "sorted_events merge path equals reference sort across shapes" {
  let shapes : Array[(Int32, Int32)] = [
    // (总事件数, 尾部乱序段长度)：全序 / 小尾部 / 半尾部 / 全乱 / 单元素
    (100, 0),
    (100, 1),
    (100, 5),
    (100, 30),
    (100, 60),
    (100, 100),
    (1, 1),
    (2, 1),
    (7, 3),
  ]
  let mut seed : Int64 = 42L
  for shape in shapes {
    let (n, m) = shape
    // 主体：clock 1..(n-m) 单调追加；尾部：clock 随机分布（乱序）
    let events : Array[Event] = []
    for i in 0..<(n - m) {
      let _ = i
      events.push(make_probe_event(i + 1, "agent:a", i + 1))
    }
    for j in 0..<m {
      // 伪随机 clock（可能与主体重叠制造同 clock 不同 author 并列）
      let (next_seed, raw) = lcg(seed)
      seed = next_seed
      let jitter = raw % 64
      let clock = if jitter < 0 { 1 } else { jitter + 1 }
      // author 区分并列，seq 全局唯一保证 id 唯一
      events.push(make_probe_event(clock, "agent:b\{j % 3}", n - m + j + 1))
    }
    let got = sorted_events(events)
    let want = reference_sort(events)
    assert_eq(got.length(), want.length())
    for i in 0..<want.length() {
      assert_eq(got[i].id, want[i].id)
      assert_eq(got[i].clock, want[i].clock)
      assert_eq(got[i].author, want[i].author)
    }
  }
}

///|
test "sorted_events merge path on repeated merge pushes converges" {
  // 模拟真实 merge 形态：主体 50 条有序 + 三次 push 各 10 条 back-dated
  let events : Array[Event] = []
  for i in 0..<50 {
    events.push(make_probe_event(i + 1, "agent:a", i + 1))
  }
  for batch in 0..<3 {
    for j in 0..<10 {
      events.push(
        make_probe_event(
          batch * 10 + j + 5,
          "agent:m\{batch}",
          50 + batch * 10 + j,
        ),
      )
    }
    let got = sorted_events(events)
    let want = reference_sort(events)
    for i in 0..<want.length() {
      assert_eq(got[i].id, want[i].id)
    }
    // 全局有序性自检
    for i in 1..<got.length() {
      assert_eq(true, compare_event(got[i - 1], got[i]) <= 0)
    }
  }
}
