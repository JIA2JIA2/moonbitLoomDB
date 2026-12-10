# LoomDB 分布式跨机器同步 · 设计文档（P3 · 先设计后决策）

> 状态：**Phase 0/1/2 + Phase 3 轮询 daemon 已实现交付**（2026-12-10：sync-export/import、sync-push/pull、轻服务 HTTP Hub、sync-watch 轮询 daemon + 冻结回归修复；
> 聚合链 20/20 全绿；长连接推送为可选增强留需求触发、P2P 维持非目标 §7.2）。本文档 v0.1 为设计稿，实现过程中 §4.3/§6-1/§7
> 已按实证修正（tie 确定性反转、阶段状态标注见 §7 表格）。
> 定位边界回顾：LoomDB 是「本地任务记忆本」，**不是云端数据库**。本设计同步的是「盒子副本」，
> 交付形态仍是本地优先（offline-first），同步是可选叠加能力。

## 1. 目标与非目标

### 目标
- 同一台用户的多台机器（工作机 / 笔记本 / CI）上的同一 task 盒子收敛到一致状态。
- 多个 Agent（不同机器、不同身份）对同一 task 的协作写入最终一致。
- 断网可用（offline-first）：写永远本地成功，同步后台最终收敛。
- 冲突可观测：跨机器冲突不静默丢失（复用 P1-c conflictsCount/明细契约）。

### 非目标
- 不是实时协同编辑（Google Docs 类秒级同步）——秒级延迟可接受。
- 不做中心化云端存储/账号体系——同步服务无状态化（不落用户数据）。
- 不解决任意两副本的强一致（线性一致读）——最终一致 + stateHash 校验。

## 2. 为什么事件溯源天然适配跨机器同步

LoomDB 的核心不变量恰好是同步需要的全部基础：

| 内核既有能力 | 同步中的角色 |
|---|---|
| append-only 事件流 | 同步单元 = 事件，只追加不涂改，无删改冲突面 |
| Event.id = author#lamport 全局唯一 | 事件身份天然跨机器唯一（merge 已按 id 去重） |
| Lamport 时钟 | 因果排序，跨机器时钟偏移不敏感（逻辑钟不依赖墙钟） |
| stateHash（canonical 全序指纹） | 副本收敛判定：事件集相同 → hash 相同，O(1) 校验 |
| merge_events 三方合并（确定性） | 同步冲突裁决直接复用——已实测幂等 merge 10k 100ms、确定性 wbtest 锁死 |
| count| 双锚契约（P1 0c669d2） | 副本间「谁落后谁」的判定复用（行数+时钟双锚，同 clock 并发不误判） |
| encryptBox（AAD 绑定 task:文件） | 密文副本可直接同步——解密在端内，传输层只见密文 |

**关键结论：同步 = 「把远端缺失事件拉来 + merge」的循环**。内核不需要为同步新增任何
状态归约逻辑，新增的全部是传输层与会话管理。

## 3. 拓扑与角色

### 3.1 推荐拓扑：Hub-Spoke（起步形态）
```
 machine A (agent:planner@A) ─┐
 machine B (agent:worker@B) ──┼──► Hub（无状态中转）◄──► machine C (agent:review@C)
 machine D (CI, 只读拉取) ────┘
```
- **Hub 无状态**：只存「task → 事件包」的信箱（可对象存储/git/目录），不归约不裁决。
- **Spoke 主动**：每台机器 pull（拉远端包）→ 本地 merge → push（推本地新事件包）。
- 冲突裁决在 Spoke 端完成（merge_events 确定性），Hub 永远只是信箱——**服务端零信任、零逻辑**。

### 3.2 备选拓扑：P2P 直推
- agent 间直连（HTTP/本地网络）——延迟最低，但发现/NAT/在线率问题多。
- 留作 Phase 3（实时协同）的演进方向，Phase 1 不做。

