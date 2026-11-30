const vscode = require("vscode");
const fs = require("node:fs");
const path = require("node:path");
const { execFile } = require("node:child_process");

function workspaceRoot() {
  return vscode.workspace.workspaceFolders?.[0]?.uri.fsPath || process.cwd();
}

function memoryRoot() {
  return process.env.LOOMBOX_ROOT || path.join(workspaceRoot(), ".loombox");
}

function cliPath() {
  return path.join(workspaceRoot(), "platform", "cli", "loombox.py");
}

function listBoxes() {
  const root = memoryRoot();
  if (!fs.existsSync(root)) return [];
  return fs
    .readdirSync(root, { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => path.join(root, entry.name, "box.json"))
    .filter((file) => fs.existsSync(file))
    .map((file) => JSON.parse(fs.readFileSync(file, "utf8")))
    .sort((a, b) => a.task.localeCompare(b.task));
}

class BoxProvider {
  constructor() {
    this.emitter = new vscode.EventEmitter();
    this.onDidChangeTreeData = this.emitter.event;
  }

  refresh() {
    this.emitter.fire();
  }

  getTreeItem(item) {
    return item;
  }

  getChildren() {
    return listBoxes().map((box) => {
      const item = new vscode.TreeItem(box.task, vscode.TreeItemCollapsibleState.None);
      item.description = box.agent;
      item.tooltip = `${box.task} (${box.agent})`;
      item.command = {
        command: "loombox.why",
        title: "Explain field",
        arguments: [box.task],
      };
      return item;
    });
  }
}

function runWhy(task, field) {
  return new Promise((resolve, reject) => {
    execFile(
      process.env.PYTHON || "python3",
      [cliPath(), "--root", memoryRoot(), "why", task, field],
      { cwd: workspaceRoot(), maxBuffer: 16 * 1024 * 1024 },
      (error, stdout, stderr) => {
        if (error) reject(new Error(stderr || error.message));
        else resolve(stdout);
      },
    );
  });
}

function activate(context) {
  const provider = new BoxProvider();
  context.subscriptions.push(
    vscode.window.registerTreeDataProvider("loombox.boxes", provider),
  );
  context.subscriptions.push(
    vscode.commands.registerCommand("loombox.refresh", () => provider.refresh()),
  );
  context.subscriptions.push(
    vscode.commands.registerCommand("loombox.why", async (task) => {
      const box = task || (await vscode.window.showInputBox({ prompt: "Task id" }));
      if (!box) return;
      const field = await vscode.window.showInputBox({ prompt: "Field" });
      if (!field) return;
      try {
        const text = await runWhy(box, field);
        const document = await vscode.workspace.openTextDocument({
          language: "json",
          content: text,
        });
        await vscode.window.showTextDocument(document, { preview: true });
      } catch (error) {
        vscode.window.showErrorMessage(`LoomDB: ${error.message}`);
      }
    }),
  );
}

function deactivate() {}

module.exports = { activate, deactivate };