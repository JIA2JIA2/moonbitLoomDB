# Changelog

本项目遵循 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/) 格式，版本号遵循语义化版本（SemVer）。

## [Unreleased]

### Security

- **事件签名改用 HMAC-SHA256（G1 · 轨道 G 加密与安全）**：`sign_event`
  原实现为 `sha256(event + "\u{1f}" + secret)` 的非 MAC 拼接构造，存在
  长度扩展与密钥混淆的伪造风险。改为 RFC 2104 HMAC-SHA256（复用
  `crypto.mbt` 已有 `hmac_sha256`，密钥/消息分离），新签名前缀
  `sig:hmac:`（9 字符前缀 + 32 字节 HMAC 的 64 hex）。
  - 迁移路径：`verify_event` 兼容校验旧 `sig:sha256:` 前缀（按原算法
    重算逐字节比对），旧盒历史签名不失效；未知前缀一律判伪（防伪装成
    旧格式绕过 HMAC）。新增 `legacy_sign_event` 仅用于测试构造旧格式
    签名，生产路径不主动调用。
  - 测试：新增 G1 专项用例（前缀/长度固定、确定性、密钥分离无长度扩展、
    旧签名迁移兼容、未知/空/伪造前缀拒绝）；内核 486/486 全绿。
  - 生产接入（旁路签名表，零 stateHash 风险）：新增 `Box::sign_event_ledger(secret)`
    对盒内全量事件按确定性序逐条 HMAC 签发、`Box::verify_event_signatures(ledger, secret)`
    逐条重算比对。签名表**纯派生、不入事件流、不进 canonical、不进 stateHash**
    （与 integrity ledger 同性质，但带密钥，能区分合法签发者与伪造者——
    integrity ledger 的自哈希无密钥，任何人可重算伪造）。密钥由调用方传入，
    不落盘。测试固定往返/错密钥判伪/篡改判伪/格式错误判伪/stateHash 不变。
- **脱敏策略增强（G7 · 轨道 G 加密与安全）**：敏感字段脱敏从固定 `***` 全遮
  扩展为三档可配策略。新增 `Box::set_sensitive_mode(field, mode)`，mode ∈
  `full`（缺省，等同原 `***`，向后兼容）/ `partial`（首尾各保留 2 字符，
  中间掩码，如 `alice@example.com`→`al***om`）/ `hash`（输出
  `hash:<sha256 前 12 hex>`，可比对不可逆）。按角色差异化：对该 agent
  字段不可见时恒全遮 `***`（强遮），敏感策略仅作用于可见 agent。
  - 关键：脱敏策略为**旁路归约态**（`SecuritySet("smode",...)` 事件派生），
    **不进 canonical、不进 stateHash**——经测试固定 `set_sensitive_mode`
    前后 stateHash 逐字节不变；与 sensitive 标志本身（进 canonical）解耦。
  - 测试：内核 492/492 全绿；新增 3 用例（三档模式、角色差异化不可见强遮、
    非法策略被拒 + stateHash 不变）。

### Changed

- **版本号统一（A4 · 轨道 A 工程基线）**：`moon.mod`（0.4.0）、CHANGELOG
  最新发布节（[0.4.0]）、README 顶部版本锚点三处对齐。plan 早期指出的
  「0.1.2 / 0.3.0 / 0.3.0 三处不一致」已在前序提交收敛至 0.4.0；本次
  补齐 README 顶部一行「当前版本 0.4.0」锚点，读者可从入口直接确认版本，
  无需翻 CHANGELOG。README 内出现的 v2/v3/0.2.0/0.3.0 注释为协议演进史，
  非当前版本号，保持原样。

### Added

- **平台测试矩阵扩展（K7 · 轨道 K 测试质量）**：K1-K6 各链独立测试，
  **缺加密+合并+崩溃恢复+多 Agent 六链组合场景**。本次新增：
  - **`scripts/k7_combo_test.py`**：组合场景测试——加密盒建盒 → 多 Agent
    并发写入 → 截断事件文件模拟崩溃 → 重启恢复 → 合并两盒 → 验证
    stateHash 一致 + 事件完整。
  - 挂入 `run_all_tests.sh` 聚合链（与 K2/K3/K4/K5/K6 并列）。
  - 端到端验证：6/6 通过（建盒/写入/截断/恢复/合并/一致性）。
- **可选 KDF 评估接口（G4 · 轨道 G 加密与安全）**：当前 PBKDF2-HMAC-SHA256
  已满足安全需求，Argon2id（内存硬函数）完整实现工作量大。本次先定义
  可插拔 KDF 接口：
  - **`KdfMethod` 枚举**：`Pbkdf2Sha256`（当前实现）+ `Argon2id`（占位）。
  - **`derive_key_with_method`**：按方法选择 KDF 派生密钥。当前仅
    `Pbkdf2Sha256` 可用（与 `derive_key_hex` 等价），`Argon2id` 返回
    `CryptoFailed`（占位，未来实现）。
  - stateHash 零影响：纯接口定义，不改加密格式——K6 golden 回归 PASS。
  - 内核 574/574 全绿。
- **wasm-gc `-O0` workaround 状态验证（F8 · 轨道 F 运行时）**：F8 原计划
  移除 wasm-gc `--release` 的 `-O0` workaround（等上游 moonc 修复
  link-core ICE）。**2026-12-28 验证：ICE 仍存在**——`moonc link-core`
  在 wasm-gc `--release` 下仍崩溃，输出 ICE 报告链接。workaround 不能
  移除，继续保留 debug 构建。CI 注释已更新标注验证日期。
- **wasm 体积与启动优化门禁（F7 · 轨道 F 运行时）**：当前 wasm 产物
  体积（gzip 后）已远低于 500KB，但 **CI 无体积门禁**——回归后体积
  膨胀无人知晓。本次新增：
  - **`wasm-size-gate` job**（`.github/workflows/ci.yml`）：构建 wasm
    release + wasm-gc debug，gzip 后逐个检查 ≤512000 bytes（500KB），
    超限则 CI 失败。
  - 本地实测：wasm release gzip=216KB、wasm-gc debug gzip=290KB——
    均远低于 500KB 门禁，有充足余量。
  - 体积数据记录：CI 输出每个产物的 raw/gzip 大小，便于追踪趋势。
- **并行 replay / 索引构建框架（F6 · 轨道 F 运行时）**：MoonBit/wasm
  当前单线程，事件 apply 有依赖（decision→fact）不能真并行。但
  **索引构建**（倒排/实体/向量）每个事件独立提取，可按类型分片后独立
  构建局部索引，最后确定性归并。本次新增：
  - **`Box::parallel_build_indexes`**：按实体类型分片（decisions /
    observations / artifacts / actions）→ 独立构建 → 确定性归并。
    当前顺序执行（wasm 单线程），但分片接口为未来多线程（wasm-threads /
    native parallel）预留扩展点。
  - **分片函数**：`build_decision_indexes` / `build_observation_indexes` /
    `build_artifact_indexes` / `build_action_indexes`——可独立调用，
    只重建对应类型的索引。
  - 等价性锁死：分片构建结果与全量 `rebuild_entity_indexes` 完全一致
    （测试 1 验证）；单分片独立构建不影响其他分片（测试 2）；空分片
    不报错（测试 3）。
  - stateHash 零影响：纯索引重建，不改事件流——K6 golden 回归 PASS。
  - 内核 571/571 全绿。
- **一键演示与文档站（J10 · 轨道 J 平台生态）**：现有演示脚本分散
  （`multi_agent_demo.py` / `multi_agent_encrypted_demo.py`），**缺统一入口
  + 文档索引页**。本次新增：
  - **`scripts/demo.sh`**：一键演示入口——自动清理旧数据 → 跑多 Agent
    协作演示 → 跑加密演示 → 显示结果摘要 + 下一步指引。端到端验证：
    全部场景通过（多 Agent 协作 + 加密 8/8）。
  - **`docs/index.md`**：文档站索引页——汇总快速开始、核心文档、API
    参考、轨道总览、脚本工具、加密安全六大板块。
- **CI 检查增强（J7 · 轨道 J 平台生态）**：现有 CI（`.github/workflows/ci.yml`）
  只跑 `moon test` + 四目标构建，**缺数据层完整性检查**。本次新增：
  - **`scripts/ci_checks.py`**：扫描盒数据目录（含 box.json 的子目录），
    执行三项检查：
    1. **完整性**：events.jsonl 每行 JSON 合法、事件 id 唯一、clock 单调
    2. **悬空引用**：DecisionAdded 的 supports/against 引用的
       fact/observation id 必须存在（防合并后引用断裂）
    3. **加密状态**：box.json encryption 元数据与 events.jsonl 内容一致
       （防明文盒误标加密 / 加密盒忘存元数据）
  - **CI 挂入**：新增 `ci-checks` job（`.github/workflows/ci.yml`），
    对 `.loombox` 数据目录跑检查；无数据目录时退化为语法编译验证。
  - 端到端验证：3 个测试盒（好盒 / 悬空引用盒 / 重复 id 盒）——好盒通过、
    悬空引用与重复 id 均被检出（exit=1）。