### 3.3 备选拓扑：Git-as-Transport（零服务端）
- `.loombox/` 直接进 git 仓库，机器间以 git pull/push 交换——**Hub=git 远端**。
- 零新增服务端代码；事件包即 JSONL 文件，git 天然去重。
- 缺点：同步粒度 = push 粒度（非实时）、大文件仓库膨胀（事件包按 task 分片可缓解）。
- **推荐作为 Phase 0 验证形态**（先证明语义收敛，再上 HTTP Hub）。

## 4. 数据流与协议（Phase 1 · Hub-Spoke）

### 4.1 事件包（event bundle）格式
```jsonc
// {task}.bundle.jsonl —— 与 events.jsonl 同构（每行一条 Event JSON）
// 头部一行同步元信息（复用 LOOMDB1 的锚思路）：
{"bundle":"LOOMSYNC1","task":"my-task","fromMachine":"A","clock":8500,"count":8500}
{"id":"agent:planner#8501","author":"agent:planner","clock":8501,"kind":"fact",...}
...
```
- 锚行使 Hub 与对端能 O(1) 判断包的覆盖范围（复用 P1 双锚契约语义）。
- 包内事件按 clock 有序（与 export_events_jsonl 一致，接收端可流式校验）。

### 4.2 会话循环（每台 Spoke）
```
pull:  GET {hub}/{task}/bundle?since={my_clock}       # 增量拉取
merge: merge_events(local, remote_events)              # 确定性三方合并（已有 op）
push:  POST {hub}/{task}/bundle                        # 推本地 clock>last_pushed 的事件
verify: stateHash 对账（可选，拉远端 stateHash 比对）  # 收敛判定的最终手段
```
- **幂等性**：merge 按 id 去重 + 幂等（已 wbtest 锁死）——重复 pull/push 无副作用。
- **增量游标**：`since={clock}` 不够（同 clock 并发）——**用 count 锚**：`since={clock}:{count}`
  （复用 P1 双锚，服务器按锚切片，双锚不符时全量兜底）。
- **断电一致**：本地 merge 与盘面写盘沿用既有 append-only + 快照锚机制，无新增窗口。

### 4.3 冲突与收敛语义
- **同一键不同值**（fact 同 (subject,predicate) 不同值）：Lamport 大者胜（既有裁决）。
- **同 Lamport tie**：compare_event 全序（clock→author→id）确定性裁决，与 merge
  方向/顺序无关（tie_determinism_test 正反双向实证）——**跨机器 tie 确定性已天然
  成立**（原 v0.1 误判为「保留先合并者」非确定性来源，已修正，见 §6-1）。
- **retract 跨机器**：retract 是事件（可同步），被 retract 的目标事件若尚未同步——
  retract 事件先到则目标事件到后被正常 retract（事件溯源语义自动处理）。
- **收敛判定**：各 Spoke 事件集相同（id 集合相等）→ stateHash 必相同（canonical 全序）。

## 5. 传输层选项对比

| 选项 | 服务端成本 | 实时性 | 离线友好 | 安全 | 适配阶段 |
|---|---|---|---|---|---|
| Git 仓库 | 零（git 托管） | push 粒度 | 极好 | git 凭据 + encryptBox | Phase 0 验证 |
| HTTP Hub（对象存储） | 低（静态桶） | 分钟级 | 好 | TLS + encryptBox | Phase 1 |
| HTTP Hub（自建服务） | 中（进程+存储） | 秒级 | 好 | TLS + token | Phase 2 |
| P2P 直推 | 无服务端 | 实时 | 差（在线率） | 端到端 | Phase 3 |

## 6. 开放问题（产品决策点，实现前必须回答）

