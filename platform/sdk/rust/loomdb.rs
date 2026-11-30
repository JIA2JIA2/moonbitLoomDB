//! Minimal Rust host adapter for LoomDB. It invokes the `loombox` CLI and
//! returns JSON strings, keeping the native Wasm bridge as the single source
//! of truth for memory semantics.

use std::path::PathBuf;
use std::process::Command;

pub struct LoomBox {
    pub root: PathBuf,
    pub task: String,
    pub agent: String,
    pub cli: PathBuf,
}

impl LoomBox {
    pub fn create(task: &str, agent: &str, root: impl Into<PathBuf>) -> Result<Self, String> {
        let cli = PathBuf::from(
            std::env::var("LOOMBOX_CLI").unwrap_or_else(|_| "platform/cli/loombox.py".into()),
        );
        let this = Self {
            root: root.into(),
            task: task.to_string(),
            agent: agent.to_string(),
            cli,
        };
        this.run(&["create", task, "--agent", agent])?;
        Ok(this)
    }

    fn run(&self, args: &[&str]) -> Result<String, String> {
        let python = std::env::var("PYTHON").unwrap_or_else(|_| "python3".into());
        let output = Command::new(python)
            .arg(&self.cli)
            .arg("--root")
            .arg(&self.root)
            .args(args)
            .output()
            .map_err(|error| error.to_string())?;
        if output.status.success() {
            Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
        } else {
            Err(String::from_utf8_lossy(&output.stderr).trim().to_string())
        }
    }

    pub fn fact(&self, subject: &str, predicate: &str, object: &str) -> Result<String, String> {
        self.run(&[
            "fact", &self.task, subject, predicate, object, "--agent", &self.agent,
        ])
    }

    pub fn observe(&self, tool: &str, status: &str, summary: &str) -> Result<String, String> {
        self.run(&["observe", &self.task, tool, status, summary, "--agent", &self.agent])
    }

    pub fn context(&self, view: Option<&str>) -> Result<String, String> {
        let mut args = vec!["context", &self.task, "--agent", &self.agent];
        if let Some(view) = view {
            args.push("--view");
            args.push(view);
        }
        self.run(&args)
    }

    pub fn why(&self, field: &str) -> Result<String, String> {
        self.run(&["why", &self.task, field, "--agent", &self.agent])
    }

    pub fn check(&self) -> Result<String, String> {
        self.run(&["check", &self.task, "--agent", &self.agent])
    }
}