- **Git 集成增强（J6 · 轨道 J 平台生态）**：现有 Git 集成仅是
  `git diff events.jsonl`（`loombox-history.sh`），**大盒 diff 整行增删
  难读 + merge 冲突无自动解决**。本次新增两个脚本：
  - **`loombox-git-diff.sh`**：按事件 id 对齐 diff——相同 id 的事件只
    显示内容变化（`~ id:xxx`），新增/删除的 id 单独列出（`+/-`），
    未变的不显示。输出 `N added, M removed, K changed` 摘要。
  - **`loombox-git-merge.sh`**：git merge driver（配置
    `*.jsonl merge=loombox`）——按事件 id 三方合并：ours 独有保留、
    theirs 独有补充、双方都有但内容不同时 ours-wins（简化策略，未来
    可接 loombox compact 三方合并）。输出冲突统计。
  - 用法：
    - diff：`loombox-git-diff.sh old.jsonl new.jsonl`
    - merge：`git config merge.loombox.driver "loombox-git-merge.sh %O %A %B"`
      + `.gitattributes: *.jsonl merge=loombox`
- **浏览器存储扩展 OPFS（J5 · 轨道 J 平台生态）**：浏览器端已有
  IndexedDB 适配层（`platform/storage/indexeddb.mjs`），**缺 OPFS
  （Origin Private File System）适配**——OPFS 比 IndexedDB 更适合大文件
  （事件日志、快照），浏览器原生原子写入、配额更大。本次新增：
  - **`OPFSStore`**（`platform/storage/opfs.mjs`）：与 `IndexedDBStore`
    同接口（create/metadata/events/saveEvents/list/remove/checkpoint），
    浏览器端直接注入 `navigator.storage.getDirectory()` 即可。
  - **内存 mock** `MemoryOPFS`：Node.js 测试用，模拟 OPFS 文件系统
    （文件路径 → 内容 Map）。
  - 加密路径与 IndexedDBStore 完全对齐（derive_key / encrypt_lines /
    decrypt_lines / AAD 绑定盒身份）。
  - 测试：7 用例（CRUD roundtrip / 重复创建 / 缺失任务 / list / remove /
    checkpoint 全流程 / 缺失 checkpoint）；全部通过。
- **MCP 订阅式通知（J2 · 轨道 J 平台生态）**：H5 已有 Python SDK
  `subscribe(callback, interval)` 后台线程轮询 stateHash，但 **MCP 侧无
  对应工具**。MCP 是无状态请求-响应协议，不能跑后台线程——改为轮询
  模式：
  - **`loombox_subscribe`** 工具：首次调用缓存当前 stateHash 并返回
    baseline（`first: true`）；后续调用对比缓存，变化时返回
    `{changed: true, newHash, previousHash}`，否则 `{changed: false}`。
  - 客户端定时调用（如每 1s）即等效于 H5 的后台轮询。
  - 复用 bridge `state_hash` op + 外部写感知（reload=true 检测）。
  - MCP 回归 18/18 全绿。
- **MCP 工具集扩展（J1 · 轨道 J 平台生态）**：MCP server 原有 10 个工具
  （context/next/why/check/list/4×retract/clear_field），**缺检索/合并/
  审计类**。本次新增 3 个工具：
  - **`loombox_search`**：按 text/kind/field/value/limit 搜索盒内
    facts/decisions/observations（复用 bridge `search` op，C4 倒排索引
    快路径生效）。
  - **`loombox_merge`**：合并外部 JSONL 事件到盒（复用 bridge `merge`
    op，增量 apply + 落盘快照/事件）。
  - **`loombox_audit`**：导出 G6 审计日志（复用 bridge `audit` op）。
  - 全部走外部写感知（readDataForRequest → reload=true 检测），与现有
    写工具同一落盘路径（appendedEvents 增量 / 全量回退）。
  - MCP 回归 18/18 全绿。
- **KDF 成本可调（G3 · 轨道 G 加密与安全）**：SDK 已有
  `DEFAULT_KDF_ITERATIONS = 100_000` + `LOOMBOX_KDF_ITERATIONS` env var
  覆盖 + `box.json` 记录 iterations，但**内核只校验 `iterations < 1`**——
  无推荐值常量、无过低/过高保护。本次补内核层参数校验：
  - **`default_kdf_iterations()`**：推荐值 100_000（与 Python SDK 一致）。
  - **`min_kdf_iterations()`**：最低安全值 1_000——低于此视为不安全
    （GPU 暴力破解成本不足），拒绝派生。
  - **`max_kdf_iterations()`**：最高上限 10_000_000——防恶意超大值
    DoS（一次性派生成本过高）。
  - **`derive_key_hex` 校验收紧**：`iterations` 必须在
    `[min, max]` 区间，否则 `CryptoFailed`。
  - 向后兼容：现有测试 `iterations=100` 全部升级为 `1000`（min 边界）；
    `iterations=0` 测试保留（仍拒绝）。
  - stateHash 零影响：纯 KDF 参数校验，不改密文格式——K6 golden 回归
    PASS 为证。
  - 测试：新增 4 用例（推荐值/最低值/最高值常量正确、min/max 边界通过、
    低于 min/高于 max/0 拒绝、推荐值派生成功）；内核 568/568 全绿；
    K6 golden 回归 PASS。
- **密钥轮换与多密钥并存（G2 · 轨道 G 加密与安全）**：此前加密模块
  只有单一密钥（`derive_key_hex` → 单 key_hex 用于所有加解密），**无法
  轮换、无法并存多版本**。本次新增 `KeyRing`：
  - **结构**：`keys : Map[Int32, String]`（version → key_hex）+
    `current_version : Int32`（当前版本用于新加密）。
  - **`add_key(version, key_hex)`**：添加版本密钥。空环时首个密钥自动
    设为当前版本。非法 key_hex / 版本冲突 / 版本 < 1 → `CryptoFailed`。
  - **`rotate(new_key_hex)`**：轮换——`current_version + 1` 为新版本，
    旧版本保留（解密历史密文）。
  - **`get_key(version?)`**：`None` → 当前版本；`Some(v)` → 指定版本。
    未知版本 → `None`。
  - **`versions()`**：返回排序版本列表。
  - **key_hex 校验**：64 字符小写 hex（32 字节 = ChaCha20-Poly1305
    密钥长度）。
  - stateHash 零影响：纯密钥管理，不改加密算法/密文格式——K6 golden
    回归 PASS 为证。SDK 后续可在密文头加 `version` 字段，按版本从
    KeyRing 取密钥解密历史密文。
  - 测试：新增 5 用例（add_key + get_key + versions、rotate 旧版本
    保留 + 新版本递增、非法 key_hex 被拒、版本冲突/版本号校验、未知
    版本 None + 空环当前 None）；内核 564/564 全绿；K6 golden 回归 PASS。
- **决策依赖图可视化数据（I10 · 轨道 I 语义扩展）**：`causal_graph()`
  此前仅返回边列表（`Array[CausalEdge]`），缺节点信息、缺环检测、不可
  直接渲染。本次新增 `Box::decision_graph()`：
  - **`GraphNode`**：`id` + `kind`（decision/observation/status）+
    `label`（人类可读：question→choice / tool:status / status=值）。
  - **`DecisionGraph`**：`nodes`（排序）+ `edges`（复用 causal_graph）+
    `cycles`（DFS 环检测结果，每个环是节点 id 序列含首尾）。
  - **环检测**：DFS 三色标记（visited/stack/path），发现回边时截取环。
    写路径已有 `decision_would_cycle` 保护（拒绝即时环），环检测兜底
    合并冲突产生的历史环。
  - **节点推断**：`build_graph_node` 用 `decision_by_id` /
    `observation_by_id` 按 id 反查，fallback "unknown"。
  - stateHash 零影响：纯只读派生——K6 golden 回归 PASS 为证。
  - 测试：新增 4 用例（无环图节点/边/label 正确 + cycles 为空、写路径
    保护下反向依赖被拒 + 图结构正确、空盒图全空、纯只读不改 stateHash）；
    内核 559/559 全绿；K6 golden 回归 PASS。
- **跨盒联邦查询（I8 · 轨道 I 语义扩展）**：`query_across` 此前需调用方
  显式传 `task_ids` 列表——「按条件自动发现相关盒」缺失。本次新增
  `Store::query_across_federated(agent_id, options)`：
  - **自动发现**：从 `list_boxes(include_archived=false)` 取所有 active
    盒，无需调用方枚举。
  - **权限过滤**：逐盒 `can_read(agent_id)` 判定——`permission(agent) ==
    "none"` 的盒被排除（G5 角色/组继承语义生效）。
  - **复用下推**：过滤后的可见盒列表直接喂给既有 `query_across`——
    filter/limit/cursor/range/bool_expr 全部下推到各盒，合并序与显式
    跨盒查询完全一致。
  - **空结果短路**：无可见盒时直接返回 `Ok([])`，不进入合并路径。
  - stateHash 零影响：纯查询路径（只读派生），不进 canonical/stateHash
    ——K6 golden 回归 PASS 为证。
  - 测试：新增 4 用例（自动发现 3 active 盒 + 权限过滤 + 与显式 across
    一致、archived 盒排除 + none 权限盒排除、无可见盒空结果、limit 下推
    生效）；内核 555/555 全绿；K6 golden 回归 PASS。