1. **~~同 Lamport tie 的跨机器确定性~~（已实证解除，2026-12-09）**：原判断「tie 保留
   先合并者 → 先合并者不同 → facts 不同 → 永不收敛」被预研实证推翻——tie 裁决实为
   compare_event 全序（clock→author→id）**确定性**给出，正反 merge 方向双向 blocked
   幸存（loomdb/tie_determinism_test.mbt 固化）。**残留关注**：author 字典序依赖
   MoonBit String.compare 的序稳定性（跨 moonc 版本理论可变；跨机器一致性=同一
   moonc 产物，实践无风险）。**方案 a/b/c 不再需要**，决策点移除。
2. **盒所有权与信任**：任何知道 Hub 地址与 task 名的机器都可写——是否需要 per-task 写入
   白名单（agent id 名单）？encryptBox 的 key 分发（passphrase 如何到新机器）？
3. **删除语义**：task 整体删除/归档的跨机器传播（墓碑事件 vs 快照协议外信号）。
4. **传输安全**：encryptBox 副本同步时 Hub 只见密文（推荐）；明文副本同步是否禁止？
5. **同步身份**：同一用户多机器的 agent 身份是 `agent:planner@machineA` 还是沿用
   `agent:planner`（后者违反「同 author 跨进程并发 seq 碰撞被拒」边界，须机器后缀）？
6. **Hub 的实现形态**：静态对象存储（零逻辑，锚切片由客户端做）vs 轻服务（服务端切片）。

## 7. 分阶段路线（若决定实现）

| 阶段 | 交付 | 验证 | 状态 |
|---|---|---|---|
| Phase 0 | Git-as-transport：`sync-export`/`sync-import` 子命令（bundle 导出/导入，幂等导入） | 两本地目录模拟两机器，merge 收敛 + stateHash 一致探针 | ✅ 已交付（4ad635f，sync_git_probe 9 断言） |
| Phase 1 | 静态 Hub：`sync-push`/`sync-pull`（Hub 目录=对象存储模拟，最新覆盖） | 三目录 push/pull 交替收敛 + 多轮收敛探针 | ✅ 已交付（507441e，sync_hub_probe 12 断言含离线丢失窗口消除 2598931） |
| Phase 2 | 轻服务 Hub + 增量锚切片 + token：`platform/sync-hub/server.mjs`（GET/PUT bundle、LOOMBOX_SYNC_TOKEN Bearer 鉴权、GET ?since={clock}:{count} 双锚切片锚不符全量兜底、healthz）+ CLI sync-push/pull 的 --hub 支持 http(s):// URL | Hub server + 两目录客户端探针（token 401/收敛/金标准 hash/切片 11→6 行传输量对比） | ✅ 已交付（af1d395，sync_hub_http_probe 9 断言） |
| Phase 3 | 自动化同步 daemon：sync-watch 轮询（--hub 多值/--interval/--once）；长连接推送（可选增强）；P2P（非目标 §1） | sync_watch_probe 双 daemon 收敛/反向/hash 一致（冻结回归修复后时序稳定化） | ✅ 轮询 daemon 已交付（cb8dbde + 冻结回归修复）；长连接推送 ⏸ 可选增强留需求触发；P2P 维持非目标（§1） |

> 实际交付命名：`sync-export`/`sync-import`（Phase 0）、`sync-push`/`sync-pull`（Phase 1）——
> 与本表设计期的 `sync-git` 统称对应；Phase 1 的「bundle 上传对象存储」以静态目录模拟落地
> （Hub 目录语义与对象存储一致，URL 化为部署细节）。

每个阶段的验收都以「**两副本独立演化 → 各自 merge 对方 → 事件集相等 → stateHash 相等**」为
金标准（Phase 0 即可全部复用既有 merge/锚/hash 设施，内核零改动）。

### 7.2 Phase 3 评估（2026-12-10，轮询形态交付后）

**已交付**：sync-watch 轮询 daemon（--hub 多值/--interval/--once，cb8dbde）——对全部 hub 交替
pull+push，秒级延迟（interval 可调）。**满足 §1 目标与「非实时协同编辑」边界**（§1 明示秒级
延迟可接受；长连接/SSE 留后续评估的声明兑现为本节评估结论）。

