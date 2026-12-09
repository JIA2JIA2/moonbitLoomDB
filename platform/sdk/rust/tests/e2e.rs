//! Rust SDK 端到端探针（对齐 Go SDK go_test 断言集）——运行：cargo test
//! （cwd=本 crate 目录，bridge 经三级上溯定位 repo/dist 产物）。

use loomdb_sdk_rust::{create, list, open};

#[test]
fn rust_sdk_end_to_end() {
    let manifest = env!("CARGO_MANIFEST_DIR");
    let repo = std::path::Path::new(manifest)
        .parent()
        .and_then(|p| p.parent())
        .and_then(|p| p.parent())
        .expect("上溯到仓库根")
        .to_path_buf();
    let bridge = repo.join("dist").join("loombox-bridge");
    if !bridge.exists() {
        eprintln!("dist/loombox-bridge 缺失（须先构建 bridge）: {:?}", bridge);
        return; // 桥缺失时静默跳过（对齐 go_test 的 Skip 语义）
    }
    std::env::set_var("LOOMBOX_BRIDGE", &bridge);

    let root = std::env::temp_dir().join(format!("rust_sdk_e2e_{}", std::process::id()));

    // 1. create
    let task_box = create(root.to_str().unwrap(), "demo-task", "agent:ci").expect("create 失败");
    assert!(
        root.join("demo-task").join("box.json").exists(),
        "box.json 未落盘"
    );

    // 2. list
    let tasks = list(root.to_str().unwrap());
    assert_eq!(
        tasks,
        vec!["demo-task".to_string()],
        "list 期望 [demo-task]"
    );

    // 3. set（写路径：data=events 全量 + appendedEvents 追加）
    let r1 = task_box.set("status", "in-progress").expect("set 失败");
    assert_eq!(
        r1.get("ok").and_then(|v| v.as_bool()),
        Some(true),
        "set ok!=true"
    );
    let ev1 = task_box.events_all();
    assert_eq!(ev1.matches('\n').count(), 1, "set 后盘面应为 1 行");

    // 4. fact（appended 追加 → 盘面 2 行）
    task_box
        .fact("deploy", "service", "api-gateway")
        .expect("fact 失败");
    let ev2 = task_box.events_all();
    assert_eq!(ev2.matches('\n').count(), 2, "fact 后盘面应为 2 行");

    // 5. context（读回 status 与 fact）
    let ctx = task_box.context().expect("context 失败");
    assert_eq!(
        ctx.get("status").and_then(|v| v.as_str()),
        Some("in-progress"),
        "context status 期望 in-progress"
    );
    let facts_json = serde_json::to_string(ctx.get("facts").unwrap()).unwrap();
    assert!(
        facts_json.contains("api-gateway"),
        "context facts 缺 api-gateway"
    );

    // 6. timeline
    let tl = task_box.timeline().expect("timeline 失败");
    assert!(
        tl.as_array().map(|a| a.len() >= 2).unwrap_or(false),
        "timeline 长度应 >=2"
    );

    // 7. health
    let h = task_box.health().expect("health 失败");
    assert!(
        h.get("contradictions").is_some(),
        "health 缺 contradictions 字段"
    );

    // 8. 重开（agent 从 box.json 恢复）+ StateHash 稳定
    let reopened = open(root.to_str().unwrap(), "demo-task");
    assert_eq!(reopened.agent, "agent:ci", "重开 agent 应从 box.json 恢复");
    let h1 = task_box.state_hash().expect("state_hash 失败");
    let h2 = reopened.state_hash().expect("重开 state_hash 失败");
    assert_eq!(h1, h2, "重开 hash 漂移");

    let _ = std::fs::remove_dir_all(&root);
}