- **模板/schema 字段类型校验（I7 · 轨道 I 语义扩展）**：`template` /
  `slots` 此前仅作上下文渲染提示（`query.mbt` 按 slot 名过滤展示），**写
  路径完全不校验**——任意 field/value 都能 `set_task`，模板形同虚设。
  本次补入口校验：
  - **`BoxSlot` 新增 `value_type : String?`**（None = 任意值，向后兼容）。
    当前支持两种类型声明：
    - `enum:open,in_progress,blocked,done` → 枚举值集（冒号后逗号分隔）
    - `agent` → 须符合 agent_id 语法（非空、无空白/控制字符、不含 '#'）
  - **`bugfix` 模板 slots 补类型**：`status` = `enum:open,in_progress,
    blocked,done`；`owner` = `agent`；其余 slot（decision/current、
    observation/tool-result）无类型（不限制）。
  - **`Box::set_task` 入口校验**：有 template 时，① field 必须是已声明的
    `kind=field` slot（否则 `SlotViolation`）；② 该 slot 有 `value_type`
    时，value 须匹配类型（否则 `SlotViolation`）。无 template 或 slot 无
    `value_type` → 不限制（旧语义不变）。
  - **新错误变体 `SlotViolation`**（`E_SLOT_VIOLATION`）。
  - 校验是**入口拒写**——非法写入不进事件流、不进 canonical、不改
    stateHash（K6 golden 回归 PASS 为证）。
  - 测试：新增 4 用例（合法枚举/agent 通过 + 非法枚举/非法 agent/未声明
    field 被拒 + 拒写不改 stateHash、无 template 不校验向后兼容、slot
    无类型不限制、连续非法写 stateHash 不变 + 合法写后正常变化）；内核
    551/551 全绿；K6 golden 回归 PASS。
- **布尔组合下推跨盒查询（C7 · 轨道 C 索引与查询）**：`query_across` 此前
  已下推 filter/limit/cursor/range（P1-b/C3），但 C4 的布尔组合
  （`BoolExpr`：And/Or/Not/SearchText/Kind/FieldEq）在跨盒路径**断链**——
  `QueryOptions` 无 `bool_expr` 字段、bridge 不解析 `expr` JSON、Python SDK
  不透传。本次打通全链：
  - **内核**：`QueryOptions` 新增 `bool_expr : BoolExpr?`（默认 None，向后
    兼容）。`Box::query` 在 cursor 解析后、倒排快路径前插入 `bool_expr`
    分支——有值时走 `eval_bool` 集合代数，kind/field/value/range 在布尔
    命中集上后过滤（AND 语义），cursor/limit 同样生效。输出序 = eval_bool
    的 hits_all 序，与普通 query 线性遍历序一致。
  - **Store::query_across**：透传 `bool_expr` 到各盒（各盒独立 eval_bool
    后合并，全局截断与普通过滤一致）。
  - **bridge**：新增 `field_json_opt`（取任意嵌套 JSON 字段）+
    `parse_bool_expr`/`parse_bool_node`（递归解析 `{"op":"and"/"or"/"not"/
    "text"/"kind"/"field"/"all", ...}` AST，非法/缺字段 → None 退化为无
    布尔过滤，不阻断查询）。
  - **Python SDK**：`query_across` 新增 `expr` 参数（嵌套 AST 原样透传）。
  - stateHash 零影响：bool_expr 是纯查询路径（只读派生），不进 canonical
    /stateHash——K6 golden 回归 PASS 为证。
  - 测试：新增 3 用例（query bool_expr 与 eval_bool 逐元素等价 + kind 后
    过滤 + limit 生效 + OR/NOT 语义、query_across 跨盒合并 + 全局 limit
    截断、bool_expr 纯查询不改 stateHash）；内核 547/547 全绿；K6 golden
    回归 PASS。
- **上下文预算智能裁剪（I6 · 轨道 I 语义扩展）**：`ContextPack::trim`
  原 `drop_lowest_priority` 对 facts / observations 两类条目采用 LIFO pop
  （数组末尾删），不区分条目价值。改为按**重要性 / 新鲜度**评分选最低
  删除——
  - **facts 重要性**：`fact_importance(fact) = fact.confidence`（None=0.0）。
    裁剪时选 confidence 最低的 fact 删除，同分时保留数组靠前项（确定性
    稳定）。无 confidence 的 fact 优先被裁。
  - **observations 新鲜度**：`observation_freshness(id)` 从 observation_id
    派生 clock（"o{clock}" 或 "agent#o{clock}"）。裁剪时保留 failed
    observations（诊断价值）优先，在非 failed 候选中选 clock 最低（最旧）
    删除；全是 failed 时裁最旧 failed。
  - 其余类别（policies / artifacts / dependencies / decisions / fields /
    slots / blocked_reasons）保持原 LIFO 策略不变——它们无 confidence /
    clock 字段可量化。
  - stateHash 零影响：trim 是 context 渲染层派生（只读），不改归约态——
    K6 golden 回归 PASS。
  - 测试：新增 6 用例（高 confidence 保留、无 confidence 优先删、failed
    obs 保留、全 failed 裁最旧、stateHash 不变、预算充足不裁）；内核
    544/544 全绿；K6 golden 回归 PASS。
- **行动/计划增强（I5 · 轨道 I 语义扩展）**：在既有 `add_action` / `plan`
  （优先级、依赖、人工确认、超时重试、计划树）之上补三项可观测维度——
  子任务完成度、里程碑、截止时间。三者均走 `SecuritySet` 旁路（与 I2
  `named_refs` 同模式），**不进 canonical、不进 stateHash**——stateHash
  契约零影响（K6 golden 回归 PASS）。
  - 新增 4 个方法：
    - `set_action_completion(action_id, ratio)`：0.0-1.0 完成度（越界报
      `InvalidCompletion`），归约进 `action_completions` 旁路表。
    - `set_action_milestone(action_id, name)`：里程碑名（空报
      `EmptyMilestone`），归约进 `action_milestones` 旁路表。
    - `set_action_due(action_id, iso)`：ISO 8601 截止时间（空报
      `EmptyDueDate`），归约进 `action_due_dates` 旁路表。
    - `plan_completion(plan_id)`：只读派生——该 plan 下所有行动完成度
      均值（`done` 状态按 1.0 计入，未设完成度按 0.0 计入）。
  - `Action` view struct 加 3 个可选字段：`completion : Double?`、
    `milestone : String?`、`due_at : String?`——bridge `action_json`
    同步输出 `completion` / `milestone` / `dueAt` 三字段（None=null）。
  - 校验：仅持久 action 可设旁路属性（derived action 不可）；不存在的
    action_id 报 `ActionNotFound`。
  - 测试：新增 9 用例（completion 往返、边界拒绝、milestone 往返、空
    milestone 拒绝、due 往返、空 due 拒绝、plan_completion 均值、
    stateHash 不变、未知 action 拒绝）；内核 538/538 全绿；K6 golden
    回归 PASS。
- **equivalence_hash 归一化单遍编码（B7 · 轨道 B 性能优化）**：跨 taskId
  语义等价指纹的归一化路径原在 `canonical()` 整串上 `replace_all` 构建
  normalized 串（O(N) 扫描 + 大串分配）→ `utf8_encode` 再两遍迭代——
  三次遍历两次分配。新增 `equivalence_normalized_utf8` 在 code unit 流上
  单遍完成：从左到右非重叠匹配 old（escaped taskId），匹配段直出
  `"<task>"` ASCII 6 字节，其余逐码点 utf8 编码，字节流直接喂
  `sha256_bytes`。ASCII 快路径（免函数调用单字节直写）覆盖 canonical 主体。
  - 等价性锁死：wbtest 9 用例以真实 `replace_all` 路径为基准逐字节对照
    ——字段值恰含 taskId 文本、转义字符 task_id（`%`/`|`/`\r\n`）、
    非 BMP 代理对、运行时孤立代理、单字符 taskId 高频命中、相邻匹配、
    缓存失效重建、空盒。哈希值逐字节不变，stateHash 契约零影响。
  - 量化（`b7_equivalence_probe.py`，10k facts，canonical 缓存命中稳定态）：
    wall 4.21→3.42 ms（−18.8%）；stage 口径 4.333→3.800 ms（−12.3%）。
  - 测试：内核 529/529 全绿；K6 golden 回归 PASS。
