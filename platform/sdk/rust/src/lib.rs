//! LoomDB Rust SDK（P3 平台功能）——bridge JSON RPC 的 one-shot 协议 v2 封装，
//! 对齐 Go SDK（platform/sdk/go）。data=events.jsonl 全量（权威视图，无落后
//! 检测需求），appendedEvents 追加写盘 O(增量)。大盒高频写建议用 Python/JS SDK。
//!
//! bridge 定位：LOOMBOX_BRIDGE env 优先，缺省 dist/loombox-bridge（cwd=仓库根）
//! → _build 产物 → PATH 中的 loombox-bridge。

use serde_json::{json, Value};
use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;

/// bridge 可执行定位链：LOOMBOX_BRIDGE env → repo 相对 dist/_build → PATH。
fn bridge_path() -> Result<PathBuf, String> {
    if let Ok(p) = env::var("LOOMBOX_BRIDGE") {
        if !p.is_empty() && is_exec(&p) {
            return Ok(PathBuf::from(p));
        }
        return Err(format!("LOOMBOX_BRIDGE={p} 不可执行"));
    }
    let candidates = [
        "dist/loombox-bridge",
        "_build/native/release/build/cmd/bridge/bridge.exe",
    ];
    for c in candidates.iter() {
        if is_exec(c) {
            return Ok(PathBuf::from(c));
        }
    }
    if let Ok(p) = which("loombox-bridge") {
        return Ok(p);
    }
    Err("loomdb: bridge 可执行未找到（设 LOOMBOX_BRIDGE 或在仓库根运行）".to_string())
}

fn is_exec(p: &str) -> bool {
    if fs::metadata(p)
        .map(|m| m.is_file())
        .unwrap_or(false) { {
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                fs::metadata(p)
                    .map(|m| m.permissions().mode() & 0o111 != 0)
                    .unwrap_or(false)
            }
            #[cfg(not(unix))]
            {
                true
            }
        } } else { false }
}

fn which(name: &str) -> Result<PathBuf, ()> {
    if let Some(paths) = env::var_os("PATH") {
        for dir in env::split_paths(&paths) {
            let candidate = dir.join(name);
            if is_exec(candidate.to_str().unwrap_or("")) {
                return Ok(candidate);
            }
        }
    }
    Err(())
}

fn run_bridge(argv_req: &str, stdin_data: Option<&str>) -> Result<Value, String> {
    let bridge = bridge_path()?;
    let mut cmd = Command::new(&bridge);
    cmd.arg(argv_req);
    if let Some(data) = stdin_data {
        cmd.stdin(std::process::Stdio::piped());
        cmd.stdout(std::process::Stdio::piped());
        cmd.stderr(std::process::Stdio::piped());
        let mut child = cmd
            .spawn()
            .map_err(|e| format!("loomdb: bridge 启动失败: {e}"))?;
        if let Some(stdin) = child.stdin.as_mut() {
            let _ = stdin.write_all(format!("{data}\n__END__\n").as_bytes());
        }
        let output = child
            .wait_with_output()
            .map_err(|e| format!("loomdb: bridge 运行失败: {e}"))?;
        finish(output, &bridge)
    } else {
        let output = cmd
            .output()
            .map_err(|e| format!("loomdb: bridge 启动失败: {e}"))?;
        finish(output, &bridge)
    }
}

fn finish(output: std::process::Output, bridge: &Path) -> Result<Value, String> {
    let stdout = String::from_utf8_lossy(&output.stdout);
    let stderr = String::from_utf8_lossy(&output.stderr);
    if !output.status.success() {
        return Err(format!(
            "loomdb: bridge 退出异常: {} stderr={}",
            output.status,
            stderr.trim()
        ));
    }
    // 历史教训：取最后一行 JSON（防 stdout 残留行）
    let last = stdout.trim_end().rsplit('\n').next().unwrap_or("");
    serde_json::from_str(last)
        .map_err(|e| format!("loomdb: bridge 响应解析失败: {e} 行={last} bridge={bridge:?}"))
}

/// one-shot 调用：data 非空时走 stdin 段协议（argv 请求行 data:"@@stdin" +
/// stdin「data + __END__」，对齐 bridge LineBuf）。
pub fn call(payload: &Value, data: &str) -> Result<Value, String> {
    let mut req = payload.clone();
    if !data.is_empty() {
        req["data"] = json!("@@stdin");
    }
    let stdin_data = if data.is_empty() { None } else { Some(data) };
    run_bridge(&req.to_string(), stdin_data)
}

/// 本地任务记忆盒的句柄。
pub struct LoomBox {
    pub root: String,
    pub task: String,
    pub agent: String,
}

impl LoomBox {
    /// 读事件流全量（权威视图）。
    pub fn events_all(&self) -> String {
        fs::read_to_string(self.events_path()).unwrap_or_default()
    }

