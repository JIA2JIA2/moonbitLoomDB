# LoomDB VS Code 侧边栏插件（P3 骨架）

Out of Scope 重评条件（M3 + M4 验收后）已满足的骨架实现。**只读观察镜**：
活动栏「LoomDB 记忆盒」侧边栏列出当前 `loomdb.root` 下的任务盒，右键查看
ContextPack / 事件流。

## 运行

1. VS Code 打开本目录 → F5（Run Extension）启动扩展开发宿主。
2. 配置 `loomdb.root`（默认 `${workspaceFolder}/.loombox`）。
3. 可选配置 `loomdb.bridge`（bridge 可执行路径）——指定后 context 走 bridge
   的 JSON RPC（完整派生状态）；缺省仅读盘（box.json + events.jsonl 行数）。

## 打包

```
vsce package   # 须 npm i -g @vscode/vsce
```

## 残余

- **运行时验证须 VS Code 宿主**：骨架已做语法级验证（node --check）与读盘
  逻辑验证（stub vscode 单测），TreeView 渲染/命令交互须在 VS Code 宿主
  （F5 / Run Extension）人工验证。
- bridge 模式的 data 走 argv（大盒场景建议 Python/JS SDK；vsce 打包与
  publish 流程未验证（无 vsce/账号）。