- **产物内容寻址存储（I4 · 轨道 I 语义扩展）**：新增便捷入口
  `add_artifact_cas(name, content) -> Result[(Event, String), LoomError]`。
  调用者传入产物正文，内核自动计算 `content_hash = sha256(content)`（hex
  64 字符），并把 `uri` 设为 `cas:<sha256>` 指针——事件流仅存指针，不存
  大文件本体；同一内容的 sha256 相同 → 天然去重。返回 `(event, content_hash)`
  元组，调用者可用 `content_hash` 直接做 blob 寻址（如写入
  `<root>/blobs/<sha256>`）。
  - 复用既有 `ArtifactAdded(id, name, uri, content_hash)` 事件类型与
    归约路径，stateHash 契约零影响。
  - 与手工 `add_artifact(name, uri, content_hash)` 等价——区别仅在内核
    代算 sha256 与 uri 前缀，避免调用者手写错哈希。
  - 测试：新增 4 用例（sha256 指针计算、同内容去重、异内容异哈希、CAS
    归约入盒态）；内核 529/529 全绿；K6 golden 回归 PASS。
- **事实有效期冲突检测（I3 · 轨道 I 语义扩展）**：`FactSet` 已携带
  `valid_from`/`valid_to` 字段，本次新增只读查询 `find_overlapping_facts`
  返回所有时间窗口与给定窗口重叠的事实（跨全盒 subject#predicate）。
  归约期不自动报冲突（保持 stateHash 不变），调用者可在 `put_fact` 前
  据此检测潜在时间区间冲突。重叠判定采用 [from, to] 闭区间字典序比较，
  None 端视为开放；无有效期的事实不参与重叠判定。测试：4 用例（重叠
  命中、不重叠排除、无有效期排除、只读不改 stateHash）；内核 525/525 全绿。
- **命名分支/标签（I2 · 轨道 I 语义扩展）**：在 asOf 之上提供可复用的
  时间点引用。`named_ref` 是同盒内轻量指针（ref_name → event_id），与
  fork（独立 box 副本）语义区分。旁路归约态，不进 canonical/stateHash：
  - 复用 `SecuritySet("ref", name, "", event_id)` 事件归约进 `named_refs`
    旁路表（与 permission/smode/group 等同模式）。
  - 新增 4 个方法：`tag_ref(name, event_id)`、`resolve_ref(name)`、
    `list_refs()`（按名排序）、`snapshot_at_ref(name)`（先解析再 snapshot_at）。
  - 同一 ref 名重复 tag 覆盖（后写覆盖前写）。
  - 测试：新增 4 用例（tag+resolve、list 集合成员、snapshot_at_ref、覆盖）；
    内核 521/521 全绿；stateHash 契约零影响。
- **事件 schema 版本字段（I1 · 轨道 I 语义扩展）**：`Event` 新增
  `schema_version : Int32` 字段（当前恒为 1）。**不进 canonical、不进
  stateHash**——`encode_event` 输出 `clock|author|id|kind` 不含此字段，
  stateHash 契约零影响。版本字段为纯事件元数据，仅 JSONL 导出/导入携带：
  - 导出：`event_json` 追加 `"schemaVersion":N` 字段（紧跟 clock 之后）。
  - 导入：`import_events` 读 `schemaVersion`（可选），旧事件无此字段时
    缺省 = 1，向后兼容。
  - 未来加字段时旧事件按 v1 处理，新事件带新版本号，支持渐进迁移。
  - 测试：新增 3 用例（导出含 schemaVersion、重导 stateHash 不变、旧 JSONL
    缺省=1）；内核 517/517 全绿；cross-target wbtest 锚更新；K6 golden 刷新。
- **跨进程文件锁（H1 · 轨道 H 并发与多进程）**：Python SDK 写盘层原仅进程内
  `threading.Lock`，两进程并发写同一盒 `events.jsonl` 会产生半截行/丢事件。
  新增 `FileStore._task_lock(task)` 上下文管理器：POSIX `fcntl.flock(LOCK_EX)`
  排他锁，锁载体为 `<task_dir>/.loombox.lock`（flock 关联打开的文件描述符，
  进程退出/崩溃自动释放，崩溃安全）。`append_events` / `save_events` /
  `save_snapshot` 全部包锁，避免快照写到一半时另一进程 append 造成快照/事件
  日志不一致窗口。Windows（无 fcntl）退化为无操作（维持单进程独占假设）。
  - 测试：`scripts/h1_cross_process_lock_test.py` 8 进程 × 25 行并发 append，
    断言行数精确 200 / 无半截行（全部可解析 JSON）/ id 唯一 / 锁载体存在，
    挂入 `run_all_tests.sh` 聚合链。
- **属性测试套件（K1 · 轨道 K 测试质量）**：新增
  `loomdb/k1_property_test.mbt`——以确定性伪随机（LCG，与
  sorted_merge_wbtest 同口径）生成多轮形态输入，锁死事件溯源核心不变式，
  而非固定示例。每轮独立种子，失败可复现。
  - P1 合并语义可交换性：`merge_three_way(base, a, b)` 与 `(base, b, a)`
    产出相同事实集（context.facts 排序指纹）。注：stateHash 依赖事件序列
    顺序，合并顺序不同则字节哈希不同——语义不变式落在归约后的事实集上，
    而非字节哈希。
  - P2 fork-then-merge 无新增写入为空操作：合回自源 fork 不改 stateHash。
  - P3 重放等价：随机写序列归约态 == 同序列重放进新盒的 stateHash。
  - P4 合并语义结合性：`(a⨁b)⨁c` 与 `a⨁(b⨁c)` 产出相同事实集。
  - 测试：新增 4 用例（85 轮随机形态）；内核 510/510 全绿，K6 golden 回归
    PASS。
- **崩溃恢复混沌测试接入（K2 · 轨道 K 测试质量）**：既有
  `scripts/crash_recovery_probe.py` 此前为 standalone 探针，现挂入
  `run_all_tests.sh` 聚合链。三场景（kill -9 真实进程崩溃，非模拟落后窗口）：
  ①kill bridge（响应中止）②killpg 写入者进程组（宿主崩溃模拟）③双写者交替
  kill 其一。重开校验契约：events.jsonl 无半行撕裂、盘面行数 ≥ 已确认数
  （已确认永不丢）、两次独立重开 hash 相同（重放确定性）、行数单调不回退。
  - 此前 26 套件链未覆盖此混沌场景；接入后 27 passed。
- **多进程并发压力测试接入（K3 · 轨道 K 测试质量）**：既有
  `scripts/stress_concurrent.py` 此前为 standalone 探针，现挂入
  `run_all_tests.sh` 聚合链。20 独立进程（各自身份）并发写同一加密盒，
  每进程 5 条观测——校验契约：无丢失（失败 0）、事件坐标唯一、20 作者
  全部到齐、全部可解密 + stateHash 稳定、重开 hash 一致。
  - 此前 27 套件链未覆盖此并发压力场景；接入后 28 passed。
- **BoxCache LRU/TTL 行为测试接入（K4 · 轨道 K 测试质量）**：既有
  `scripts/lru_ttl_probe.py` 此前为 standalone 探针，现挂入
  `run_all_tests.sh` 聚合链。env `LOOMBOX_CACHE_CAPACITY=2` /
  `LOOMBOX_CACHE_TTL_MS=300` 下校验：首载 miss → 载入后命中、LRU 容量逐出
  （最久未访问被逐出、访问续约保活）、TTL 租约到期 miss。
  - 此前 28 套件链未覆盖此缓存行为场景；接入后 29 passed。
- **WAL 撕裂恢复测试接入（K5 · 轨道 K 测试质量）**：既有
  `scripts/d2_wal_probe.py` 此前为 standalone 探针，现挂入
  `run_all_tests.sh` 聚合链。校验契约：明文/加密半行盘面重开可用、
  stateHash == 前缀（未撕裂部分）、撕裂后可继续追加写、组合恢复（快照+delta）
  与 events 直载事件数一致。
  - 此前 29 套件链未覆盖此 WAL 撕裂恢复场景；接入后 K 轨六项（K1-K6）全部
    挂入聚合链。
- **确定性 golden 回归（K6 · 轨道 K 测试质量）**：新增
  `scripts/k6_golden_test.py`——固定种子事件序列（put_fact/set_task/
  add_observation/add_decision/add_artifact/set_policy），端到端跑后捕获
  state_hash / export_events_jsonl / timeline / audit 四个可观测产物，与
  `tests/golden/*.expected` 逐字节比对。任何改变归约态/导出格式/事件摘要
  的无意行为都会让 diff 暴露；为后续所有性能/语义改动兜底。
  - stateHash golden 为固定 sha256 值（`dea6…b1a`），连续两次跑幂等一致；
    支持 `--update` 模式在确认行为有意变更时刷新 golden。
  - 挂入 `run_all_tests.sh` 聚合链。
