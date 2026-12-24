# LoomDB 需求文档 v1.7

> 版本 1.7 · 2026-12-24 · 状态：现行有效（唯一范围基准）
> 取代 v1.6（本地评审文件，未随仓库分发）；
> v1.0 需求清单的验收记录见 [README · 测试与验收](../README.md)。

---

## 1. 文档目的与修订说明

需求文档曾长期停留在仓库外的本地评审文件（v1.0 清单 → v1.6 修订），与仓库实现脱节：
v1.6 仍把存储加密 `encryptBox` 列为「暂不做」，而 0.4.0 已将其完整交付。本文档（v1.7）
随仓库分发，将需求范围与实现对齐，消除范围沟通偏差。

| 版本 | 内容 | 状态 |
|---|---|---|
| v1.0 | 需求清单 103 项，M0–M4 五里程碑 | 全部「已验收」 |
| v1.6 | 2026-12-08 本地修订，`encryptBox` 列为「暂不做」 | 判定失效（已被交付推翻） |
| **v1.7** | **对齐真实范围：v1.0 基线 + 超范围交付全部纳入** | **现行** |

## 2. 已验收基线（v1.0 · M0–M4）

103 项需求全部验收，覆盖五个里程碑：

- **M0 内核**——事件溯源多 Agent 记忆内核：五类记忆（事实/状态/决策/观测/产物）、
  Lamport 时钟、确定性 `stateHash = sha256(replay(events))`
- **M1 记忆闭环**——写入/查询/回放/快照恢复、增量 checkpoint、
  CRDT 三路合并（lww/mvr/or-set/counter）、fork/merge
- **M2 解释回溯**——`context` / `why` / `asOf` / 步进回溯、因果依赖图
- **M3 协作行动**——行动/计划（优先级、去重、人工确认、依赖、超时重试、计划树）、
  多 Agent 冲突消解
- **M4 检索安全接入**——全文+字段检索、聚合、分页、流式、跨任务、递归依赖、
  向量检索；权限与字段级脱敏、完整性校验

以上为 v1.0 基线，103 项需求全部验收。

## 3. 范围修订：v1.6 判定失效项与超范围交付

以下能力超出 v1.6 文档规划，已随版本实际交付
（v1.6 中 `encryptBox` 的「暂不做」判定自此作废）：

| 能力 | v1.6 判定 | 实际交付 |
|---|---|---|
| 存储加密 `encryptBox` | 暂不做 | ✅ 0.4.0（细节见下） |
| 协议 v2 增量写 | 未规划 | ✅ 0.2.0——`appendedEvents` 增量响应，根治写路径 O(N²) |
| 协议 v3 预解析快照缓存 | 未规划 | ✅ 0.3.0——import 1.55×、传输量 −75% |
| bridge 常驻化 | 未规划 | ✅ 0.3.0——JS/MCP 常驻 bridge + 空闲回收防孤儿（Python/CLI 同语义） |

`encryptBox` 0.4.0 交付要点：

- 纯 MoonBit ChaCha20-Poly1305（RFC 8439 向量全过）+ PBKDF2-HMAC-SHA256
  （100k 迭代，`LOOMBOX_KDF_ITERATIONS` 可调）
- 行级 AEAD（每行独立 nonce）+ 容器加密（`LOOMBOX-ENC1` 头）；
  AAD 绑定 `{taskId}:{文件类型}` 防跨盒/跨文件移植
- 覆盖 Native / Wasm / JS / 浏览器四平台；`stateHash` 契约不变（密文落盘、明文哈希）

## 4. 当前有效范围（v1.7）

在 v1.0 基线之上，以下能力已交付并纳入现行承诺范围：

### 4.1 存储与协议

- 协议 v4：组合 data（snapshot+delta）、merge 增量响应、snapshot 节流
  （写放大 −80%）、`export_events_jsonl` 权威视图
- WAL 语义：事件追加写（O(增量)）+ 尾部截断容忍（断电撕裂行跳过、完整行硬失败）
- 冷热分层：compact 后盘面三件套（events/snapshot/checkpoint）分层；100k 事件单盒全链实证
- 全写路径原子替换（临时文件 + `os.replace`），快照时钟头 + 双锚（clock|count）
- `stateHash` 跨端契约：同一输入 native / wasm / js 逐字节一致（差分测试锁死）

### 4.2 检索与查询

- 3-gram 倒排索引（gram/kind/field 三类，与全量扫描等价性属性测试锁死）
- 布尔查询组合（AND/OR/NOT + 括号，结构化 AST）
- 跨盒查询下推（filter/limit/cursor 推至各盒，合并层 top-k）
- 流式分页 O(N)（倒排单种子 + 验证早停 + 二分定位）

### 4.3 运行时与可观测性

- BoxCache：LRU + 容量上限 + TTL 租约（`LOOMBOX_CACHE_CAPACITY` / `LOOMBOX_CACHE_TTL_MS` 可调）
- 内核级 profiler 埋点（rebuild / canonical / index 分阶段耗时，`profile` op 协议级开关）
- 崩溃恢复混沌测试（随机 kill 后 `stateHash` 与事件数一致）、跨 target 差分测试

### 4.4 平台生态（P3 全交付）

- SDK：Python / JS（async）/ Shell / Go / Rust，跨 SDK 互读探针挂聚合链
- MCP Server（直连常驻 bridge）+ IndexedDB 浏览器存储 + Git 集成（pre-commit/gitattributes）
- Web DevTools 四视图只读可视化、VS Code 侧边栏插件（骨架）
- 分布式同步 Phase 0–2（sync-git / 静态 Hub / 轻服务 HTTP Hub）+ 设计文档 v0.1
- CI 门禁：性能阈值 + 趋势对比（>10% 回退 CI 变红）

### 4.5 验收口径

```
moon test -p loomdb              # 374 tests 全过零警告
sh scripts/run_all_tests.sh      # 核心 + 平台链 12/12 全绿
bash scripts/build_wasm.sh       # wasm gzip ≤ 500KB + selftest
```

## 5. 已知边界（本期明确不承诺）

以下为当前实现的已知边界，不构成需求承诺；后续治理另行评审：

- 事件签名 `sign_event` 为 `sha256(event + secret)` 构造，非标准 MAC
- 跨进程文件锁缺失（单进程独占假设），多写者同盒并发写未承诺
- 向量检索为暴力点积，向量索引不落盘
- compact 后的盒子三方合并受限（`E_COMPACTED_SOURCE`）
- 分布式同步 Phase 3（P2P / 实时）待产品评估