    fn events_path(&self) -> PathBuf {
        Path::new(&self.root).join(&self.task).join("events.jsonl")
    }

    /// 追加 bridge 回传的 appendedEvents（serde_json 已完成 \n/\" 反转义）。
    fn append_events(&self, appended: &str) -> Result<(), String> {
        if appended.is_empty() {
            return Ok(());
        }
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.events_path())
            .map_err(|e| format!("loomdb: events 追加失败: {e}"))?;
        let payload = if appended.ends_with('\n') {
            appended.to_string()
        } else {
            format!("{appended}\n")
        };
        f.write_all(payload.as_bytes())
            .map_err(|e| format!("loomdb: events 追加失败: {e}"))
    }

    /// v2 协议 apply：data=events 全量，appendedEvents 追加写盘。
    pub fn apply(&self, ops: &[Value]) -> Result<Value, String> {
        let payload = json!({
            "op": "apply",
            "taskId": self.task,
            "agentId": self.agent,
            "protocolVersion": 2,
            "ops": ops,
        });
        let result = call(&payload, &self.events_all())?;
        let appended = result
            .get("appendedEvents")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        self.append_events(appended)?;
        Ok(result)
    }

    /// 写任务字段（set_task）。
    pub fn set(&self, field: &str, value: &str) -> Result<Value, String> {
        self.apply(&[json!({"op": "set_task", "field": field, "value": value})])
    }

    /// 写事实（put_fact）。
    pub fn fact(&self, subject: &str, predicate: &str, object: &str) -> Result<Value, String> {
        self.apply(&[
            json!({"op": "put_fact", "subject": subject, "predicate": predicate, "object": object}),
        ])
    }

    /// 读路径便捷方法：data=events 全量 → bridge op。
    fn read_call(&self, op: &str) -> Result<Value, String> {
        let payload = json!({
            "op": op,
            "taskId": self.task,
            "agentId": self.agent,
            "protocolVersion": 2,
        });
        call(&payload, &self.events_all())
    }

    /// ContextPack（响应 context 字段）。
    pub fn context(&self) -> Result<Value, String> {
        let r = self.read_call("context")?;
        Ok(r.get("context").cloned().unwrap_or(Value::Null))
    }

    /// 时间线（响应 timeline 字段）。
    pub fn timeline(&self) -> Result<Value, String> {
        let r = self.read_call("timeline")?;
        Ok(r.get("timeline").cloned().unwrap_or(Value::Null))
    }

    /// 健康检查（响应 health 字段）。
    pub fn health(&self) -> Result<Value, String> {
        let r = self.read_call("health")?;
        Ok(r.get("health").cloned().unwrap_or(Value::Null))
    }

    /// 状态指纹（响应 stateHash 字段）。
    pub fn state_hash(&self) -> Result<String, String> {
        let r = self.read_call("state_hash")?;
        Ok(r.get("stateHash")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string())
    }
}

/// 建盒（box.json：task/agent）。
pub fn create(root: &str, task: &str, agent: &str) -> Result<LoomBox, String> {
    let agent = if agent.is_empty() {
        "agent:planner"
    } else {
        agent
    };
    let dir = Path::new(root).join(task);
    if dir.exists() {
        return Err(format!("loomdb: box exists: {task}"));
    }
    fs::create_dir_all(&dir).map_err(|e| format!("loomdb: mkdir 失败: {e}"))?;
    fs::write(
        dir.join("box.json"),
        format!("{{\"task\":{task:?},\"agent\":{agent:?}}}\n"),
    )
    .map_err(|e| format!("loomdb: box.json 写入失败: {e}"))?;
    Ok(LoomBox {
        root: root.to_string(),
        task: task.to_string(),
        agent: agent.to_string(),
    })
}

/// 打开已有盒（agent 从 box.json 读，缺省 agent:planner）。
pub fn open(root: &str, task: &str) -> LoomBox {
    let mut agent = "agent:planner".to_string();
    if let Ok(raw) = fs::read_to_string(Path::new(root).join(task).join("box.json")) {
        if let Ok(v) = serde_json::from_str::<Value>(&raw) {
            if let Some(a) = v.get("agent").and_then(|x| x.as_str()) {
                if !a.is_empty() {
                    agent = a.to_string();
                }
            }
        }
    }
    LoomBox {
        root: root.to_string(),
        task: task.to_string(),
        agent,
    }
}

/// 列出根目录下的全部任务盒。
pub fn list(root: &str) -> Vec<String> {
    let mut tasks = Vec::new();
    if let Ok(entries) = fs::read_dir(root) {
        for e in entries.flatten() {
            if e.file_type().map(|t| t.is_dir()).unwrap_or(false)
                && e.path().join("box.json").exists()
            {
                tasks.push(e.file_name().to_string_lossy().to_string());
            }
        }
    }
    tasks.sort();
    tasks
}