- **base 段完整性校验（G8 · 轨道 G 加密与安全）**：compact 后前缀事件已
  从 events() 归约进 base，`verify_events` 无法逐条哈希（原始事件体不再
  可得）——此前这些 base 段处于校验盲区。新增 `Box::verify_base(expected)`：
  用 stateHash 作 base 段整体完整性证明（`stateHash = sha256(replay(base
  归约态 ++ suffix))`，base 任一行被篡改即漂移）。期望 stateHash 由调用方
  锚定——典型来源 `compact` 返回的 `stateHash`。纯校验函数，**不改任何归约
  态，stateHash 契约零影响**（K6 golden 回归仍 PASS 为证）。
  - 接入 bridge `verify_base` op + Python SDK `LoomBox.verify_base(hash)`。
  - 测试：新增 2 用例（篡改 base 归约态判伪并返回期望/实际哈希、verify_base
    只读不改 stateHash）；内核 494/494 全绿。
- **TTL 自动归档（I9 · 轨道 I 语义与 API）**：新增 `Box::apply_retention()`——
  读盒内 `retention` policy（`set_policy("retention", N, true)`），把最早的
  `(事件数 - N)` 个事件自动 compact 进 base 冷段，仅保留最近 N 个热事件。
  未设 / disabled / value 非法 / ttl >= 事件数时返回 None 不动作。复用既有
  `compact` 的 hash 不变契约——**stateHash 不因此改动**。
  - 接入 bridge `apply_retention` op + Python SDK `LoomBox.apply_retention()`
    （返回 `{archived, kept, stateHash}`）。
  - 测试：新增 3 用例（按 retention 归档最早事件且 stateHash 不变、未设/
    超阈值/非法 value 不动作、disabled policy 不归档）；内核 497/497 全绿。
- **安全审计日志（G6 · 轨道 G 加密与安全）**：新增 `Box::security_audit()`——
  从事件流**派生**安全敏感事件的结构化审计轨迹，筛 SecuritySet
  （permission/visibility/sensitive/smode/seal）与 PolicySet，渲染为 JSON
  数组 `{who, clock, eventId, action, target, detail}`。回答"谁在何时改了
  什么安全设置"，与 `export_audit`（调试解释视图）互补。纯派生视图——**不
  入 canonical、不进 stateHash、不新增事件类型**。
  - 接入 bridge `security_audit` op + Python SDK `LoomBox.security_audit()`
    （返回 list[dict]）。
  - 测试：新增 2 用例（审计轨迹含 permission/visibility/sensitive/policy 四类
    动作且非安全事件被过滤、只读不改 stateHash）；内核 499/499 全绿。
- **乐观并发写前版本向量校验（H2 · 轨道 H 并发多进程）**：新增
  `Box::check_version_conflict(baseline)`——客户端写前快照基线版本向量，
  写时带回；若当前向量对任一 agent 的 clock 已超过基线，说明基线后有别的
  进程抢先写，返回 true（冲突，可能 lost update）。新作者首次写（基线缺失
  的 agent 视为 0）不判冲突。纯只读校验，**不改归约态、不进 canonical**。
  - 接入 bridge：`version_vector` op 读基线 + `apply` op 支持可选
    `expectedVersionVector`（冲突返回 `E_VERSION_CONFLICT`）。
  - Python SDK：`LoomBox.version_vector()` 读基线 + `_apply(ops,
    expected_vector=...)` 写前校验（首批带向量）。
  - 测试：新增 3 用例（基线后抢先写判冲突、新作者首次写不判冲突、只读不
    改 stateHash）；内核 502/502 全绿。
- **权限模型扩展——角色/组/继承（G5 · 轨道 G 加密与安全）**：在现有
  read/write/none 直接权限之上，新增角色与组继承：
  - `set_role(agent, role)`：admin=write，其余角色（如 viewer）=read。
  - `add_to_group(group, agent)` + `set_group_permission(group, access)`：成员
    继承组权限（多组取最高 write > read > none）。
  - 权限解析优先级：直接权限 > 组继承 > 角色默认 > 默认 write。
  - 角色/组表为**旁路归约态**（SecuritySet 的 role/group_member/group_perm
    category），**不进 canonical、不进 stateHash**（区别于直接 permissions
    进 canonical——权限是本地策略，非数据）。
  - 测试：新增 2 用例（角色/组继承与优先级、角色/组不改 stateHash）；
    内核 504/504 全绿。
- **订阅与变更通知（H5 · 轨道 H 并发多进程）**：SDK 层新增
  `LoomBox.subscribe(callback, interval=1.0)`——后台 daemon 线程以 interval
  秒轮询本盒 stateHash，一旦检测到变化（别的进程/作者写入），立即回调
  `callback(task_id, new_state_hash)`。返回 `Subscription` 句柄，调
  `.stop()` 停止。bridge 抖动/回调异常均不中断订阅（静默下轮重试）。
  纯 SDK 层实现（基于 state_hash 轮询 + 变化检测），**不改内核/bridge，零
  stateHash 影响**。
  - 挂入 `run_all_tests.sh` 聚合链。
  - 测试：新增端到端探针（检测到变化触发回调、stop 停止、回调异常不中断
    订阅）；全量 26 passed。
- **只读副本（H4 · 轨道 H 并发多进程）**：新增盒级只读标志
  `Box::set_read_only(flag)` / `Box::is_read_only()`——`can_write` 检查点
  优先判定只读标志，true 时所有用户写路径（put_fact/set_task/retract/fork/
  set_permission 等 16 处）返回 PermissionDenied。只读标志为旁路归约态，
  **不进 canonical、不进 stateHash**（纯本地策略，与 permissions 同生命周期）。
  - 内部再同步路径（apply_events_incremental / merge_events / apply_one_event）
    不经 can_write，副本可被运维者从源端重放同步——用户写被拒，运维重放不受
    影响。新增错误码 `E_READ_ONLY_REPLICA`。
  - 测试：新增 4 用例（写路径全拒、清标志恢复可写、不改 stateHash、增量再同步
    接收源端新事件）；内核 514/514 全绿，K6 golden 回归 PASS。
- **多写者合并式写入（H3 · 轨道 H 并发多进程）**：新增
  `Store::merge_writer_branches(main_id, branch_ids)`——多写者不直接写主盒，
  各写自己的 fork 分支盒，写完统一把分支合并回主盒。方法依次把
  branch_ids 中每个分支 `merge_into_box` 进 main（Box 引用类型就地合并），
  聚合各方 MergeReport（added/duplicates）；分支不存在或合并失败（如模板
  不匹配）均跳过不中断后续分支，主盒自身在列表中亦跳过。返回聚合报告
  （总新增事件数、总重复数、合并后 stateHash）。
  - 合并产物**直接进 canonical/stateHash**（复用现有 merge_into_box 语义），
    与单写路径逐字节一致。
  - 测试：新增 2 用例（多写者两分支合并主盒含两方事件、缺失分支跳过且
    主盒不存在返回 E_TASK_NOT_FOUND）；内核 506/506 全绿，K6 golden 回归
    PASS。

### Added

- **传输压缩（F5 · 轨道 F 资源治理，协议 gzip 模式）**：bridge 响应
  大文本字段（events/appendedEvents/snapshot/audit）压缩传输——内核
  纯 MoonBit 实现 deflate 固定哈夫曼（RFC 1951 §3.2.6 表 + length/
  dist 静态表）+ LZ77 滑窗贪心匹配（哈希链深度 64，覆盖区间全登记）
  + adler32（NMAX 批取模）+ zlib 容器（RFC 1950），复用 crypto 层
  base64；**解压由宿主标准库承担**（方案 B：响应方向 only，Python
  zlib/Node zlib/Go compress 全内置）——内核零 inflate 依赖。
  协商机制：请求声明 `"enc":"gzip"`（对齐 protocolVersion 能力探测
  降级模式，旧 bridge 忽略未知字段自动降级）→ 压缩字段值带 `"GZ:"`
  自描述前缀（base64(zlib(utf8 原文))），worth 阈值（≥1024 字节且
  base64 后更短）内小字段自动回退原文；无协商 → 原样 JSON（旧客户端
  零改动）。实测压缩率：200 事件盒 export 响应 96185 → 11011 字节
  （**降至 11%**，键名重复度高的 JSONL 是 gzip 最优场景）。SDK 侧
  Python 先行（请求 enc 声明 + `_update_cache_state` 单点解压覆盖
  persistent/respawn/one-shot 三路径），JS/Go 登记残余。测试
  `scripts/f5_transfer_test.py` 8 断言挂聚合链（23→24 套件）；
  内核 wbtest 锚 adler32 向量（Wikipedia 0x11E60398）/zlib 容器结构/
  压缩比。命名避让：仓库 P0-d 已占「协议 v4」（组合段），本条目为
  gzip 传输模式（enc 协商），非协议版本号递进。
