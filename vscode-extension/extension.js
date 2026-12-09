// LoomDB VS Code 侧边栏扩展（P3 骨架）——只读观察镜：盒列表 + ContextPack/事件流查看。
// 运行时验证须 VS Code 宿主（F5/Run Extension）——本环境无宿主，登记残余。
const vscode = require("vscode");
const fs = require("fs");
const path = require("path");
const cp = require("child_process");

class BoxesProvider {
  constructor(root, bridge) {
    this.root = root;
    this.bridge = bridge;
    this._emitter = new vscode.EventEmitter();
    this.onDidChangeTreeData = this._emitter.event;
  }
  refresh() {
    this._emitter.fire();
  }
  getTreeItem(item) {
    return item;
  }
  getChildren() {
    const tasks = this.listTasks();
    return tasks.map(
      (task) =>
        new vscode.TreeItem(task, vscode.TreeItemCollapsibleState.None)
    );
  }
  listTasks() {
    try {
      if (!fs.existsSync(this.root)) return [];
      return fs
        .readdirSync(this.root, { withFileTypes: true })
        .filter((d) => d.isDirectory() && fs.existsSync(path.join(this.root, d.name, "box.json")))
        .map((d) => d.name)
        .sort();
    } catch {
      return [];
    }
  }
  // 读取盒数据：配置了 bridge 时走 JSON RPC（one-shot），否则仅读盘。
  readBox(task) {
    const dir = path.join(this.root, task);
    const boxJson = JSON.parse(fs.readFileSync(path.join(dir, "box.json"), "utf8"));
    const eventsFile = path.join(dir, "events.jsonl");
    const eventLines = fs.existsSync(eventsFile)
      ? fs.readFileSync(eventsFile, "utf8").split(/\r?\n/).filter((l) => l.trim())
      : [];
    const events = eventLines.map((l) => JSON.parse(l));
    if (this.bridge) {
      // bridge 模式：one-shot context（v2 协议，data 走 argv 简化——大盒场景建议用 SDK）
      try {
        const payload = JSON.stringify({
          op: "context", taskId: task, agentId: boxJson.agent || "agent:planner",
          data: eventLines.join("\n"), protocolVersion: 2,
        });
        const out = cp.execFileSync(this.bridge, [payload], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
        const last = out.trim().split(/\r?\n/).filter((l) => l.trim()).pop();
        const parsed = JSON.parse(last);
        if (parsed.ok) return { task, boxJson, context: parsed.context, events };
      } catch (e) {
        // bridge 模式失败回退读盘
      }
    }
    return { task, boxJson, context: null, events };
  }
}

function activate(context) {
  const cfg = vscode.workspace.getConfiguration("loomdb");
  const root = (cfg.get("root") || "").replace("${workspaceFolder}", vscode.workspace.workspaceFolders ? vscode.workspace.workspaceFolders[0].uri.fsPath : ".");
  const bridge = cfg.get("bridge") || "";
  const provider = new BoxesProvider(root, bridge);

  vscode.window.registerTreeDataProvider("loomdb.boxes", provider);

  context.subscriptions.push(
    vscode.commands.registerCommand("loomdb.refresh", () => provider.refresh()),
    vscode.commands.registerCommand("loombox.showContext", async (item) => {
      const box = provider.readBox(item.label);
      const doc = await vscode.workspace.openTextDocument({
        content: JSON.stringify(box.context || { note: "仅读盘模式（未配置 loomdb.bridge）", events: box.events.length }, null, 2),
        language: "json",
      });
      vscode.window.showTextDocument(doc);
    }),
    vscode.commands.registerCommand("loomdb.showEvents", async (item) => {
      const box = provider.readBox(item.label);
      const doc = await vscode.workspace.openTextDocument({
        content: box.events.map((e) => JSON.stringify(e)).join("\n") || "(空)",
        language: "json",
      });
      vscode.window.showTextDocument(doc);
    })
  );
  vscode.window.setStatusBarMessage("LoomDB: 记忆盒侧边栏已就绪（只读）", 5000);
}

function deactivate() {}

module.exports = { activate, deactivate, BoxesProvider };