**冻结缺陷修复（本轮实证）**：daemon 长驻进程的 bridge 端 BoxCache cache-hit 时
get_or_load 直接返回缓存盒（data 参数被忽略）——SDK invalidate 只清 SDK 侧缓存标记，
bridge 端盒无法重载盘面（双 daemon 实证：live 事件 10s 不传播、Hub bundle 冻结 7 行）。
修复=invalidate 后下次调用自动带 reload=true 走 load_box 全量重载（dbg 对照：B live=0
冻结 → B live=2 / hub live_in_hub=2 全链路传播）。探针时序稳定化：固定 sleep 1.5 改轮询
daemon.log 首轮完成标志（冷启动高负载下的时序窗口依赖消除）。

**长连接推送（SSE/WebSocket）评估**：收益=同步延迟 interval(1s)→即时；成本=server.mjs
连接管理（有状态连接、断线重连、事件流协议扩展）——**服务端从无状态信箱变有状态，架构级
新增**。登记为可选增强，触发条件=「秒级轮询延迟不满足的真实工作流」出现；当前 §1 边界内
不需要。

**P2P 直连评估**：维持 §1 非目标（NAT 穿透/节点发现为部署级限制——daemon docstring 已声明
peers 须显式可达地址）。

**结论**：Phase 3 的自动化同步目标由轮询 daemon 满足（sync_watch probe 挂聚合链）；剩余的
长连接推送为可选增强留需求触发，P2P 维持非目标——**Phase 3 无未决的产品决策阻塞**。

### 7.1 Phase 0 实施细节（拍板材料）

**CLI 子命令签名**（platform/cli/loombox.py，Python 层 ~80 行，内核零改动）：

```
loombox sync-export <task> --out <bundle文件> [--clock <锚>]   # 头(LOOMSYNC1+双锚)+events JSONL
loombox sync-import <task> --bundle <bundle文件> [--json]      # bundle events → data=全量 → bridge apply（幂等）
```

**复用面**：
- 导出：SDK `export_events_jsonl()`（权威视图，含 v4 组合段/rewrite 后语义）+ 双锚
  （snapshotAnchor 或 events_line_count）
- 导入：bridge apply（data=bundle events 全量——merge_events 按 id 去重幂等，重复导入无副作用；
  tie 裁决确定性见 §6-1 实证）
- 「git-as-transport」=bundle 文件放入 git 管理的交换目录（语义验证不依赖 git 搬运本身——
  共享目录 cp 亦可跑通全部探针）

**验证脚本**（scripts/sync_git_probe.sh，挂聚合链可选项）：
1. 目录 A 建 task → 写 N 条 → `sync-export`（bundle v1）
2. 目录 B `sync-import` → 事件数=N、hash_A_前段 与 B 对齐
3. 目录 B 追加 M 条 → `sync-export`
4. 目录 A `sync-import` → **事件数=N+M、A/B stateHash 一致**（金标准）
5. 重放导入（幂等）→ 事件数不变（幂等性断言）

**工作量**：~80 行 CLI + ~60 行探针；内核/bridge 零改动（纯 SDK/CLI 组合）。

## 8. 实现预估算力（供决策参考）

- Phase 0：bundle 导出/导入 ~200 行（bridge 新 op 或 SDK 层拼装）+ 探针——内核零改动。
- Phase 1：Hub 为静态桶，SDK 增 pull/push ~300 行。
- Phase 2：轻服务 ~500 行（独立进程，非 MoonBit 内核）+ 鉴权。
- 主要风险：~~§6-1 tie 确定性~~已实证解除（compare_event 全序确定性）——Phase 0
  内核零改动且无契约迁移风险。

---

**决策请求**：是否进入 Phase 0（Git-as-transport 验证语义收敛，内核零改动、可随时废弃）？
原 §6-1 tie 方案（a/b/c）经预研实证解除（tie 裁决本就确定性），无需拍板。