- **孤儿进程治理加固（F4 · 轨道 F 资源治理）**：bridge EOF 自杀窗口
  env 化（`LOOMBOX_BRIDGE_EOF_MAX`，默认 60 ≈ 60s，非法/负值 clamp 至
  1）——探针/CI 设小值即可加速验证「宿主死亡 → bridge 自杀」，孤儿
  回收从不可观测变为可断言。探针 `scripts/f4_orphan_test.py` 4 断言
  （孤儿自杀 EOF_MAX=2 约 2s 退出 / exit 行优雅回收零孤儿 / 宿主存活
  超窗口不误杀 / 无 env 默认 60 回退）挂聚合链（22→23 套件）；顺手
  修正裸调防挂分支的不可达死代码（`!served && eof_count>=5` 永不生效
  ——`slept_forever` 分支 2 次 EOF 先触发）并诚实化注释。实测发现
  moonrun/wasm 平台限制：「从未有数据的关闭管道」read_until 不返回
  None（写入过数据后关闭正常返回 EOF）——裸调防挂分支在 wasm 平台
  不生效，宿主侧防线（SDK close() 发 exit 行 + idle timer 30s + JS/
  MCP 同款）覆盖主动回收路径，残余登记。「异常退出可自动恢复」验收
  由既有 crash_recovery_probe.py 覆盖（kill → respawn → 状态一致）。
- **外部写入感知指纹（F3 · 轨道 F 资源治理）**：Python SDK 外部写检测
  由纯 `st_mtime` 升级为 `(st_ino, st_size, st_mtime_ns)` 三元组指纹
  （`_disk_fingerprint()` 统一入口，8 处检测/记录点收敛）——纯 mtime
  的同秒盲区（mtime 粒度受限 FS 上追加不触发检测）由 size 变化捕捉、
  原地等长覆盖由 mtime_ns 纳秒精度捕捉、tmp+rename 替换盘面（D6 原子
  写路径）由 ino 捕捉；两条检测通道（events() 字符串缓存复用 + P2-14
  bridge cache-hit 冻结防线）共用。MCP server 磁盘指纹同步加 ino
  （size+mtimeMs → ino+size+mtimeMs）。测试 `scripts/f3_freshness_test.py`
  7 断言（同秒追加 mtime 重置 / tmp+rename 仅 ino 变 / 原地等长覆盖 /
  P2-14 两进程防线无脏行 / 负例复用零读盘）挂聚合链（21→22 套件）；
  utime 重置为写前值确定性模拟粒度受限 FS（不依赖本机 ext4 纳秒粒度）。
  残余登记：JS SDK（bindings/loomdb-sdk.mjs，PersistentBridge）尚无
  外部写检测（按响应 cacheHit 判定，缺盘面指纹通道），后续补齐。
- **Store LRU 淘汰（F2 · 轨道 F 资源治理）**：内核 `Store.boxes` 由无界
  Map 收敛为容量上限（默认 64，对齐 F1 BoxCache 策略）——统一读入口
  `touch_and_get`（命中续约逻辑时钟，散布 13 个模块的 `boxes.get` 收敛
  至此；contains/has_box 判断类不续约）；创建/fork/import 计入创建序
  （touch_new），写点触发 `evict_lru`（按 touched 最小逐出，boxes/
  statuses/touched 全移除——内存索引语义，get None 可判别，重新
  create/import 允许）；宿主显式 `set_capacity`（<1 忽略，调整后立即
  淘汰）。测试 `f2_store_lru_test.mbt` 5 用例（创建序淘汰/访问续约/
  set_capacity 即时淘汰/fork 参与淘汰/默认容量对齐 F1）；教训：测试
  预断言不得走 `store.box()`（读副作用 touch 续约会污染 LRU 序——
  存在性检查用 `has_box`）。内核 480 全绿。
- **分布式同步 Phase 0 交付（P3 · sync-git）**：CLI `sync-export`/
  `sync-import` 子命令（platform/cli/loombox.py，Python 层 ~120 行，
  内核/bridge 零改动）——bundle=LOOMSYNC1 头（task/fromMachine/双锚）
  + events JSONL（export_events_jsonl 权威视图）；导入走 data 通道
  （bundle events 全量→bridge load_box 幂等合并，ops=[]，无 appended——
  导入后拉权威视图覆盖本地盘面闭环）；新机器首导入自动建盒。五步
  金标准探针 scripts/sync_git_probe.sh（A 写→导出→B 导入→B 写→导出→
  A 导入→事件数/stateHash/幂等）挂聚合链（14→15 套件）。§6-1 tie
  风险已实证解除（79f6b24）——Phase 0 实现即「§7.1 设计直接执行」。
- **分布式同步 Phase 1 交付（P3 · 静态 Hub）**：CLI `sync-push`/`sync-pull`
  子命令（Hub 目录=对象存储模拟，{hub}/{task}.bundle.jsonl 最新覆盖——
  Hub 无状态信箱语义）。薄封装 sync-export/import（argparse Namespace
  复制复用），收敛语义复用 merge_events id 去重幂等+compare_event 全序
  确定性（§6-1 实证）。探针 scripts/sync_hub_probe.sh 三目录 push/pull
  交替收敛 9 断言（含多轮收敛与金标准 hash 一致）挂聚合链（15→16 套件）。
- **Web DevTools 可视化（P3）**：`platform/devtools/`——Node 本地服务（默认
  127.0.0.1:7777，LOOMBOX_DEVTOOLS_PORT 可调）+ 单文件前端页（原生 JS 无框
  架依赖）。只读观察镜四视图：盒列表 / context 概览（status/facts/观测/决策/
  产物/slots+fields 卡片）/ timeline 时间线（5s 自动刷新）/ why 字段解释回溯
  （M2）。数据读取复用 MCP server 的 dataContent/双锚/组合段实现（export 导
  出，不新增第四处落后检测同步点）；外部写感知指纹语义一致。探针
  scripts/devtools_probe.mjs 11 断言（含 health/causal）挂聚合链（10→11 套件），套件排 p0 之后
  （server 被杀时其 bridge 短暂孤儿，避免冷启动采样虚高）。
- **Shell SDK（P3 · 更多 SDK 首交付）**：`platform/sdk/shell/loombox.sh`
  （POSIX sh，~215 行）——bridge JSON RPC 的 one-shot 协议 v2 封装（data 走
  stdin 段、appendedEvents 追加写盘 O(增量)、盘面状态定死 data 有无），命令
  create/list/context/timeline/health/set/fact。两个 JSON 处理教训：sed 反
  转义对嵌套转义必然错乱、`[^"]*` 提取在 `\"` 处截断——appendedEvents 追加
  写统一 python3 json.loads 解析整行响应。探针 11 断言（含 Python SDK 跨
  SDK 互读）挂聚合链（11→12 套件）。Rust/Go SDK 登记工具链宿主残余
  （本机无 go/rustc，无法编译验证）。
- **VS Code 侧边栏插件骨架（P3）**：`vscode-extension/`——活动栏「LoomDB
  记忆盒」TreeView + ContextPack/事件流查看命令（只读观察镜）。语法级验证
  （node --check + package.json JSON + stub vscode 读盘逻辑单测）；运行时
  验证（F5/Run Extension）与 vsce 打包须 VS Code 宿主，登记残余。
- **分布式同步 Phase 2 交付（P3 · 轻服务 Hub）**：`platform/sync-hub/server.mjs`
  （Node HTTP server ~160 行，无状态信箱零归约零裁决）——GET/PUT
  `{task}.bundle.jsonl`、token 鉴权（LOOMBOX_SYNC_TOKEN Bearer）、双锚
  增量切片（GET ?since={clock}:{count}，锚不符全量兜底）、任务名白名单
  防路径穿越、healthz。CLI sync-push/pull 的 --hub 支持 http(s):// URL
  （urllib 传输；本地目录形态不变）。探针 scripts/sync_hub_http_probe.sh
  9 断言（token 401/URL push-pull 收敛/金标准 hash/切片 11→6 行）挂
  聚合链（16→17 套件）。修复记录：URL 路径后缀剥离还原 task（const→
  let）、PUT body 须 LOOMSYNC1 头（CLI export_events_jsonl 裸行校验拒）、
  CLI 头构造紧凑分隔符、URL push 盒不存在自动建盒。
- **Go SDK（P3 · 更多 SDK）**：`platform/sdk/go/`（~300 行标准库零依赖）——
  one-shot 协议 v2（data=events 全量权威视图、appendedEvents 追加写盘）、
  LoomBox 全命令面（Create/Open/List/Set/Fact/Observe/Context/Timeline/
  Health/StateHash）。教训：one-shot argv 模式必须 argv=request+stdin=段
  （无 argv 纯 stdin 会走 bridge 主循环把 data 首行当 request——E_INVALID_JSON
  +59s 卡死）；LoomBox 持 Bridge 字段防包目录 cwd 定位失效。探针 8 断言挂
  聚合链（11→13 套件）。
- **Rust SDK（P3 · 更多 SDK）**：`platform/sdk/rust/`（lib.rs ~230 行 +
  serde_json 唯一依赖）——对齐 Go SDK 全命令面。Rust 专属坑：box 是保留
  关键字（变量名 task_box）、e.path() 已是 &Path 无需再包（E0308）。探针
  9 断言含跨 SDK 互读（Python SDK 写→Rust SDK context 读回）挂聚合链
  （13→14 套件）。工具链装配：pytest 9.2.0/Go 1.27.5/Rust 1.100.1
  （~/.local+~/.cargo 免 root、Go sha256 供应链校验、rsproxy 镜像）、
  PATH 持久化 ~/.bashrc。
