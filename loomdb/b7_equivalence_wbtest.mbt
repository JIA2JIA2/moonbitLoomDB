// ──────────────────────────────────────────────────────────────
// B7 equivalence_hash 归一化单遍编码验证：
// 归一化替换与 UTF-8 编码在 code unit 流上一遍完成（equivalence_normalized_utf8
// 直接产出字节流喂 sha256_bytes），替代「整串 replace_all 构建 normalized 串
// → utf8_encode 再两遍迭代」的三次遍历两次分配路径。
// 等价性锚：与复刻 B7 前实现（canonical().replace_all + utf8_encode +
// sha256_hex，真实调用被测代码之外的标准库）逐字节对照——覆盖字段值恰好含
// taskId 文本、转义字符、非 BMP 代理对、孤立代理（运行时构造）、单字符
// taskId、连续匹配、缓存失效重建等边界。
// 底层语义前提（探针实证）：replace_all 为 code unit 序列匹配；迭代器对
// 孤立代理原样产出、合法代理对合并；get_char 对孤立代理有 quirk（非零
// 位置返回 None）——编码器手动配对，不用 get_char。
// ──────────────────────────────────────────────────────────────

///|
/// 复刻 B7 前的实现（对照基准——独立于被测实现）
fn equivalence_hash_via_replace_all(b : Box) -> String {
  let normalized = b
    .canonical()
    .replace_all(old=escape_field(b.task_id), new="<task>")
  "sha256:" + sha256_hex(normalized)
}

///|
fn expect_box(result : Result[Box, LoomError]) -> Box {
  match result {
    Ok(box) => box
    Err(err) => abort("box op failed: \{err.code()}")
  }
}

///|
fn expect_event(result : Result[Event, LoomError]) -> Event {
  match result {
    Ok(event) => event
    Err(err) => abort("event op failed: \{err.code()}")
  }
}

///|
test "b7: typical box equivalence hash identical to replace_all baseline" {
  let b = expect_box(create_box("issue-42", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("repo", "buildTool", "pnpm"))
  let _ = expect_event(b.put_fact("repo", "state", "green"))
  let _ = expect_event(b.add_observation("pytest", "fail", "64/64 ok"))
  let _ = expect_event(b.add_observation("lint", "pass", "lint clean"))
  let _ = expect_event(b.add_decision("db?", "sqlite", "embedded ok"))
  // set_task 第一参数须为本盒 taskId（校验 TaskMismatch）——field 行 key
  // 即本盒 taskId，是 old 的结构性高频出现点
  let _ = expect_event(b.set_task("issue-42", "status", "doing"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  // 重复合并幂等口径：重复调用稳定
  assert_eq(b.equivalence_hash(), b.equivalence_hash())
}

///|
test "b7: task_id with escapable chars identical to baseline" {
  // task_id 含 % | \r \n——escape_field 后 old 无裸分隔符；canonical 头部
  // 与字段键出现转义形态
  let b = expect_box(create_box("t%25a|b\r\nc", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("repo", "state", "green"))
  let _ = expect_event(b.set_task("t%25a|b\r\nc", "status", "doing"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
}

///|
test "b7: field values containing task_id text normalized symmetrically" {
  // 字段值恰好包含 taskId 文本（canonical 全文替换语义——注释契约：
  // 一并归一、对称发生）。新旧实现必须同判。
  let b = expect_box(create_box("issue-7", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("issue-7", "mirror", "issue-7")) // subject/object 均含
  let _ = expect_event(b.put_fact("other", "ref", "see issue-7 and issue-7"))
  let _ = expect_event(
    b.add_observation("tool", "ok", "summary mentions issue-7"),
  )
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  // 归一确实发生：与语义镜像盒（taskId 文本换成占位语义）等价性由对照
  // 基准保证——再验证镜像对（不同 taskId 的同构盒）指纹相等
  let mirror = expect_box(create_box("issue-8", agent_id="agent:b7"))
  let _ = expect_event(mirror.put_fact("issue-8", "mirror", "issue-8"))
  let _ = expect_event(
    mirror.put_fact("other", "ref", "see issue-8 and issue-8"),
  )
  let _ = expect_event(
    mirror.add_observation("tool", "ok", "summary mentions issue-8"),
  )
  assert_eq(b.equivalence_hash(), mirror.equivalence_hash())
}

///|
test "b7: astral chars (surrogate pairs) identical to baseline" {
  // task_id 与字段值含非 BMP（合法代理对）——匹配与编码均须逐字节一致
  let b = expect_box(create_box("issue-\u{1F3B0}", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("repo", "state", "green-\u{1F3B0}"))
  let _ = expect_event(b.put_fact("repo", "emoji", "\u{1F3B0}\u{1F3AF}中文"))
  let _ = expect_event(b.add_observation("tool", "ok", "result \u{1F3B0}"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
}

///|
test "b7: runtime lone surrogate task_id identical to baseline" {
  // 运行时构造孤立代理（moonc 拒绝字面量）——task_id 校验只查非空白，
  // 孤立代理 task_id 可进入 canonical；匹配（孤立 unit 序列）与编码
  // （常规 3 字节）新旧须一致
  let code : Int32 = 0xD83C
  let lone = String::make(1, code.unsafe_to_char())
  let b = expect_box(create_box(lone + "task", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact(lone, "mirror", lone + lone))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  // 孤立代理与合法代理对混合
  let b2 = expect_box(create_box(lone + "\u{1F3B0}", agent_id="agent:b7"))
  let _ = expect_event(
    b2.put_fact(lone + "\u{1F3B0}", "k", lone + "\u{1F3B0}" + lone),
  )
  assert_eq(b2.equivalence_hash(), equivalence_hash_via_replace_all(b2))
}

///|
test "b7: single-char task_id high-frequency matches identical to baseline" {
  // 单字符 taskId：头部 + 字段 + 观测 + 正文高频命中（含串尾边界）
  let b = expect_box(create_box("t", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("t", "t", "t t t t"))
  let _ = expect_event(b.put_fact("x", "y", "t")) // 串尾精确以 t 结束
  let _ = expect_event(b.add_observation("t", "ok", "t"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
}

///|
test "b7: adjacent matches identical to baseline" {
  // 连续相邻匹配（object = taskId*3，无分隔）——非重叠从左到右替换
  let b = expect_box(create_box("ab", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("ab", "chain", "ababab"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  // 含转义形态的相邻匹配（| 分隔的字段在 canonical 中转义为 %7C）
  let b2 = expect_box(create_box("a|b", agent_id="agent:b7"))
  let _ = expect_event(b2.put_fact("a|b", "chain", "a|ba|ba|b"))
  assert_eq(b2.equivalence_hash(), equivalence_hash_via_replace_all(b2))
}

///|
test "b7: equivalence hash identical to baseline across cache invalidation" {
  // canonical 缓存失效前后（写路径重建）新旧均一致
  let b = expect_box(create_box("cache-check", agent_id="agent:b7"))
  let _ = expect_event(b.put_fact("repo", "state", "green"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  let _ = expect_event(b.put_fact("repo", "state", "red")) // 缓存失效
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
  assert_false(b.equivalence_hash() == b.state_hash()) // 指纹 ≠ 权威哈希
}

///|
test "b7: empty-box equivalence hash identical to baseline" {
  // 零事件盒（canonical 仅头部 + 无 seal）
  let b = expect_box(create_box("empty-task", agent_id="agent:b7"))
  assert_eq(b.equivalence_hash(), equivalence_hash_via_replace_all(b))
}
