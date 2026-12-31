#!/usr/bin/env sh
set -u
# 全量回归聚合：一条命令跑完所有验证链（MoonBit 核心 + 五套平台链）。
# 任一套失败继续跑完其余（完整报告），最终退出码非零。
#   --skip-core   跳过 moon test（核心改动后建议保留）
# bridge 缺失时自动构建（冷启动可用）。
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export PATH="$HOME/.moon/bin:$PATH"

skip_core=0
for arg in "$@"; do
  case $arg in
    --skip-core) skip_core=1 ;;
    *) echo "unknown option: $arg"; exit 2 ;;
  esac
done

pass=0
fail=0
failed_names=""
log=$(mktemp)

run_suite() {
  name=$1
  shift
  start=$(date +%s)
  echo ""
  echo "── [$name]"
  if "$@" >"$log" 2>&1; then
    echo "   PASS $name ($(( $(date +%s) - start ))s)"
    pass=$((pass + 1))
  else
    echo "   FAIL $name ($(( $(date +%s) - start ))s)"
    tail -20 "$log"
    fail=$((fail + 1))
    failed_names="$failed_names $name"
  fi
}

if [ "$skip_core" -eq 0 ]; then
  run_suite "moon test (core)" moon test
fi

# 平台层依赖 native bridge；任一路径缺失即自动构建（moon clean 只清 _build
# 不清 dist，二者会不同步——AND 判断会让半缺失状态绕过构建，改 OR 重建）。
# 构建失败（如 _build 属主异常）但 dist 产物存在时警告继续：各套件自带
# dist 回退路径，可完成验证。
if [ ! -f _build/native/release/build/cmd/bridge/bridge.exe ] ||
  [ ! -f dist/loombox-bridge ]; then
  echo ""
  echo "── bridge missing, building (bash scripts/build_bridge.sh)"
  if ! bash scripts/build_bridge.sh; then
    if [ -f dist/loombox-bridge ]; then
      echo "bridge build FAILED but dist/loombox-bridge exists; suites use dist fallback"
    else
      echo "bridge build FAILED"
      exit 1
    fi
  fi
fi