- **分布式跨机器同步设计文档 v0.1（P3 · 先设计后决策）**：
  `docs/distributed-sync-design.md`——拓扑（Hub-Spoke/Git-as-transport）、
  bundle 协议（复用 events.jsonl 同构+双锚）、传输层对比、分阶段路线
  （Phase 0-3）、§6 六项开放问题留产品决策（首要是同 Lamport tie 跨机器
  确定性：tie 保留先合并者与 stateHash 收敛判定的冲突）。零实现。

### Fixed

- **merge 增量路径资格判定错位（timeline 失序根因）**：`Box::merge_events` 的
  B2 后缀资格判定 `merge_suffix_eligible(self.events, incoming)` 在 push
  之后才求值——新事件 id 已并入 `self.events`，去重跳过把全部 incoming 判为
  重复 → `mn=None` → 恒真，重叠时钟合并（fork 后双方各自写同号事件）经
  bridge `merge` op（`merge_into_box` 原地路径）误走增量路径，向
  `event_index_cache` 有序数组尾部乱序 push，merge 后 timeline 按作者分块
  而非 Lamport 序（copy 路径因 `deep` 标志幸免）。资格判定提到 push 前求值，
  fork 交错形态回退全量 rebuild（与 b2 wbtest 既定语义一致，幂等/delta 常态
  性能不变）。验证：fork 合并后 clocks `[1..8,6,7,8]`→`[1,2,3,4,5,6,6,7,7,8,8]`。
- **Python SDK/CLI create 不校验 agentId**：`FileStore.create` 直写 box.json
  绕过内核 `valid_agent_id`，`loombox create --agent "bad agent!"` 可建出事件
  写入全被拒（E_INVALID_AGENT_ID）的不可用垃圾盒。SDK 补同规则校验
  （非空白、无 <=0x20/0x7F/#、与 box.mbt 对齐），CLI/fork/batch 入口统一生效。
- **multi_agent_demo.py 假绿**：`ok()` 只打印不计数，`main()` 无条件输出
  「全部通过」并 return 0——聚合链 PASS 掩盖了 timeline 失序缺陷。补失败
  计数，任一断言失败即 exit 1。
- **tie_determinism_test 调试 println 残留**：`println("compare(...)")` 污染
  测试输出——清除并把占位 `assert_true(true)` 替换为实质断言（两 merge 方向
  终态 status 一致且为 blocked）。
- **p0_acceptance 误导标签**：冷启动仅耗时未达（如 102ms<100ms 阈值）时误报
  「hash 漂移」——拆分条件，hash 真漂移与耗时未达分别提示。
- **CLI 缺 sensitive 命令**：脱敏标记仅 SDK `sensitive()` 可达，CLI 无入口。
  新增 `loombox sensitive <task> <field> [--off]`（context/timeline 即时
  `***`，batch 复用主 parser 自动支持）。

- **restore 回归根因**（P2 收尾）：`Box::apply_delta_events` 只 push 不推进分配
  时钟——组合 data reload 后 bridge 端 box.clock 停在快照头，后续写入与已有
  事件撞 clock 撞 id（SDK 忠实追加 → 盘面/快照毒化 → 同步态直载
  E_IMPORT_FAILED、restore 丢事件）。对齐 apply_events_incremental/merge_events
  语义（wbtest 锁死）。
- **encryptBox 加密快照毒化**：FileStore.save_snapshot 误用 `self.store`
  （AttributeError）；容器头 clock 传行数且缺 count——P1 计数锚在加密盒失效
  （同步态直载旧快照丢尾部事件）。容器头补 count 字段（core/bridge/SDK 三层
  对齐），存量容器按 clock 对照兜底。
- **moonc 20261207 stdio 行为适配**：新版 @io.TextReader.read_until 单行 ~4KB
  上限（超限进程崩溃）——bridge 改字节级 LineBuf 读行（无单行限制）；
  SDK 持久→one-shot 降级时重算 payload data（防空盒应答致事件 id 重分配撞车）；
  apply 分片 100→50 ops/批（request/响应落在实测安全区）。
- **upsert_search_hit 遗留调试 println 清除**：search_index 缓存构建后每次
  apply 的增量维护向协议流输出非 JSON 行，SDK 解析 bad json 误判进程死亡
  降级 one-shot 空盒毒化（JS 大事件 timeline=0 的同源根因）。
- **P0-e 索引注入延迟化（双端）**：open/构造时立即注入强制 bridge spawn+
  import_box 全量快照（10k 盒 ~60ms），而冷启动路径（state_hash）不消费
  倒排——注入挪到首个消费倒排的读查询前，10k 冷启动 164→79ms 恢复 <100ms
  达标（P0 基线 104ms），context 注入后 2ms 收益保留。
- **孤儿 bridge 进程治理（三层）**：Python Bridge 30s idle timer（对齐
  JS/MCP）+ atexit 兜底（__del__ 在 CPython 退出序列不可靠）；bridge 侧
  served_any 后 EOF 累计 60 次（≈60-70s）自杀——宿主任何死法兜底。实测
  宿主 kill -9 后 75s 孤儿清零，聚合链后残 15 → 65s 清零。
- **JS SDK 协议升级 v4**：当初回退 v3 的大事件回归（appendedEvents 空与
  事件 id 停 #1）真凶已定位并修复（调试 println 协议流污染 + 降级空盒
  毒化）——v3/v4 大事件对照探针一致（30×5KB：timeline 30、context 30
  facts、hash 一致、persistent 稳定），恢复 v4 节流/组合/merge 增量契约。
- **JS v4 组合段拼接（对齐 Python）**：snapshotAnchor 双锚（明文快照
  clock|+count| 行、加密容器头 JSON clock/count，存量无 count 字段退化
  clock 对照）+ eventsLineCount + _data() 落后窗口组合段（快照文本+
  delta JSONL，bridge 按行首切分）——10k 盒落后窗口 reload 传输 3159→
  1162KB（−63%），reload hash/timeline/context 全一致；加密盒容器不可
  拼接仍回退 events 全量。
- **MCP dataPath 对齐 SDK 双锚+组合段**（三处同步点收口）：snapshotAnchorOf
  双锚 + eventsLineCountOf + dataContent（同步态快照原文/落后组合段/
  events 全量三分支），readDataForRequest 改用 dataContent——MCP 补上
  P1 计数锚（此前纯 clock 对照存在同 clock 并发盲区）并拿到组合段传输
  收益；指纹检测路径（dataPath）不变，外部写感知语义不变。

### Added

- **P0 存储与索引底座**（fea88a0…5932545，三指标验收 ALL PASS）：
  - rebuild 快速路径（append/增量 apply 维护 replayed_count，免退化全量排序）
  - sorted_events 尾部乱序段归并（merge 后免全量排序，幂等 merge 10k 168→100ms）
  - 快照时钟头（LOOMDB1 clock| 行 + 加密容器 JSON 头 clock 字段）+ SDK 落后回退
  - 协议 v4：组合 data（snapshot+delta，免全量 JSONL 解析）、merge 增量响应
    （appendedEvents 取代全量导出）、snapshot 节流（lastSnapshotClock 阈值，
    写放大 −80%）、SDK export_events_jsonl 权威视图
  - search_index 持久化（dump/load op + clock/count 锚 + box.index 容器加密，
    注入后 context 2-4ms 免惰性重建）
  - 验收：10k 冷启动 67ms <100ms、断电窗口重开一致、20 进程并发压力 PASS
    （scripts/p0_acceptance.py、scripts/stress_concurrent.py 挂聚合链）
- **P1 查询与同步**（e1ec311/5c358f9/e74403f，三验收全过）：
  - 倒排索引检索（P1-a）：search/query 走 3-gram+kind/field 倒排路径，与
    全量扫描逐元素一致的等价性属性测试锁死（随机 30 轮三查询形态）
  - 冲突可观测（P1-c）：merge 响应 conflictsCount+冲突明细（同键不同值/
    同 id 不同内容），SDK/MCP 透出
  - query_across 下推+桥接（P1-e/b）：filter/limit/cursor 下推到各盒各自
    top-limit、合并层 top-k；cursor 编码约定「position:taskId」客户端自拼
- **P2 运行时**（3fa78aa，验收脚本挂聚合链）：
  - BoxCache LRU+容量上限+TTL 租约（LOOMBOX_CACHE_CAPACITY/TTL_MS 可调，
    多盒长驻不再无界泄漏）；get_or_load 惰性逐出+访问续约，响应 cacheHit
    透出（三端 SDK 按命中判定标记，逐出后自动回退全量传输）
  - P2-2 定论不做：MoonBit async=单线程协程，CPU 密集 replay 无真并行；
    P2-3 PBKDF2 100k=266ms 平衡点（LOOMBOX_KDF_ITERATIONS 可调）

