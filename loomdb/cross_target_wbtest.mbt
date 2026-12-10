// ──────────────────────────────────────────────────────────────
// 跨 target 差分锚（内核级）：固定输入序列的 stateHash / 导出字节。
// 同一断言在 native / wasm / js 三 target 下运行（moon test /
// moon test --target wasm / --target js）——三端同锚 = 编译 target
// 不改变序列化语义。输入与 scripts/cross_target_probe.py 的 OP_SETS
// 代表性子集同源（Unicode/转义/多事件类型——字符串比较与 JSON 序列化
// 是跨 target 高发区）。
// 维护点：moonc 升级若致锚漂移（tie 记忆：String.compare 序跨版本
// 稳定性），先 native 重标定再更新锚值。
// ──────────────────────────────────────────────────────────────

///|
fn xt_unwrap(result : Result[Event, LoomError]) -> Unit {
  match result {
    Ok(_) => ()
    Err(err) => abort("xt op failed: \{err.code()}")
  }
}

///|
fn xt_box() -> Box {
  match create_box("xt-diff", agent_id="agent:x") {
    Ok(b) => b
    Err(err) => abort("xt create failed: \{err.code()}")
  }
}

///|
test "cross_target stateHash/export anchors (native/wasm/js 同锚)" {
  let box = xt_box()
  xt_unwrap(box.put_fact("repo", "k1", "v1"))
  xt_unwrap(box.put_fact("repo", "中文键✓", "emoji🚀值"))
  xt_unwrap(box.put_fact("q\"uote", "back\\slash", "mix\"\\end"))
  xt_unwrap(box.put_fact("repo", "tab\tkey", "nl\nvalue"))
  xt_unwrap(
    box.add_observation(
      "lint",
      "pass",
      "检查通过 ✓",
      output_ref="file://out.txt",
    ),
  )
  xt_unwrap(
    box.add_decision("选 A 还是 B？", "A", "更快", depends_on=[
      "dep1", "dep2",
    ]),
  )
  xt_unwrap(box.add_artifact("artifact 🎯", "file://a.bin", "sha256:abc"))
  let h = box.state_hash()
  let ev = box.export_events_jsonl()
  let snap = box.export_text()
  // 锚值（native 标定 2026-12-10，moonc 0.1.20261207；三 target 同断言）
  assert_eq(
    h, "sha256:27c52945398b10d526015b2e3d1f71b352112c17b4e272fa67acd5b91629e97c",
  )
  // sha256_hex 返回裸 hex（无前缀）
  assert_eq(
    sha256_hex(ev),
    "e82d4f3935a6082006ea12dbecc62da95923685334c45f4cb61be1b93fd81b0a",
  )
  assert_eq(
    sha256_hex(snap),
    "9340590c4ff6c11e09f431b76b438e861b78a9bb97de5b466175141791defb85",
  )
}
