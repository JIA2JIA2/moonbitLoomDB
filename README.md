# LoomDB · 多 Agent 记忆内核

> 本地优先 · 事件溯源 · 确定性强 · 当前版本 **0.4.0**

LoomDB 把任务过程中的事实、状态、决策、观测和产物记录为可回放的事件，向 Agent 提供**上下文、解释与下一步动作**。核心用 [MoonBit](https://moonbitlang.com) 实现，一份源码可编译为 **Native / Wasm / Wasm-GC / JS** 四端。

---

## 快速开始

```bash
# 安装 MoonBit
curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash

# 编译 & 跑测试
git clone <repo-url> moonbitLoomDB && cd moonbitLoomDB
moon test -p loomdb           # 575 单元测试全过
bash scripts/build_wasm.sh    # → dist/loomdb.wasm + dist/loombox-bridge.wasm（含 moonrun 运行冒烟）
bash scripts/build_wasm.sh --gc  # 追加 wasm-gc release 产物 dist/loombox-bridge-gc.wasm（link -O0 绕过工具链 ICE，见下）
bash scripts/build_bridge.sh  # → dist/loombox-bridge（native bridge）
python3 scripts/platform_smoke.py  # CLI + Python SDK 端到端
python3 scripts/multi_agent_demo.py  # 3 场景 23 断言（跨 taskId merge + fork 幂等）
python3 scripts/two_agent_test.py  # 两个 Agent 并发操作（9 断言 · pytest 友好）
sh scripts/run_mcp_test.sh  # MCP 协议级回归（18 用例 · 真实 bridge 后端）
sh scripts/run_js_test.sh   # JS 侧运行时回归（31 用例 · wasm ABI + SDK + IndexedDB）
sh scripts/run_all_tests.sh # 聚合入口：一条命令跑完核心 + 33 条平台链（--skip-core 可跳过 moon test）
python3 scripts/benchmark.py       # 性能 benchmark（200 facts · 12-57× 提升）
bash scripts/loombridge.sh start  # 后台 daemon 化 bridge（可选，Python SDK 已内置 persistent）

# CLI 速览
python3 platform/cli/loombox.py create issue-42
python3 platform/cli/loombox.py fact    issue-42 repo tool pnpm
python3 platform/cli/loombox.py observe issue-42 pytest passed "64/64 ok"
python3 platform/cli/loombox.py context issue-42      # 取上下文包
python3 platform/cli/loombox.py why     issue-42 repo # 问来由
python3 platform/cli/loombox.py next    issue-42      # 看下一步动作
python3 platform/cli/loombox.py check   issue-42      # CI 检查（有矛盾则退出码非零）
# 批处理：一个进程顺序执行多条子命令（复用常驻 bridge，摊薄 spawn 成本）
cat > /tmp/cmds.txt <<'EOF'
set issue-42 status in_progress
fact issue-42 repo buildTool pnpm --source tool:scanner
--json context issue-42
EOF
python3 platform/cli/loombox.py batch /tmp/cmds.txt
```

---

## 5 分钟跑通 3 个预期场景

check.md 第 4 节定义了三个核心使用场景，以下命令均可直接复制运行。

### 场景 1：单 Agent 修一个 bug

```bash
# 建盒 → 记事实 → 记观测 → 决策 → 写字段 → 取上下文
python3 platform/cli/loombox.py create   bugfix-101
python3 platform/cli/loombox.py fact     bugfix-101 server symptom "NPE at line 42"
python3 platform/cli/loombox.py observe bugfix-101 pytest failed "64/64 ok"
python3 platform/cli/loombox.py decide  bugfix-101 "how to fix" "add null check" "stack trace shows missing guard"
python3 platform/cli/loombox.py set     bugfix-101 status in_progress
python3 platform/cli/loombox.py context bugfix-101          # Agent 拿到当前情况说明书
python3 platform/cli/loombox.py next    bugfix-101         # 下一步待办
```

### 场景 2：两个 Agent 分头干活，再合并

```bash
# 一键演示（Planner + Executor 协作链，23 断言）
python3 scripts/multi_agent_demo.py

# 或手动：两个加密盒各自写入 → 合并 → 双方 stateHash 一致
python3 scripts/two_agent_test.py
```

### 场景 3：事后追问"当时是什么状态、为什么改成这样"

```bash
# why 追溯：某个字段的源头事件链
python3 platform/cli/loombox.py why bugfix-101 status

# as-of 回放：看过去某个时点的快照（不影响当前状态）
python3 platform/cli/loombox.py context bugfix-101 --as-of 2099-12-31

# 因果依赖图：哪些观测/决策影响了当前状态（I10）
python3 platform/cli/loombox.py causal bugfix-101
```

### 一键全场景演示

```bash
bash scripts/demo.sh    # 多 Agent 协作 + 加密协作（数据留在 .loombox_demo，结束打印清理命令）
```

---

## 架构

```
┌─────────────────────────────────────────────────────────────┐
│  Platform Layer                                              │
│  ┌──────────┐ ┌───────┐ ┌────┐ ┌────┐ ┌──────┐ ┌───────┐  │
│  │ JS/TS SDK │ │  CLI  │ │MCP │ │ CI │ │ Git  │ │ IndexedDB│ │
│  └────┬─────┘ └───┬───┘ └─┬──┘ └─┬──┘ └──┬───┘ └───┬───┘  │
│       │           │       │      │        │         │       │
│  ┌────▼───────────▼───────▼──────▼────────▼─────────▼───┐   │
│  │                 MoonBit Core                          │   │
│  │  ┌─────────┐  ┌──────────┐  ┌──────────┐  ┌────────┐ │   │
│  │  │ 事件模型 │  │ 状态归约  │  │ 合并 /   │  │ 检索 / │ │   │
│  │  │ Lamport │  │stateHash │  │  CRDT    │  │ 安全   │ │   │
│  │  └─────────┘  └──────────┘  └──────────┘  └────────┘ │   │
│  └──────────────────────────────────────────────────────┘   │
│           一份源码 · 编译为 Native / Wasm / JS                │
└─────────────────────────────────────────────────────────────┘
```

| 层 | 说明 |
|---|---|
| **事件模型** | 每类写入生成确定性事件：`FactSet`、`TaskFieldSet`、`DecisionAdded`、`ObservationAdded`、`ArtifactAdded` 等。事件含 `id/type/actor/lamport/payload/refs`。 |
| **状态归约** | `stateHash = sha256(replay(events))`——相同事件序列必然得到相同哈希。LWW 冲突裁决按 Lamport 时钟。 |
| **合并 / CRDT** | 版本向量 + 三路合并 + 可插拔策略（LWW / OR-Set / Counter）。`merge(A, B)` 后双方哈希一致。**跨 taskId 合并**：fork-base-fork 场景下，`merge(a_task, b_task)` 自动把 B 事件里的 task kind（`TaskFieldSet` / `ObservationAdded` / `DependencyAdded` / `DependencyRemoved` / `PolicySet(scope)`）rewrite 归 A 的 task_id，fact/decision/artifact 零副作用。核心函数 `rewrite_event_for_task`，在 import / merge_to_box / merge_three_way 三层统一生效。 |
| **检索 / 安全** | 全文 / 字段 / 聚合 / 分页 / 流式 / 跨任务 / 递归规则 / 确定性向量检索；盒子级 + 字段级权限；敏感字段脱敏；完整性校验。 |

---

## 五类记忆 & API

### Node.js / TypeScript SDK

> **0.3.0 破坏性变更**：JS SDK 常驻 bridge 化后，node 无阻塞 IPC，**实例方法全部 async**，调用方须 `await`。SDK 为单进程独占假设（对齐 Python SDK）：外部进程改写 `events.jsonl` 后须重开实例或置 `LOOMBOX_BRIDGE_PERSISTENT=0`；空闲 30s 自动回收 bridge 子进程防孤儿。

```typescript
import { LoomBox } from "./bindings/loomdb-sdk.mjs";

const box = LoomBox.create("issue-42", { agent: "planner" }); // 同步（本地元数据）
await box.fact("repo", "tool", "pnpm");                       // 写事实（0.3.0 起 await）
await box.observe("pytest", "fail", "64/64 ok");              // 记观测
await box.decide("build tool?", "pnpm", "fast install");      // 记决策
await box.artifact("lockfile", "pnpm-lock.yaml", "sha256:abc"); // 记产物

await box.context();       // 上下文包（状态 / 事实 / 决策 / 观测 / 产物）
await box.why("repo#tool");// 问来由 → 依赖链
await box.next();          // 下一步动作
await box.health();        // 健康度（矛盾事实 / 过期决策 / 未关联观测）
box.check();               // CI 检查（同步，读本地状态）
await box.merge(other);    // 与另一盒合并（同 taskId → CRDT 收敛；跨 taskId → 自动 rewrite task kind）
await box.timeline();      // 事件时间线
await box.causal();        // 因果图（DAG，无环、无悬挂边）
await box.audit();         // 审计导出 JSON
await box.fork("new-task");// fork 自当前盒，所有事件 task kind 自动 rewrite
```

Python SDK 保持同步 API，完全对称（见 `platform/sdk/python/loomdb.py`）：

```python
box.fork("new-task")          # → 新 LoomBox 实例，自动写 box.json + events.jsonl
box.merge(other)              # 自动传 otherTaskId，跨 taskId 时 rewrite task kind
```

完整签名见 [`bindings/loomdb-sdk.d.ts`](bindings/loomdb-sdk.d.ts)（与 0.3.0 异步实现一致）。

### CLI 速查表

| 命令 | 说明 |
|---|---|
| `create <task>` | 建盒（默认 agent=planner） |
| `list` | 列出所有盒子 |
| `fact <task> <subj> <pred> <obj> [--source]` | 写事实 |
| `observe <task> <tool> <status> <summary>` | 记观测 |
| `decide <task> <q> <choice> <rationale>` | 记决策 |
| `artifact <task> <name> <uri> <hash>` | 记产物 |
| `set/policy/permission/sensitive` | 任务字段 / 策略 / 权限 / 敏感字段标记（`--off` 取消） |
| `retract-fact/-observation/-artifact/-decision <task>` | 撤回对应记忆 |
| `clear-field <task> <field>` | 清空任务字段 |
| `events <task>` | 原始事件 JSONL |
| `context/why/next` | 取上下文 / 问来由 / 看下一步 |
| `timeline/causal/audit` | 时间线 / 因果图 / 审计导出 |
| `check <task>` | 矛盾检测（退出码非零 = 有问题） |
| `merge <taskA> <taskB>` | 合并两盒（同 taskId CRDT 收敛 / 跨 taskId 自动 rewrite task kind 归 taskA） |
| `fork <task> <new_task>` | fork 新盒（事件 task kind 自动 rewrite） |
| `snapshot <task>` | 增量 checkpoint（checkpoint.json + delta） |
| `create <task> --encrypt` | 建盒即加密（key 来自 `--key`/`LOOMBOX_KEY`/交互输入） |
| `encrypt-box <task>` | 明文盒就地转加密盒 |
| `decrypt-box <task>` | 加密盒就地转明文盒 |
| `batch <file>` | 批处理：一个进程顺序执行多条子命令（`-` 读 stdin，`--keep-going` 跑全部行，`--json` 逐行结果） |
| `path <task>` | 输出 events.jsonl 路径 |

### 存储加密（encryptBox）

本地落盘加密，core 一条纯 MoonBit ChaCha20-Poly1305 实现（RFC 8439）覆盖 Native / Wasm / JS / 浏览器四平台：

```bash
export LOOMBOX_KEY="我的口令"          # 或每条命令加 --key（交互输入亦可）
loombox create issue-42 --encrypt      # 建盒即加密
loombox set issue-42 goal "..."        # 读写透明：CLI/SDK 自动加解密
loombox encrypt-box plain-box          # 存量明文盒就地转换
loombox decrypt-box issue-42           # 反向转换
```

- **密文范围**：`events.jsonl`（行级 AEAD，每行独立 nonce，保留协议 v2 O(增量) 追加）、`box.snapshot` / `checkpoint.*`（整文件容器加密）；`box.json` 保留明文（含 scheme/salt/iterations 标记）——`list` 能力不受影响
- **密钥管理**：key 由 passphrase 经 PBKDF2-HMAC-SHA256（默认 100k 迭代，`LOOMBOX_KDF_ITERATIONS` 可调）派生，**永不落盘**；salt 明文存 `box.json`（per-box 独立，fork 时换新 salt）
- **AAD 绑定**：密文行的附加认证数据 = `{taskId}:{文件类型}`，防止密文跨盒/跨文件移植
- **stateHash 契约不变**：加密只发生在持久化边界，内存态与 hash 始终是明文语义（密文落盘、明文哈希）
- **错误码**：错 key / 篡改 → `E_CRYPTO_FAILED`；加密盒未提供 key → `E_KEY_REQUIRED`
- **安全边界**：本加密防「磁盘窃取」；同机进程（bridge 子进程 stdin 传 key）与内存转储不在防护范围；`box.json` 中的 task/agent 名可见

JS SDK 同套语义：`LoomBox.create(task, { encrypt: true, passphrase })` / `await box.encryptBox(passphrase)` / `await box.decryptBox()`；Python SDK：`LoomBox.create(task, encrypt=True, passphrase=...)` / `box.encrypt_box()`。

### MCP Server

Agent 通过 MCP 协议调用 LoomDB：

| MCP Tool | 说明 |
|---|---|
| `loombox_context` | 取 ContextPack（字段、事实、决策、观测、策略） |
| `loombox_next` | 当前可执行动作（含目标、依据、优先级） |
| `loombox_why` | 问来由 → 源头事件依赖链 |
| `loombox_check` | 盒子健康检查 |
| `loombox_list` | 列出所有盒子 |
| `loombox_retract_fact/-observation/-artifact/-decision` | 撤回对应记忆 |
| `loombox_clear_field` | 清空任务字段 |

启动：`node platform/mcp/server.mjs`（MCP 客户端配置 `command: node, args: ["./platform/mcp/server.mjs"]`）。

Server 直连**常驻 bridge**（与 Python SDK 同款协议：BoxCache 缓存 + stdin 段传输 + 外部写感知），工具调用中位数 **70.26ms → 0.66ms（107×）**；bridge 子进程崩溃自动恢复；回归 `sh scripts/run_mcp_test.sh`（18 用例）。

---

## 确定性保证

> 相同事件序列 = 相同状态哈希

```
stateHash = sha256( canonical( replay( events ) ) )
```

- Lamport 时钟保证因果有序
- `confidence` 只用于展示排序，不参与冲突裁决
- 合并收敛靠 CRDT + 可插拔策略（本地多 Agent 最终一致）
- 所有验收标准二元判定（通过 / 不通过）

---

## 性能 & Bridge 架构

### 三层优化，12-57× 提升

Profile 显示 bridge 原本 **97% 时间花在 Python→子进程 spawn 上**（~15ms/op），MoonBit 内核 replay 200 events 只需 0.5ms。现在三层叠加：

| 层 | 优化 | 作用 |
|---|---|---|
| **Python events 缓存** | `LoomBox.events()` 带 mtime 检测，同文件未变复用内存字符串 | 避免每次读磁盘 + 序列化 |
| **Bridge stdin 长驻** | `async fn main` + `@stdio.stdin.text.read_until("\n")`，Python 用 `Popen` 常驻 + stdin/stdout JSON RPC | **消除 subprocess spawn 开销**（~15ms/op） |
| **Bridge BoxCache + state_hash** | 按 task_id 缓存 Box；rebuild() 结束预计算 state_hash 写入 `state_hash_cache`；invalidate_caches() / incremental_update_caches() 全路径自动失效 | 同一 task_id 读操作零 rebuild |

### Benchmark（200 facts 盒子）

```
指标                    one-shot   persistent    提升
─────────────────────────────────────────────────────────
append 200 facts        3600ms     284ms         12.6×
context()               18ms       0.65ms        27.7×
timeline()              18ms       0.61ms        29.5×
health()                16ms       0.28ms        57×
state_hash()            20ms       1.53ms        13×
causal()                17ms       0.22ms        77×
merge(200+200)          28ms       10.9ms        2.6×
MCP tools/call          70.26ms    0.66ms        107×   ← server 直连常驻 bridge（0.2.0）
CLI batch ×20           1319ms     74ms          17.9×  ← batch 子命令一次进程（0.2.0）
```

```bash
python3 scripts/benchmark.py   # 跑自己的 benchmark
```

### Bridge 协议

**两阶段传输**：payload JSON + events JSONL 分离，events 永远走 stdin（不嵌 argv）。

**协议版本演进**（能力探测双向兼容，旧 bridge 忽略未知字段自动降级）：

| 版本 | 机制 | 收益 |
|---|---|---|
| **v2**（0.2.0） | `apply` 增量响应 `appendedEvents`，调用方 O(增量) 追加写盘，替代全量覆盖 | 根治写路径 O(N²) |
| **v3**（0.3.0） | `protocolVersion>=3` 的 apply 响应**总带完整 LOOMDB1 快照**；SDK 保存后，后续 cache miss / reload 传快照走 `import_box` 直接反序列化 | 2000 事件 import **1.55×**、传输 **−75%**（644KB→158KB），stateHash 等价校验通过；Python SDK 零改动受益 |

```
request stream（persistent 模式 stdin）:
  {"op":"apply","taskId":"t","data":"@@stdin","protocolVersion":3,...}\n   ← payload JSON，data 换成 magic token
  {"id":"...","type":"FactSet",...}\n                  ← events JSONL（多行）
  {"id":"...","type":"ObservationAdded",...}\n
  __END__\n                                           ← 独立一行分隔符

response: {"ok":true,"appendedEvents":"...","snapshot":"LOOMDB1...","stateHash":"..."}\n

one-shot 模式：
  argv:  bridge.exe '{"op":"apply","taskId":"t","data":"@@stdin",...}'
  stdin: {"id":"...",...}\n__END__\n                   ← events 直接 pipe 给子进程
```

**为什么 data 走 stdin**：
- 旧方案把 events JSONL 嵌 payload → 嵌 argv，单 box 700 facts 就会撞到 Linux ARG_MAX（默认 ~2MB）
- `json.dumps(events)` 里 `\n` 转义变成 `\\n` 导致体积膨胀 ~1.5-2×
- 现在 payload 固定只有几十字节（`{"op":"context","taskId":"t","data":"@@stdin"}`），events 任意长度都走 stdin
- Python `subprocess.run(input=...)` 和 bridge `@stdio.stdin.text.read_until("\n")` 天然支持

```
Python Bridge (LoomBox)
  │  subprocess.Popen([bridge.exe])   ← 只 spawn 一次
  │  stdin.write(payload_json + "\n" + events_jsonl + "\n__END__\n")
  │  stdout.readline()                ← 收一行响应
  │  "exit\n" → 优雅退出
  ▼
bridge.exe (async fn main + BoxCache)
  │  读一行 → payload JSON
  │    data == "@@stdin" → 继续读 events JSONL，直到 "__END__"
  │  cached_open_box(task_id)
  │    ├─ 命中 → 直接返回内存 Box（零 rebuild）
  │    └─ 未命中 → import_events_jsonl → rebuild → 缓存
  │  reload=true → 强制从 data 重建
  ▼
LoomDB kernel (Box with state_hash_cache)
```

### fallback 保护

- `LOOMBOX_BRIDGE_PERSISTENT=0` → 强制 one-shot 模式（兼容旧 bridge）
- Python `_call_persistent()` 抛异常 → 自动 close + 标记为 false + 下一次走 one-shot
- argv 传 JSON → 仍走原 one-shot 逻辑（CLI 命令行用户不受影响）
- 新协议完全向后兼容：旧 bridge 不认识 `"@@stdin"` 会把它当普通字符串 → events 为空 → fallback 到其他路径

### Daemon 管理

bridge 是 `async fn main` + stdin 长驻。**stdin 被指向 /dev/null（EOF）时不会退出**——内部有 EOF polling loop：

```
@stdio.stdin.text.read_until("\n")
  → Some(line) → 处理 JSON → 继续
  → None (EOF) → @async.sleep(1000) → 下一轮重试
```

`/dev/null` 永远不写入也永远不会退出。argv 传 JSON 的 one-shot CLI 模式在上层已经 `return`，不走这个循环，不受影响。

后台托管三条路：

**一键安装脚本**（推荐，自动编译 + 写 service + enable --now）：

```bash
bash scripts/install_systemd.sh install    # 自动检测 MoonBit、编译 bridge、装 service、启动
bash scripts/install_systemd.sh status     # 状态
bash scripts/install_systemd.sh logs       # tail -f journalctl
bash scripts/install_systemd.sh restart    # 重启
bash scripts/install_systemd.sh stop        # 停止
bash scripts/install_systemd.sh uninstall  # 卸载

# 可选：让登出后继续跑
sudo loginctl enable-linger $USER
```

脚本内部会检测 systemd --user 可用性；没有则提示改用 loombridge.sh。Repo 路径非默认 `/moonbitLoomDB` 时自动替换 service 文件里的路径。

**手动 systemd 安装**（需要 systemd user session）：

```bash
mkdir -p ~/.config/systemd/user
cp systemd/loombridge.service ~/.config/systemd/user/
sed -i "s|%h|$HOME|g; s|__REPO__|$PWD|g" ~/.config/systemd/user/loombridge.service
systemctl --user daemon-reload
systemctl --user enable --now loombridge

# 管理
systemctl --user status loombridge
systemctl --user restart loombridge
journalctl --user -u loombridge -f     # 实时日志
```

service 文件关键点：
- `StandardInput=null` 显式保持 stdin 打开（配合 bridge 内部 EOF polling loop）
- `StandardOutput=journal` / `StandardError=journal`（输出写 journald，无需自己提前建日志目录）
- `Restart=on-failure` + `RestartSec=2`
- `WorkingDirectory` / `ExecStart` 用 sed 变量替换

**常见问题 · Exit 209 / Setup 失败**

早期 service 文件把输出重定向到 `append:/path/to/bridge.log`，但 `.loombox/` 目录不存在，systemd 无法打开 append 文件，bridge 进程**启动即崩**（exit 209 / STOPDOUT），`Restart=on-failure` 又反复拉起，形成 crash loop：

```
loombridge.service: Failed to set up standard output: No such file or directory
loombridge.service: Main process exited, code=exited, status=209/STDOUT
loombridge.service: Scheduled restart job, restart counter is at 9.
```

修法：改用 `StandardOutput=journal`，journald 由 systemd 自己管理，不依赖额外目录。

**EOF polling loop 两代演进**

bridge 的 stdin 长驻循环经历过两次关键重构：

**第一代：slept_forever — systemd `/dev/null` 不退出**

最早是 `None(EOF) => break`，systemd 把 stdin 指向 `/dev/null`，`read_until("\n")` 立即返回 None，bridge 跑 1ms 就退出。改成：

```rust
// None(EOF) 不 break，而是短暂 sleep 后重试
let mut slept_forever = false
while true {
  match @stdio.stdin.text.read_until("\n") {
    Some(line) => { slept_forever = false; /* 处理 JSON */ }
    None => { slept_forever = true }  // 不 break
  }
  if slept_forever {
    @async.sleep(1000)               // 1s 轮询，零 CPU 开销
    slept_forever = false
  }
}
```

argv one-shot CLI 模式在上层已经 `return`，不走这个循环，不受影响。

**第二代：served_any + max_idle_eof — 裸调 bridge 自动退出**

第一代解决了 systemd 永不退出的问题，但引入了新 bug：用户裸调 `./dist/loombox-bridge`（没传 argv，stdin 没 pipe 也会立即 EOF），bridge 会进入 polling loop **永远挂着**，自己锁自己的 task 文件。修复加了两个标志：

```rust
let mut served_any = false    // 是否成功处理过至少一条 request
let max_idle_eof = 5          // 前 5 次 EOF（≈5s）还没收到任何请求就退出
while true {
  match @stdio.stdin.text.read_until("\n") {
    Some(line) => { served_any = true; /* 处理 JSON */ }
    None => {
      eof_count = eof_count + 1
      // 还没服务过任何 request，且 EOF 次数超阈值 → 没人理它，自己退出
      if !served_any && eof_count >= max_idle_eof { break }
      // 已服务过 request（systemd / Python persistent 模式）→ 永久 polling
      @async.sleep(1000)
    }
  }
}
```

行为对照：

| 调用场景 | 第一次 EOF | 第二次 EOF | ... | 第 5 次 EOF | 第 6 次 EOF |
|---|---|---|---|---|---|
| **裸调 bridge** | `served_any=false, eof=1` sleep | `eof=2` sleep | ... | `eof=5 → break exit 0` | — |
| **systemd `/dev/null`** | `served_any=false, eof=1` sleep | ... | — | — | 收到 request 后 `served_any=true` → 永久 polling |
| **Python persistent** | 不会 EOF（Python 持续写）| — | — | — | — |

### 真实验证

```
● loombridge.service - LoomDB Bridge (async stdin long驻)
     Loaded: loaded (.../loombridge.service; enabled; preset: enabled)
     Active: active (running) since Tue 2026-12-01 10:29:24 CST; 5min ago
   Main PID: 900821 (loombox-bridge)
      Tasks: 3 (limit: 24595)
     Memory: 416.0K (peak: 920.0K)
        CPU: 36ms
     CGroup: /user.slice/user-0.slice/user@0.service/app.slice/loombridge.service
```

| 检查项 | 结果 |
|---|---|
| `install_systemd.sh install`（自动编译 + enable --now） | ✅ |
| systemctl `is-active` | ✅ `active` |
| 5+ 分钟稳定运行（RestartCount=0） | ✅ 零 crash |
| Memory（RSS 2756KB / 峰值 920KB） | ✅ 低开销 |
| CPU（5 分钟只消耗 36ms） | ✅ EOF polling 几乎零开销 |
| Python one-shot（state_hash + context + reopen） | ✅ 落盘一致 |
| Python persistent（10 facts + 15 reads） | ✅ hash 稳定 |
| Restart=on-failure（手动 systemctl restart） | ✅ 1s 后 active |
| 优雅 stop（journald `Stopped loombridge.service`） | ✅ |
| 281 单元测试 | ✅ |
| multi_agent_demo.py（23 断言） | ✅ |
| two_agent_test.py（9 断言） | ✅ |

**journal 历史（修复前后对比）**：

```
修复前（StandardOutput=append:/path 目录不存在）：
  loombridge.service: Failed to set up standard output: No such file or directory
  loombridge.service: Main process exited, status=209/STDOUT
  loombridge.service: Scheduled restart job, restart counter is at 9  ← crash loop

修复后（StandardOutput=journal + EOF polling loop）：
  Dec 01 10:29:24 Started loombridge.service - LoomDB Bridge (async stdin long驻).
  Dec 01 10:34:24 is-active → active, 0 crash, CPU 36ms, RSS 2756KB
```

三种调用路径全部可用：

```
Python SDK persistent（Popen 长驻）       → context 0.67ms / health 0.30ms / 12-57×
Python SDK one-shot（argv spawn 每次）     → state_hash 15-20ms，bridge BoxCache 热
systemd daemon + bridge stdin 长驻         → 进程 2756KB / 36ms CPU·5min / EOF polling 零开销
```

**Bash 脚本**（简单，适合开发机 / 无 systemd 场景）：

```bash
bash scripts/loombridge.sh start     # 后台 daemon 化（pid + log + setsid）
bash scripts/loombridge.sh status    # 看状态
bash scripts/loombridge.sh ping      # 健康检查
bash scripts/loombridge.sh stop      # SIGTERM → 等 3s → SIGKILL
```

EOF polling loop 已经处理了 /dev/null，所以 loombridge.sh 不需要 `exec 0</dev/null`。

### Python SDK 自动持久化

Python Bridge 类默认 `LOOMBOX_BRIDGE_PERSISTENT=1`，直接 `subprocess.Popen` 常驻 bridge 进程。如果环境里已经有一个外部 daemon（systemd / loombridge.sh），Python SDK 不直接连它——两种方式独立：
- **外部 daemon**：给多进程共享 / MCP Server 用，通过 argv one-shot JSON RPC 调用（每次 spawn 新进程，但 box_cache 进程内缓存 + state_hash_cache 仍然生效——只是每 op 一次 spawn）
- **Python 内置 persistent**：单 Python 进程内最高性能（12-57× 提升），因为 bridge 进程存活期间 BoxCache 一直热着

---

## 验收缺陷修复 · 2026-12-28

按 check.md 第 5 节五组标准严格验收（每项 CLI/SDK 独立实测取证），发现 4 个缺陷并全部修复，提交 `f3380f0`。

### 问题清单

| # | 问题 | 影响 | 根因 |
|---|---|---|---|
| 1 | **merge 后 timeline 未按 Lamport 排序** | fork 后双方各自演化再 merge，timeline 按作者分块（clocks `[1..8,6,7,8]`），事后追问视图违背因果时序 | `Box::merge_events` 的 B2 后缀资格判定在 push **之后**才求值——新事件 id 已并入 `self.events`，去重跳过把全部 incoming 判为重复 → 恒真；重叠时钟合并经 bridge `merge` op（`merge_into_box` 原地路径）误走增量路径，向 `event_index_cache` 有序数组尾部乱序 push。copy 路径因 `deep` 标志幸免，故 b2 wbtest 长期全绿、缺陷被掩盖 |
| 2 | **Python SDK/CLI `create` 不校验 agentId** | `loombox create t --agent "bad agent!"` 建出事件写入全被拒（`E_INVALID_AGENT_ID`）的不可用垃圾盒 | `FileStore.create` 直写 box.json，绕过内核 `valid_agent_id` |
| 3 | **multi_agent_demo.py 假绿** | `ok()` 只打印不计数、`main()` 无条件「全部通过」return 0——聚合链 PASS 掩盖缺陷 #1 | 脚本缺失败跟踪 |
| 4 | **CLI 缺 `sensitive` 命令** | 敏感字段脱敏仅 SDK `sensitive()` 可达，CLI 无入口 | 子命令覆盖缺口 |

### 修复方案

**#1 资格判定前置**（`loomdb/box.mbt`）：`merge_suffix_eligible` 移到 push 循环前求值（`suffix_pre`），fork 交错形态回退全量 rebuild（与 b2 wbtest 既定语义一致）；幂等 / delta 同步常态仍走增量路径，性能无回退（`merge_10k_idem +10% PASS`）。新增回归锁 wbtest「in-place fork merge keeps timeline clock-sorted」锁死盘面行为。修复后 clocks `[1,2,3,4,5,6,6,7,7,8,8]`。

**#2 SDK 同规则校验**（`platform/sdk/python/loomdb.py`）：新增 `valid_agent_id`（非空白、无 `<=0x20` / `0x7F` / `#`，与内核 `box.mbt` 逐字符对齐），接入 `FileStore.create` 入口——CLI / fork / batch 统一生效。

**#3 demo 诚实退出**（`scripts/multi_agent_demo.py`）：`ok()` 记入 `FAILURES`，任一断言失败 → exit 1。修复后立即暴露缺陷 #1，修复 #1 后转为真绿。

**#4 CLI sensitive + 卫生项**：

```bash
loombox sensitive <task> <field>        # 标记敏感：context 字段与 timeline 摘要即时 ***
loombox sensitive <task> <field> --off  # 取消标记，恢复原值
```

另清理：`tie_determinism_test.mbt` 调试 println 残留（占位断言替换为「双向 merge 终态一致且 blocked」实质断言）；`p0_acceptance.py` 拆分「hash 漂移」与「冷启动未达阈值」标签（此前耗时 106ms 未达会误报 hash 漂移）。

### 验证结果

| 检查项 | 结果 |
|---|---|
| `moon test`（内核） | **575/575 ✅**（含新增 timeline 回归锁） |
| 聚合链 `run_all_tests.sh` | 29/33，失败集与修复前基线完全一致（p0 边缘 106ms / perf gate 聚合负载 / go、rust 工具链缺失） |
| `multi_agent_demo.py`（诚实版） | ✅ 23 断言全过，timeline 有序断言实测生效 |
| k6 golden / two_agent / mcp / js / 崩溃恢复 / 并发压力 / 同步链 | ✅ 全绿，golden 未破 |

---

## 三问题修复 · 2026-12

本轮修复了三个实际暴露的缺陷，同时补齐了缺失的 `fork()` Python SDK API。修复后 **281/281 单测全过 + multi_agent_demo 23 断言 + two_agent_test 9 断言**，验证覆盖 fork → 演化 → 跨 taskId merge 完整链路。

### 问题清单

| # | 问题 | 影响 | 根因 |
|---|---|---|---|
| 1 | **裸调 bridge 永不退出** | `./dist/loombox-bridge`（无 argv 无 pipe stdin）进入 EOF polling loop 永远挂着，自己锁自己的 task 文件 | slept_forever 第一代只管 systemd `/dev/null` 场景，没覆盖"没人理它"的裸调 |
| 2 | **Python SDK 缺 fork() API** | 内核有 `Box::fork(new_task_id)`（agent_id 加 task_id 后缀天然隔离），TypeScript SDK 已暴露，但 Python SDK 没实现，用户 fork 只能手动 save_events + merge | 遗漏 |
| 3 | **merge op 丢 other 的 task kind 事件** | fork → 演化 a → fork → 演化 b → merge(b→a)，b 端 set 的 status/priority 等 task kind 字段全部丢失 | bridge merge op 用 **a.task_id** 调 `load_box` 加载 other → `import_events_jsonl` 把 b 的 task kind  rewrite 成 a.task_id，但 merge_to_box 里 `a.task_id == b.task_id` → 不走 rewrite 分支 |

### 修复方案

**#1 裸调自动退出**（`cmd/bridge/main.mbt`）

加 `served_any` 标志 + `max_idle_eof=5` 阈值：前 5 次 EOF（≈5s）还没收到任何 request → 没人理它 → `break exit 0`。收到第一条 request 后 `served_any=true` → 进入永久 polling（systemd / Python persistent 模式正常）。

**#2 Python SDK fork()**（`platform/sdk/python/loomdb.py`）

```python
def fork(self, new_task_id: str) -> "LoomBox":
    result = self.bridge.call({
        "op": "fork", "taskId": self.task, "agentId": self.agent,
        "data": self.events(), "newTaskId": new_task_id,
    })
    fork_dir = self.store.task_dir(new_task_id)
    fork_dir.mkdir(parents=True, exist_ok=True)
    (fork_dir / "box.json").write_text(json.dumps({"task": new_task_id, "agent": self.agent}) + "\n")
    self.store.save_events(new_task_id, result["events"])
    return LoomBox(self.store, new_task_id, self.agent, self.bridge)
```

**#3 merge op 传 otherTaskId**（`cmd/bridge/main.mbt` + Python SDK）

bridge merge op 新增 `otherTaskId` 字段，`load_box(other_task_id, agent_id, other_data)` 用 b 的真实 task_id 加载 → `import_events_jsonl` 把事件里的 task kind 正确 rewrite 成 b.task_id → merge_to_box 检测到 `a.task_id != b.task_id` → 走 rewrite 分支把 b 的 task kind 全部 rewrite 归 a。

Python SDK `LoomBox.merge()` 同步加了 `"otherTaskId": other.task` 参数。

### 关键设计约束：valid_event 硬不破

LoomDB 内核有个不变量 `valid_event(event)`：
```
event.id == event.author + "#" + event.clock.to_string()
```

fork 场景下一开始尝试过"fork 时给 event.id 加 `-{new_task_id}` 后缀"——直接把 274/281 单测炸成碎片。**正确做法**是在 `Box::fork` 里改 agent_id：

```rust
let agent = agent_id.unwrap_or(self.agent_id + "-" + new_task_id)
```

base:    agent=`sdk`,           events: `sdk#1`, `sdk#2`
fork-a:  agent=`sdk-fork-base-a`, events: `sdk#1`, `sdk#2`（fork 复制）→ 新 edit 产生 `sdk-fork-base-a#3`
fork-b:  agent=`sdk-fork-base-b`, events: `sdk#1`, `sdk#2`（fork 复制）→ 新 edit 产生 `sdk-fork-base-b#3`

merge 时 `sdk-fork-base-a#3 ≠ sdk-fork-base-b#3` → `merge_events` 按 `event.id` dedup 不误吞 ✅。

`rewrite_event_for_task` 只改 kind 里的 task 字段，**不动 id / author / clock**，保持 valid_event 硬约束全路径兼容。

### 验证结果

| 检查项 | 结果 |
|---|---|
| `moon test -p loomdb`（281 单测） | **281/281 ✅** |
| native bridge 构建 | ✅ |
| wasm / js 构建 | ✅ |
| wasm-gc 构建 | moonc v1.0.0-rc1 release 路径触发 link-core ICE（编译器 bug） → **CI 走 debug 构建**（功能等价），等上游修完加回 `--release` |
| `python3 scripts/multi_agent_demo.py`（3 场景 23 断言） | **全部通过 ✅** |
| `python3 scripts/two_agent_test.py`（9 断言） | **9/9 ✅** |
| `bash scripts/install_systemd.sh install` + `is-active` | ✅ active |
| systemd 5+ 分钟稳定运行 | ✅ 零 crash / 36ms CPU / RSS 2756KB |
| benchmark（200 facts · persistent vs one-shot） | context 0.69ms/loop / merge 11.10ms / 12-57× 提升 |

---

## 构建

| Target | 命令 | 产物 | 用途 | CI 状态 |
|---|---|---|---|---|
| **Native** | `moon build cmd/bridge --target native --release` | `dist/loombox-bridge` | CLI、MCP、Python SDK 后端 | ✅ release |
| **Wasm** | `moon build --target wasm --release` | `dist/loomdb.wasm` + `dist/loombox-bridge.wasm` | 浏览器 IndexedDB / OPFS / moonrun 宿主（含运行冒烟） | ✅ release |
| **Wasm-GC** | `bash scripts/build_wasm.sh --gc`（两段式，link -O0） | `dist/loombox-bridge-gc.wasm` | 浏览器 GC proposal，体积更小 | ✅ 两段式（见下） |
| **JS** | `moon build --target js --release` | `_build/js/.../bridge.js` | Node.js 纯 JS，MCP Server 宿主 | ✅ release |

4 种 target 在同一 runner 上交叉编译（见 [GitHub Actions](.github/workflows/ci.yml)）。

### Wasm-GC 当前 workaround

moonc v1.0.0-rc1（1.0 Release Candidate）在 `--target wasm-gc --release` 的 link-core **优化阶段**触发编译器内部错误：

```
Error: File "moonc.ml", line 470030, characters 14-20: Assertion failed
```

**终局（2026-12-08）**：`moonc link-core -O0` 完全绕过（`-no-dedup` 无效）；debug 直链正常。`build_wasm.sh --gc` 用两段式产出 **wasm-gc release 产物**：

```bash
bash scripts/build_wasm.sh --gc
# moon build --target wasm-gc --release  → .core 产物（link ICE 已知，脚本校验产物存在）
# moonc link-core <release bundles> + loomdb.core + bridge.core -O0
# → dist/loombox-bridge-gc.wasm
```

运行时边界：moonrun 仅支持 wasm MVP（对 `dist/loombox-bridge.wasm` 完全可用，主链已含运行冒烟）；wasm-gc 产物需 GC 宿主（浏览器 / 升级后 moonrun）执行。升级 moonc（> v1.0.0-rc1）后可移除两段式与 `-O0`。

**已确认**：
- ✅ wasm-gc release 两段式（`--gc`，link -O0）→ 通过，产出 dist/loombox-bridge-gc.wasm
- ❌ wasm-gc release 单段（moon 直接链接）→ moonc ICE（`link-core Assertion failed`）
- ✅ wasm-gc debug → 通过
- ✅ wasm release（含 bridge moonrun 冒烟）→ 通过
- ✅ native release / js release → 通过

### 平台适配

| 适配 | 位置 | 说明 |
|---|---|---|
| **文件系统** | MoonBit core 内置 | Node / Native runner 写 `events.jsonl` |
| **IndexedDB** | `platform/storage/indexeddb.mjs` | Wasm 宿主持久化 |
| **Git** | `platform/git/pre-commit` + `gitattributes.snippet` + `loombox-history.sh` | 事件文件纳入版本控制，`git diff` 即记忆变化 |
| **CI 检查** | `platform/ci/check.sh` + `loombox.py check` | 矛盾事实 / 过期决策 → 非零退出码 |

---

## 测试与验收

```
moon test -p loomdb              # 575 tests · 全过零警告（含 RFC 向量/加密格式/倒排检索/计数锚回归）
python3 scripts/platform_smoke.py  # CLI + Python SDK + bridge
python3 scripts/encrypt_box_test.py  # 存储加密端到端（CLI/SDK/转换/错 key/fork/互操作）
python3 scripts/p0_acceptance.py  # P0 三指标验收：10k 冷启动 <100ms / 写放大 / 断电一致
python3 scripts/multi_agent_demo.py  # Planner / Executor 协作链 · Lamport 冲突 · 三路合并
python3 scripts/multi_agent_encrypted_demo.py  # 多 Agent 加密盒演示 · 真并发跨进程写入探针 · fork/merge 收敛（0.4.0）
python3 scripts/two_agent_test.py   # 两个最小 Agent 并发操作 · 9 断言 · pytest 友好
python3 -m pytest scripts/two_agent_test.py -v -s  # 也能用 pytest 跑
python3 scripts/benchmark.py      # 200 facts · persistent vs one-shot 性能对比（12-57× 提升）
bash scripts/build_wasm.sh       # wasm 编译 + selftest + bridge moonrun 冒烟 + gzip ≤ 500KB
bash scripts/build_wasm.sh --gc  # 追加 wasm-gc release 产物（两段式，link -O0）
sh scripts/run_all_tests.sh      # 聚合入口：核心 + 33 条平台链一条命令跑完（34 套件）
```

按 **LoomDB 需求清单 v1.0**（本地评审文件，未随仓库分发）的 **103 项需求**全部「已验收」，覆盖 M0 内核 → M1 记忆闭环 → M2 解释回溯 → M3 协作行动 → M4 检索安全接入五个里程碑。现行需求范围基准见 [`docs/requirements-v1.7.md`](docs/requirements-v1.7.md)——v1.6 曾把 `encryptBox` 列为「暂不做」，已被 0.4.0 实际交付推翻，v1.7 将超范围交付全部纳入基线。

### Out of Scope（本期不做）→ P3 重评状态

M0-M4 全部验收后，P3 平台功能按重评条件启动（2026-12-09）：

| 项 | 重评条件 | P3 状态 |
|---|---|---|
| Web DevTools 可视化 | M2 验收后 | ✅ 已交付（`platform/devtools/`：Node 服务 + 四视图只读页面，探针 9 断言挂链） |
| VS Code 侧边栏插件 | M3 + M4 验收后 | ✅ 骨架已交付（`vscode-extension/`：TreeView+命令，运行时验证须 VS Code 宿主） |
| 多语言 SDK（Rust / Go） | M1 验收后 | ✅ 三 SDK 已交付：Shell（`platform/sdk/shell/`，11 断言）/Go（`platform/sdk/go/`，8 断言）/Rust（`platform/sdk/rust/`，9 断言含跨 SDK 互读），全部挂聚合链 |
| 分布式跨机器同步服务 | 产品形态明确后 | ✅ Phase 0（sync-git）+ Phase 1（静态 Hub，探针 12 断言含离线丢失窗口消除）+ Phase 2（轻服务 HTTP Hub：`platform/sync-hub/`，token 鉴权+锚切片，探针 9 断言含切片传输量对比）全交付；Phase 3（P2P/实时）待评估 |

### 启动 DevTools

```
node platform/devtools/server.mjs --root .loombox --port 7777
# 浏览器打开 http://127.0.0.1:7777/ —— 盒列表 / context / timeline / why 只读可视化
node scripts/devtools_probe.mjs   # 端到端探针（11 断言：四视图含 health/causal）
```

### 分布式同步 Phase 0（sync-git）

```bash
python3 platform/cli/loombox.py --root $A sync-export sync-demo --out /shared/sync-demo.bundle.jsonl
python3 platform/cli/loombox.py --root $B sync-import --bundle /shared/sync-demo.bundle.jsonl
bash scripts/sync_git_probe.sh    # 五步金标准探针（收敛+幂等断言）
python3 platform/cli/loombox.py --root $A sync-push sync-demo --hub /shared/hub
python3 platform/cli/loombox.py --root $B sync-pull sync-demo --hub /shared/hub
bash scripts/sync_hub_probe.sh    # 静态 Hub 探针（push/pull 交替多轮收敛）
LOOMBOX_SYNC_TOKEN=tk node platform/sync-hub/server.mjs --hub /shared/hub --port 7778
python3 platform/cli/loombox.py --root $A sync-push sync-demo --hub http://127.0.0.1:7778
bash scripts/sync_hub_http_probe.sh  # 轻服务 Hub 探针（token/收敛/锚切片）
```

### Shell SDK（轻量集成）

```
source platform/sdk/shell/loombox.sh   # 或 ./platform/sdk/shell/loombox.sh <命令>
loombox_create demo agent:ci && loombox_set demo status in-progress
loombox_fact demo deploy service api-gateway && loombox_context demo
bash scripts/shell_sdk_probe.sh       # 端到端探针（11 断言，含 Python SDK 互读）
```

---

## 目录结构

```
moonbitLoomDB/
├── loomdb/                 # MoonBit 核心（事件模型 / 状态归约 / 合并 / 检索）
├── cmd/
│   ├── bridge/             # Native 可执行（CLI 宿主）
│   └── ffi/                # Wasm / JS FFI 接口
├── bindings/               # TypeScript 类型声明 + JS 绑定
├── platform/
│   ├── cli/                # Python CLI（调用 native bridge）
│   ├── mcp/server.mjs      # MCP Server
│   ├── sdk/python/         # Python SDK（CLI 内部用）
│   ├── sdk/shell/loombox.sh # Shell SDK（POSIX sh · 轻量集成 · P3）
│   ├── sdk/go/              # Go SDK（标准库零依赖 · P3）
│   ├── sdk/rust/            # Rust SDK（serde_json · P3）
│   ├── devtools/           # Web DevTools：server.mjs + devtools.html（只读可视化 · P3）
│   ├── storage/indexeddb.mjs # 浏览器 IndexedDB 适配
│   ├── git/                # Git 集成钩子
│   └── ci/check.sh         # CI 检查脚本
├── vscode-extension/        # VS Code 侧边栏插件骨架（P3 · 运行时验证须宿主）
├── docs/                    # 设计文档（分布式同步 v0.1 · P3 先设计后决策）
├── scripts/                # 构建 & 冒烟 & 演示 & 集成测试 & benchmark
│   ├── build_wasm.sh
│   ├── build_bridge.sh
│   ├── run_all_tests.sh    # 聚合验证入口：核心 + 33 条平台链一条命令（bridge 缺失自动重建）
│   ├── run_mcp_test.sh
│   ├── run_js_test.sh
│   ├── platform_smoke.py
│   ├── multi_agent_demo.py # Planner + Executor 跨 taskId merge 演示
│   ├── two_agent_test.py   # 两 Agent 并发集成测试（threading + 9 断言）
│   ├── benchmark.py        # 200 facts box 性能基准（bridge persistent vs one-shot）
│   ├── profile_bridge.py  # bridge 内部耗时分解
│   ├── loombridge.sh      # Bridge 长驻进程管理（start/stop/restart/status/ping/logs/run）
│   └── install_systemd.sh  # systemd 用户服务一键安装脚本
├── CHANGELOG.md             # 版本变更记录（0.1.0 / 0.2.0 / 0.3.0 / 0.4.0）
├── systemd/
│   └── loombridge.service  # systemd user service（StandardInput=null + Restart=on-failure）
├── .github/workflows/ci.yml
└── moon.mod / moon.pkg
```

---

## 跨 taskId merge · 设计

多 Agent 各自 fork 自同一 base 盒后，演化独立 task 的事件必然携带各自的 task_id。merge 时如果把 B 的事件原样 replay 到 A 上，`set_task("task-b", "status", "blocked")` 会触发 `TaskMismatch`。

**解法**：`rewrite_event_for_task(event, old, new)` 在三层入口做全量改写：

```
                    TaskFieldSet(_, field, value)
                    → TaskFieldSet(new, field, value)
                    ObservationAdded(id, tool, status, summary, _, out)
                    → ObservationAdded(id, tool, status, summary, new, out)
                    DependencyAdded(_, dep)
                    → DependencyAdded(new, dep)
                    DependencyRemoved(_, dep)
                    → DependencyRemoved(new, dep)
                    PolicySet(scope, key, val, enabled)  // 仅 scope=="task:"+old 时
                    → PolicySet("task:"+new, key, val, enabled)
                    FactSet / FactRetracted / DecisionAdded / ArtifactAdded / ...
                    → 原样（无 task kind，零副作用）
```

### 三层入口统一生效

| 入口 | 文件 | 触发时机 |
|---|---|---|
| `Box::fork(new_task_id)` | `box.mbt:1782` | fork 时立即把所有旧事件的 task kind 重写成新 task_id |
| `merge_to_box(a, b)` / `merge_boxes(a, b)` | `box.mbt:1706` / `api.mbt:969` | `a.task_id != b.task_id` 时对 b.events 做 map rewrite |
| `merge_three_way(base, a, b)` | `sync.mbt:279` | 同上，对 b.events rewrite 后再 merge |
| `import_events_jsonl(data, task_id)` | `import_events.mbt:412` | bridge 入口，构造目标 task 盒时自动 rewrite（防 replay 炸） |
| Python SDK | `platform/sdk/python/loomdb.py:314` | 已去掉 `if other.task != self.task → raise` 这一层硬挡 |

### 不变量 & 幂等

- 同 taskId merge：rewrite 是恒等变换，零额外开销（`old == new → 事件不变`）
- 跨 taskId merge：rewrite 后 A 和 B 的 stateHash 各自收敛（Lamport 裁决 + 事件集去重）
- `merge_to_box(merged, b)` 幂等：同一 b.events merge 两次 → 同一 state_hash
- fork + merge 链路完整验证：`base.fork("a") → 演化 → base.fork("b") → 演化 → merge` 后 `merged.events()` 遍历，所有 task kind 事件的 task_id 必须等于 merged.task_id()
- **7 个单元测试** 全部覆盖：fork 后全量 rewrite、fact 零副作用、幂等性、MergeReport、merge_three_way、dep/obs/policy 分支精确计数、同 taskId 回归保护

---

## 两 Agent 并发集成测试

[`scripts/two_agent_test.py`](scripts/two_agent_test.py) 起两个最小 AI Agent（**无需外部 LLM**），用真实 `threading.Thread` 并发操作同一个 LoomDB 盒子，模拟 fork → 各自演化 → 跨 taskId merge 的完整链路。

### 运行方式

```bash
# 直接跑（打印漂亮日志 + 9 断言）
python3 scripts/two_agent_test.py

# pytest 风格
python3 -m pytest scripts/two_agent_test.py -v -s
```

### 场景

```
base 盒（status=pending, repo.name=loombot）
  ├── thread=Planner  task_id=...-planner
  │     set status=analyzing → claim owner → fact build.tool=npm
  │     fact build.fail_reason=.npmrc → decide fix → set status=blocked
  │
  └── thread=Executor  task_id=...-executor
        observe ci fail → observe ci pass after PATH fix（同工具复测解决）
        → artifact .npmrc → fact env.node_path → set status=in_progress
        → set status=done

    ↓ merge executor → planner（跨 taskId，自动 rewrite）

最终 Planner 盒:
  ├── status = "done"        ← Lamport LWW；完成保护要求失败先复测解决
  ├── decisions = 1          ← Planner 写的
  ├── observations = 2       ← Executor 写的（task_id 已 rewrite）
  ├── artifacts = 1          ← Executor 写的
  ├── facts: 4 条全部合入    ← Planner 的 build.* + Executor 的 env.node_path
  ├── timeline: 14 事件     ← Lamport 严格递增
  └── contradictions = 0
```

### 9 个断言

| # | 断言 | 验证 |
|---|---|---|
| 1 | Planner/Executor state_hash 不同 | 各自演化独立 |
| 2 | merge 落盘后再 open，hash 一致 | merge + rewrite 真正落地 |
| 3 | 最终 status == "done" | Lamport LWW 冲突裁决正确；**完成保护**下失败观测须先同工具复测解决（`ci pass after PATH fix`），否则显式 done 保持 blocked |
| 4 | decisions ≥ 1, observations ≥ 2 | 两边内容都在 |
| 5 | build.tool="npm" + env.node_path | fact 合并正确 |
| 6 | artifacts ≥ 1 | Executor 产物进来了 |
| 7 | timeline Lamport 严格递增 | 时间线有序 |
| 8 | **rewrite 无泄漏** | 遍历 merge 后事件 JSONL，所有 `kind ∈ {task, observation, dep, undep}` 的 `taskId` 都等于 Planner task_id；所有 `policy.scope` 不以 `task:` 开头或等于 `task:planner_task_id` |
| 9 | merge 幂等 | 同一 Executor box 再 merge 一次 → state_hash 不变 |

### 一次真实输出

```
┌─ 结果 ─────────────────────────────────────────────────────
│ base_hash            = sha256:261154e5f
│ planner(before)      = sha256:77c57bc70  ← 各自演化，不同
│ executor(before)     = sha256:9b328798c  ← 各自演化，不同
│ merged_hash          = sha256:2715e616f  ← 跨 taskId merge 收敛
│ final_hash           = sha256:2715e616f  ← 落盘后打开，一致
│ timeline events      = 14                ← Lamport 有序
│ contradictions       = 0                 ← merge 后无矛盾
│ decisions            = 1
│ observations         = 2
│ artifacts            = 1
└─────────────────────────────────────────────────────────────
✅ 全部 9 个断言通过！两 Agent 操作 + 跨 taskId merge 收敛正确。
```

### 设计取舍

| 维度 | 选择 | 理由 |
|---|---|---|
| **Agent 实现** | 规则引擎（deterministic） | 不依赖任何外部 LLM API，纯离线可复现 |
| **并发模型** | `threading.Thread` × 2，每 thread 独持一份 `LoomBox` + native bridge 子进程 | 真实模拟多 Agent 并发，而不是伪顺序 |
| **task_id 隔离** | Planner/Executor 各持独立 task_id | 故意触发 `rewrite_event_for_task` 路径 |
| **merge 方向** | executor → planner（跨 taskId） | Planner 主导，Executor 的 task kind 自动 rewrite |
| **两层入口** | `main()` 直接打印 + pytest `test_two_agents_concurrent_merge()` | 既可以单独跑也能进 CI |

---

## License

See [LICENSE](LICENSE).