### Fixed

- P0 验收暴露的真缺陷：SDK appendEvents 与 saveSnapshot 之间崩溃窗口重开丢
  delta（落后回退修复）；encryptBox 容器 clock=0 致加密态重开直载陈旧快照
  （双端补传 clock）；MCP dataPath 无落后检测（对齐 SDK）；load_box_for_merge
  不支持 v4 组合段（otherData 落后窗口 E_IMPORT_FAILED）
- **P1 计数锚修复**（0c669d2）：clock 数值无法区分「同 clock 不同 author」
  并发事件（executor#2 与 planner#2 同 clock 快照直载丢事件）——export_text
  新增 count| 事件计数第二锚（双锚契约：行数+时钟严格单调）、SDK/MCP 双端
  对齐、bridge load_box 组合 delta 契约修正+公开 apply_delta_events 桥接
- MCP eventsTailClockOf 尾窗 8KB→64KB（74dbf9f）：大事件行 >10KB 落 object
  值内部致时钟提取 None——对齐双端 P1 教训

## [0.4.0] - 2026-12-09

### Added

- **存储加密 `encryptBox`**：本地落盘加密，core 一条纯 MoonBit ChaCha20-Poly1305 实现（RFC 8439 向量全过，经 Python cryptography 交叉验证），零第三方依赖、覆盖 Native / Wasm / JS / 浏览器四平台
  - KDF：PBKDF2-HMAC-SHA256（默认 100k 迭代，`LOOMBOX_KDF_ITERATIONS` 可调）；passphrase → key 派生，key 永不落盘，salt 明文存 `box.json`
  - 密文格式：`events.jsonl` 行级 AEAD（每行独立 nonce，保留协议 v2 O(增量) 追加路径）；`box.snapshot` / `checkpoint.*` 整文件容器加密（`LOOMBOX-ENC1` 头）；`box.json` 保留明文（`list` 不受影响）
  - AAD 绑定 `{taskId}:{文件类型}`，防密文跨盒/跨文件移植；`stateHash` 契约不变（密文落盘、明文哈希）
  - API：bridge 新增 `derive_key` / `encrypt_text` / `decrypt_text` / `encrypt_lines` / `decrypt_lines` 五个工具 op（不触碰 BoxCache）；CLI `create --encrypt` / `encrypt-box` / `decrypt-box`；Python SDK `encrypt=True` / `encrypt_box()` / `decrypt_box()`；JS SDK `encryptBox()` / `decryptBox()`（fork 自动继承加密并换新 salt）
  - 错误码：`E_CRYPTO_FAILED`（错 key/篡改）、`E_KEY_REQUIRED`（加密盒未提供 key）；转换用临时文件 + 原子替换，中途崩溃不破坏原数据
  - 测试：core 16 个新测试（RFC 8439/4231/7914 向量 + roundtrip/篡改/错 key/AAD/边界，350→366）；JS 3 个加密用例（26→29）；`scripts/encrypt_box_test.py` 六场景端到端，挂入 `run_all_tests.sh`（六套平台链）；Python/JS 跨 SDK 同一加密盒互操作实测通过

### Fixed

- Python/JS SDK `_update_cache_state` 在 one-shot 模式误标 bridge 缓存：后续调用省略 data，而 one-shot 每次新进程无 BoxCache，bridge 用空盒覆盖真实状态（stateHash 全零/丢事件）——此前验证链全部跑 persistent 模式未暴露，加密测试以 `LOOMBOX_BRIDGE_PERSISTENT=0` 首次触发

## [0.3.0] - 2026-12-08

### Added

- **协议 v3：预解析快照缓存**——声明 `protocolVersion: 3` 的客户端，每次 `apply` 响应总是携带完整 LOOMDB1 快照；SDK 保存后，后续 cache miss / reload 传快照走 `import_box` 直接反序列化状态，跳过 events JSONL 解析与 rebuild。2000 事件实测 import **1.55×**（32.02→20.70ms 交错采样）、传输量 **−75%**（644KB→158KB），快照与事件 JSONL stateHash 等价性校验通过。v2 及以下客户端不受影响
- **JS SDK 常驻 bridge 化**（23da342）：Bridge 移植 MCP PersistentBridge 语义（队列串行、BoxCache 命中省略 data、仅桥接级故障降级 one-shot、动态 ref/unref、空闲 30s 自动回收防孤儿）。A/B 实测 set **2.1×**（3.97→1.89ms）、context **16.5×**（3.40→0.21ms）；SDK 空闲回收兜底 bridge 对 stdin EOF 不退出的平台限制（EOF 计数方案实测不可行，read_until 阻塞不返回 None）

### Changed

- **JS SDK API 异步化（破坏性）**：node 无阻塞 IPC，无法像 Python 一样以同步 API 驱动常驻 bridge——`LoomBox` 全部方法改为 async，调用方须 `await`（0.3.0 语义下统一升级）
- SDK 常驻为单进程独占假设（对齐 Python SDK）：外部进程改写 `events.jsonl` 后须重开实例或置 `LOOMBOX_BRIDGE_PERSISTENT=0`

## [0.2.0] - 2026-12-08

### Added

- **协议 v2**：`apply` 增量响应 `appendedEvents`（能力探测双向兼容，旧 bridge 回退全量），根治写路径全量覆盖写盘的 O(N²)（6006b11）
- **轻量 `state_hash` op**：bridge 命中缓存后 O(1)，求哈希不再导出整份 events/snapshot（238028a）
- **CLI `batch` 子命令**：一个进程内顺序执行多条子命令，复用同一常驻 bridge；20 条写操作 1319ms → 74ms（17.9×），与逐条执行 stateHash 等价（1c375cb）
- **JS SDK 接入协议 v2 + stdin 段传输**：`data`/`otherData` 不再嵌 argv（解除 data 侧 E2BIG），`apply` 增量追加写盘，旧协议自动降级全量覆盖（b1f077f）；`stateHash()` 改走轻量 `state_hash` op（4caf4fc）
- **MCP Server 直连常驻 bridge**：工具调用中位数 70.26ms → 0.66ms（107×），含 BoxCache、外部写感知（磁盘指纹）、崩溃自动恢复；落盘职责对照 Python SDK 语义（0ed9c6e）
- **测试体系**：MCP 协议级回归 18 用例——握手/工具枚举/全流程读写/错误路径/崩溃恢复（2aac5f4）；JS 侧运行时回归 25 用例——wasm ABI（`dist/loomdb.wasm` selftest）、JS SDK（含与 Python CLI 的 stateHash 跨实现等价性）、IndexedDB 存储层（fake-indexeddb）（2fbd9f3）；平台层五套验证链（smoke / multi_agent / two_agent / MCP / JS）

### Fixed

- `escape_field` / `json_escape` 无转义快速路径，fact 事件快路径前缀与 `valid_event` 校验修正（0781623、1d7983e、434fe08、e2734af）
- `apply`/`merge` 省略 snapshot 时同时排除 template，避免恢复丢 template（4832653）
- JS SDK `saveSnapshot` 无快照时删除陈旧 `box.snapshot`，对齐 Python `save_snapshot(None)` 语义，防止 `_data()` 误用过期快照（ad5a234）
- `why` 从目标字段构建因果子图，不再罗列全部决策与观测（addebdc）

### Performance

- 导出 / 渲染 / JSONL 字符串批量拼接，消除 O(n²)（3c69b0b、232c4cb、aaca334）
- 碰撞消解与动作查询改 origin/display 辅助索引（198ed0a、b407825）
- bridge 缓存命中省略请求 data 传输（1eaf578）；`otherData` 改走独立 stdin 段（e46f18d）；merge 无 compact 基座省略 snapshot 响应（ed47f96）；merge other 侧 lazy import 与 `split_tokens` 省中间数组（11d9b05）；rebuild 写回有序事件（ab249e9）；rebuild 惰性计算 state_hash（2a53e87）

### Changed

- **merge 无 compact 基座时省略 snapshot 响应**：破坏性响应契约，bridge 与 SDK 须同版本；有 base（compact 后）仍照常返回（ed47f96、91cdc07）

### Reverted

- 事件 JSONL fact 无转义快路径整体回退：真实 verbose 格式收益仅 ~6-9%，易错解析器性价比不足（0781623 → e39cf0b）

## [0.1.0] - 2026-11-30

### Added

- 事件溯源多 Agent 记忆内核（MoonBit）：五类记忆（事实 / 状态 / 决策 / 观测 / 产物）、Lamport 时钟、CRDT 三路合并、确定性 `stateHash = sha256(replay(events))`
- 一份源码编译 Native / Wasm / Wasm-GC / JS 四端；native bridge（JSON 行协议 + BoxCache）
- Python SDK（常驻 bridge + 事件缓存 + 快照优先加载）、CLI（loombox.py）、MCP Server、JS SDK + IndexedDB 存储适配层
- 完整快照 / 增量 checkpoint、字段级脱敏、agent 权限、完整性校验与期望哈希验证
