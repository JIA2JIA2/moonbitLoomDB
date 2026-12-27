# LoomDB 文档站

> 当前版本 **0.4.0** · 事件溯源 + CRDT 合并 + 向量搜索 · MoonBit 实现

---

## 快速开始

| 资源 | 说明 |
|---|---|
| [README](../README.md) | 项目概述、架构图、快速上手 |
| [一键演示](../scripts/demo.sh) | `bash scripts/demo.sh` — 自动跑多 Agent 协作 + 加密演示 |
| [CHANGELOG](../CHANGELOG.md) | 版本历史与新增功能（按轨道分类） |

---

## 核心文档

### 设计与需求
| 文档 | 说明 |
|---|---|
| [requirements-v1.7.md](requirements-v1.7.md) | 产品需求规格（v1.7） |
| [distributed-sync-design.md](distributed-sync-design.md) | 分布式同步设计（Phase 0–3） |

### API 参考
| 文档 | 说明 |
|---|---|
| [Python SDK](../platform/sdk/python/loomdb.py) | `LoomBox` 类：创建盒、事实/观测/决策写入、查询、合并、加密 |
| [MCP Server](../platform/mcp/server.mjs) | 13 个 MCP 工具：context/next/why/check/list/retract×4/clear_field/search/merge/audit/subscribe |
| [bridge API](../cmd/bridge/main.mbt) | MoonBit bridge：全部 op 定义（search/merge/audit/subscribe/state_hash 等） |

---

## 轨道总览

| 轨道 | 状态 | 说明 |
|---|---|---|
| **A** 工程基线 | ✅ 完成 | 多目标构建（native/wasm/wasm-gc/js）、CI、测试框架 |
| **B** 状态哈希 | ✅ 完成 | stateHash 字节契约、K6 golden 回归 |
| **C** 索引与查询 | ✅ 完成 | 倒排索引、向量 IVF、布尔组合、跨盒下推 |
| **D** 存储 | ✅ 完成 | WAL、冷热分层、group commit、原子替换 |
| **E** 合并同步 | ✅ 完成 | 三方合并、版本向量、冲突策略、dry-run |
| **F** 运行时 | ⚠️ 部分 | BoxCache LRU/TTL ✅；并行 replay / wasm 体积优化待做 |
| **G** 加密安全 | ⚠️ 部分 | HMAC、角色/组、审计、KDF 可调 ✅；Argon2id 待做 |
| **H** 并发 | ✅ 完成 | 多写者合并、乐观并发、只读副本、订阅通知 |
| **I** 语义扩展 | ✅ 完成 | Schema 版本、命名引用、模板校验、联邦查询、决策图 |
| **J** 平台生态 | ⚠️ 部分 | MCP 工具集、OPFS、Git 集成、CI 检查 ✅ |
| **K** 测试质量 | ✅ 完成 | 属性测试、混沌测试、并发压测、golden 回归 |

---

## 脚本与工具

| 脚本 | 说明 |
|---|---|
| [run_all_tests.sh](../scripts/run_all_tests.sh) | 全量回归（单元 + 集成 + 性能） |
| [k6_golden_test.py](../scripts/k6_golden_test.py) | K6 golden stateHash 回归 |
| [ci_checks.py](../scripts/ci_checks.py) | CI 检查（完整性/悬空引用/加密状态） |
| [loombox-git-diff.sh](../platform/git/loombox-git-diff.sh) | 按事件 id 对齐 diff |
| [loombox-git-merge.sh](../platform/git/loombox-git-merge.sh) | git merge driver（三方合并） |

---

## 加密与安全

- **加密**：ChaCha20-Poly1305（AEAD）+ PBKDF2-HMAC-SHA256（100k iterations）
- **HMAC**：事件内容 MAC，防篡改
- **权限**：角色/组/继承模型（G5），读写分离
- **密钥轮换**：KeyRing 多版本并存（G2）
- **审计日志**：全操作审计轨迹（G6）