run_suite "platform smoke" python3 scripts/platform_smoke.py
run_suite "encrypt box e2e" python3 scripts/encrypt_box_test.py
run_suite "p0 acceptance" python3 scripts/p0_acceptance.py
# D5 group commit（moonrun + wasm MVP bridge，产物/运行时缺失时内部 skip）
run_suite "d5 group commit" python3 scripts/d5_group_commit_test.py
# C6 向量索引持久化（同上 skip 语义）
run_suite "c6 vector persist" python3 scripts/c6_vector_persist_test.py
# F3 外部写入感知指纹（ino+size+mtime_ns；moonrun + wasm，同上 skip 语义）
run_suite "f3 freshness" python3 scripts/f3_freshness_test.py
# F4 孤儿进程治理（EOF 自杀窗口 env 化 + 回收通道；moonrun + wasm，同上 skip 语义）
run_suite "f4 orphan" python3 scripts/f4_orphan_test.py
# F5 传输压缩（响应 gzip：内核 deflate 固定哈夫曼 + 宿主 zlib 反解；同上 skip 语义）
run_suite "f5 transfer" python3 scripts/f5_transfer_test.py
# 性能门禁（阈值判定 + 趋势对比，scripts/perf_gate.py）：基线本机标定
# （perf_baseline.json），聚合链负载下阈值含 1.5× 比例余量 + 按指标量级
# 绝对余量；FAIL 阻断聚合链退出码。
run_suite "perf gate" python3 scripts/perf_gate.py
# 冷启动敏感套件（p0）之后的套件会留 bridge 孤儿（server/宿主被杀时无法
# atexit close，等 EOF 自杀 60s）——排 p0 之后避免采样虚高。
run_suite "devtools probe" node scripts/devtools_probe.mjs
run_suite "shell sdk probe" bash scripts/shell_sdk_probe.sh
run_suite "go sdk probe" bash -c 'cd platform/sdk/go && go test ./...'
run_suite "rust sdk probe" bash -c 'cd platform/sdk/rust && cargo test'
run_suite "sync git probe" bash scripts/sync_git_probe.sh
run_suite "sync hub probe" bash scripts/sync_hub_probe.sh
run_suite "sync hub http probe" bash scripts/sync_hub_http_probe.sh
# Phase 3 自动化同步 daemon：双 daemon 收敛/反向/hash 一致——冻结回归修复
# （invalidate→reload 通道）后时序窗口依赖已消除（daemon 首轮标志轮询）
run_suite "sync watch probe" bash scripts/sync_watch_probe.sh
# 跨 target 差分：同一输入 native/wasm(MVP) 桥进程逐字节比对 + 内核级
# wbtest 锚三 target（cross_target_wbtest.mbt 经 moon test --target wasm/js，
# 由 moon test 全量覆盖）。wasm 产物现场构建（build_wasm.sh 含冒烟）。
# 必须排 p2 之前：p2 指标 4 检查 dist/loomdb.wasm 存在性，冷启动时 wasm
# 在本套件首次产出；排后面会让 p2 在聚合链中恒 FAIL（单独跑则 PASS）。
run_suite "cross-target probe" bash -c 'sh scripts/build_wasm.sh >/dev/null 2>&1 && python3 scripts/cross_target_probe.py'
run_suite "p2 acceptance" python3 scripts/p2_acceptance.py
# P1-b 跨盒查询：filter/limit 下推 + BoxCache 接入（cache-hit 省略全量
# data 拉取）+ 多实例 fresh 自愈（mtime 检测→invalidate→reload）
run_suite "query_across probe" python3 scripts/query_across_probe.py
# H1 跨进程文件锁：8 进程并发 append 同一盒，断言行数精确/无半截行/id 唯一
run_suite "h1 cross-process lock" python3 scripts/h1_cross_process_lock_test.py
# K6 确定性 golden 回归：固定事件序列 → stateHash/export/timeline/audit 逐字节比对
run_suite "k6 golden regression" python3 scripts/k6_golden_test.py
# K2 崩溃恢复混沌测试：写盘中途 kill -9 → 重开后半行撕裂/已确认丢失/重放确定性
run_suite "k2 crash recovery chaos" python3 scripts/crash_recovery_probe.py
# K3 多进程并发压力：20 独立进程并发写同一加密盒 → 无丢失/坐标唯一/全可解密/hash 稳定
run_suite "k3 concurrent stress" python3 scripts/stress_concurrent.py
# K4 BoxCache LRU/TTL 行为：容量上限逐出 + TTL 租约过期 + 访问续约（env 探针内自设）
run_suite "k4 lru ttl cache" python3 scripts/lru_ttl_probe.py
# K7 组合场景矩阵：加密+合并+崩溃恢复+多 Agent 六链组合
run_suite "k7 combo matrix" python3 scripts/k7_combo_test.py
# K5 WAL 撕裂恢复：明文/加密半行盘面重开可用 + stateHash==前缀 + 撕裂后可追加写
run_suite "k5 wal torn recovery" python3 scripts/d2_wal_probe.py
# H5 订阅与变更通知：后台线程轮询 stateHash 变化 → 触发回调 + stop 停止
run_suite "h5 subscribe notify" python3 scripts/h5_subscribe_test.py
run_suite "multi_agent demo" python3 scripts/multi_agent_demo.py
run_suite "multi_agent encrypted demo" python3 scripts/multi_agent_encrypted_demo.py
run_suite "two_agent test" python3 scripts/two_agent_test.py
run_suite "mcp regression" sh scripts/run_mcp_test.sh
run_suite "js regression" sh scripts/run_js_test.sh

rm -f "$log"
echo ""
echo "════════════════════════════════"
echo "  suites: $pass passed, $fail failed"
if [ "$fail" -gt 0 ]; then
  echo "  failed:$failed_names"
  exit 1
fi
echo "  all suites green"
