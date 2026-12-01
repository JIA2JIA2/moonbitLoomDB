# LoomDB · 多 Agent 记忆内核

<!-- badges: start -->
[![CI · Unit tests](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml/badge.svg)](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml)
[![CI · Native](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml/badge.svg?job=cross-build&matrix.target=native)](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml)
[![CI · Wasm](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml/badge.svg?job=cross-build&matrix.target=wasm)](https://github.com/YourOrg/moonbitLoomDB/actions/workflows/ci.yml)
<!-- badges: end -->

> 本地优先 · 事件溯源 · 确定性强

LoomDB 把任务过程中的事实、状态、决策、观测和产物记录为可回放的事件，向 Agent 提供**上下文、解释与下一步动作**。核心用 [MoonBit](https://moonbitlang.com) 实现，一份源码可编译为 **Native / Wasm / Wasm-GC / JS** 四端。

---

## 快速开始

```bash
# 安装 MoonBit
curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash

# 编译 & 跑测试
git clone <repo-url> moonbitLoomDB && cd moonbitLoomDB
moon test -p loomdb           # 281 单元测试全过
bash scripts/build_wasm.sh    # → dist/loomdb.wasm
bash scripts/build_bridge.sh  # → dist/loombox-bridge
python3 scripts/platform_smoke.py  # CLI + Python SDK 端到端
python3 scripts/multi_agent_demo.py  # 3 场景 24 断言（跨 taskId merge）
python3 scripts/two_agent_test.py  # 两个 Agent 并发操作（9 断言 · pytest 友好）

# CLI 速览
python3 platform/cli/loombox.py create issue-42
python3 platform/cli/loombox.py fact    issue-42 repo tool pnpm
python3 platform/cli/loombox.py observe issue-42 pytest passed "64/64 ok"
python3 platform/cli/loombox.py context issue-42      # 取上下文包
python3 platform/cli/loombox.py why     issue-42 repo # 问来由
python3 platform/cli/loombox.py next    issue-42      # 看下一步动作
python3 platform/cli/loombox.py check   issue-42      # CI 检查（有矛盾则退出码非零）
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

```typescript
import { LoomBox } from "./bindings/loomdb-sdk.mjs";

const box = LoomBox.create("issue-42", { agent: "planner" });
box.fact("repo", "tool", "pnpm");                        // 写事实
box.observe("pytest", "fail", "64/64 ok");                // 记观测
box.decide("build tool?", "pnpm", "fast install");        // 记决策
box.artifact("lockfile", "pnpm-lock.yaml", "sha256:abc"); // 记产物

box.context();       // 上下文包（状态 / 事实 / 决策 / 观测 / 产物）
box.why("repo#tool");// 问来由 → 依赖链
box.next();          // 下一步动作
box.health();        // 健康度（矛盾事实 / 过期决策 / 未关联观测）
box.check();         // CI 检查（有矛盾则退出码非零）
box.merge(other);    // 与另一盒合并（同 taskId → CRDT 收敛；跨 taskId → 自动 rewrite task kind）
box.timeline();      // 事件时间线
box.causal();        // 因果图（DAG，无环、无悬挂边）
box.audit();         // 审计导出 JSON
box.fork("new-task");// fork 自当前盒，所有事件 task kind 自动 rewrite
```

完整签名见 [`bindings/loomdb-sdk.d.ts`](bindings/loomdb-sdk.d.ts)。

### CLI 速查表

| 命令 | 说明 |
|---|---|
| `create <task>` | 建盒（默认 agent=planner） |
| `list` | 列出所有盒子 |
| `fact <task> <subj> <pred> <obj> [--source]` | 写事实 |
| `observe <task> <tool> <status> <summary>` | 记观测 |
| `decide <task> <q> <choice> <rationale>` | 记决策 |
| `artifact <task> <name> <uri> <hash>` | 记产物 |
| `set/policy/permission` | 任务字段 / 策略 / 权限 |
| `events <task>` | 原始事件 JSONL |
| `context/why/next` | 取上下文 / 问来由 / 看下一步 |
| `timeline/causal/audit` | 时间线 / 因果图 / 审计导出 |
| `check <task>` | 矛盾检测（退出码非零 = 有问题） |
| `merge <taskA> <taskB>` | 合并两盒（同 taskId CRDT 收敛 / 跨 taskId 自动 rewrite task kind 归 taskA） |

### MCP Server

Agent 通过 MCP 协议调用 LoomDB：

| MCP Tool | 说明 |
|---|---|
| `loombox_context` | 取 ContextPack（字段、事实、决策、观测、策略） |
| `loombox_next` | 当前可执行动作（含目标、依据、优先级） |
| `loombox_why` | 问来由 → 源头事件依赖链 |
| `loombox_check` | 盒子健康检查 |
| `loombox_list` | 列出所有盒子 |

启动：`node platform/mcp/server.mjs`（MCP 客户端配置 `command: node, args: ["./platform/mcp/server.mjs"]`）。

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

## 构建

| Target | 命令 | 产物 | 用途 |
|---|---|---|---|
| **Native** | `moon build cmd/bridge --target native --release` | `_build/native/.../bridge.exe` | CLI、Node 文件系统后端 |
| **Wasm** | `bash scripts/build_wasm.sh` | `dist/loomdb.wasm` (211KB / 89KB gzip) | 浏览器 IndexedDB / OPFS |
| **Wasm-GC** | `moon build --target wasm-gc --release` | `bridge.wasm` | 浏览器，MVP + GC |
| **JS** | `moon build --target js --release` | `bridge.js` | Node.js 纯 JS，MCP Server 宿主 |

4 种 target 在同一 Ubuntu runner 上交叉编译（见 [GitHub Actions](.github/workflows/ci.yml)）。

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
moon test -p loomdb              # 281 tests · 全过（含 7 个跨 taskId merge 集成测试）
python3 scripts/platform_smoke.py  # CLI + Python SDK + bridge
python3 scripts/multi_agent_demo.py  # Planner / Executor 协作链 · Lamport 冲突 · 三路合并
python3 scripts/two_agent_test.py   # 两个最小 Agent 并发操作 · 9 断言 · pytest 友好
python3 -m pytest scripts/two_agent_test.py -v -s  # 也能用 pytest 跑
bash scripts/build_wasm.sh       # wasm 编译 + selftest + gzip ≤ 500KB
```

按 [LoomDB 需求清单 v1.0](LoomDB_需求清单-评审版.md) 的 **103 项需求**全部「已验收」，覆盖 M0 内核 → M1 记忆闭环 → M2 解释回溯 → M3 协作行动 → M4 检索安全接入五个里程碑。

### Out of Scope（本期不做）

| 项 | 重评条件 |
|---|---|
| 存储加密 `encryptBox` | M4 验收后 |
| VS Code 侧边栏插件 | M3 + M4 验收后 |
| Web DevTools 可视化 | M2 验收后 |
| 多语言 SDK（Rust / Go） | M1 验收后 |
| 分布式跨机器同步服务 | 产品形态明确后 |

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
│   ├── storage/indexeddb.mjs # 浏览器 IndexedDB 适配
│   ├── git/                # Git 集成钩子
│   └── ci/check.sh         # CI 检查脚本
├── scripts/                # 构建 & 冒烟 & 演示 & 集成测试脚本
│   ├── build_wasm.sh
│   ├── build_bridge.sh
│   ├── platform_smoke.py
│   ├── multi_agent_demo.py # Planner + Executor 跨 taskId merge 演示
│   └── two_agent_test.py   # 两 Agent 并发集成测试（threading + 9 断言）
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
        observe ci fail → observe install pass → artifact .npmrc
        fact env.node_path → set status=in_progress → set status=done

    ↓ merge executor → planner（跨 taskId，自动 rewrite）

最终 Planner 盒:
  ├── status = "done"        ← Lamport LWW，Executor 最后一次写胜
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
| 3 | 最终 status == "done" | Lamport LWW 冲突裁决正确 |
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
