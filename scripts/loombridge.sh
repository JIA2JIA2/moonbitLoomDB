#!/usr/bin/env bash
# LoomDB Bridge 长驻进程管理
#
# 用法:
#   scripts/loombridge.sh start    # 后台启动（detached）
#   scripts/loombridge.sh stop     # 停止
#   scripts/loombridge.sh restart  # 重启
#   scripts/loombridge.sh status   # 看状态
#   scripts/loombridge.sh ping     # 发 ping 请求（健康检查）
#   scripts/loombridge.sh run      # 前台运行（调试用）
#
# 环境变量:
#   LOOMBOX_BRIDGE     bridge 可执行文件路径（默认 dist/loombox-bridge）
#   LOOMBOX_ROOT       box 存储根目录（默认 .loombox）
#   LOOMBRIDGE_PID     pid 文件路径（默认 $LOOMBOX_ROOT/bridge.pid）
#   LOOMBRIDGE_LOG     日志文件路径（默认 $LOOMBOX_ROOT/bridge.log）
#   LOOMBRIDGE_IDLE_SEC 多少秒无请求后自动退出（默认 0 = 永不退出）
#                      注：当前 bridge 不支持 idle timeout，此参数预留

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BRIDGE="${LOOMBOX_BRIDGE:-$REPO/dist/loombox-bridge}"
ROOT="${LOOMBOX_ROOT:-$REPO/.loombox}"
PID_FILE="${LOOMBRIDGE_PID:-$ROOT/bridge.pid}"
LOG_FILE="${LOOMBRIDGE_LOG:-$ROOT/bridge.log}"

mkdir -p "$ROOT"

# ── 工具函数 ──────────────────────────────────────────────────

resolve_bridge() {
  if [ -x "$BRIDGE" ]; then
    echo "$BRIDGE"
    return 0
  fi
  # 回退：找 native build 产物
  local fallback="$REPO/_build/native/release/build/cmd/bridge/bridge.exe"
  if [ -x "$fallback" ]; then
    echo "$fallback"
    return 0
  fi
  echo "❌ 找不到 bridge 可执行文件" >&2
  echo "   先跑: moon build cmd/bridge --target native --release" >&2
  return 1
}

pid_of() {
  [ -f "$PID_FILE" ] || return 1
  local pid
  pid="$(cat "$PID_FILE")"
  # 检查进程是否还活着
  if kill -0 "$pid" 2>/dev/null; then
    echo "$pid"
    return 0
  fi
  # 僵尸 pid 文件，清掉
  rm -f "$PID_FILE"
  return 1
}

# ── 子命令实现 ────────────────────────────────────────────────

cmd_run() {
  # 前台运行（debug 用）
  local bridge
  bridge="$(resolve_bridge)" || return 1
  echo "🚀 LoomBridge 前台运行中: $bridge"
  echo "   stdin 输入 JSON 请求（每行一条），exit/quit 退出"
  echo "   Ctrl+C 终止"
  exec "$bridge"
}

cmd_start() {
  local existing
  if existing="$(pid_of)"; then
    echo "ℹ️  已在运行（pid=$existing）"
    return 0
  fi
  local bridge
  bridge="$(resolve_bridge)" || return 1

  # 关键点：stdin 不能关！bridge 是 async fn main 从 stdin 读 JSON。
  # nohup 默认把 stdin 重定向到 /dev/null（立即可读到 EOF），bridge 读一次 EOF 就退出。
  # 用 "exec 0< /dev/null" 保持 FD 0 打开（空设备，不会 EOF）。
  # 同时用 setsid 脱离终端进程组。
  nohup setsid bash -c 'exec 0</dev/null; exec "'"$bridge"'"' >> "$LOG_FILE" 2>&1 &
  local pid=$!
  echo "$pid" > "$PID_FILE"

  # 给进程一点启动时间
  sleep 0.3
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "❌ 启动失败，日志:" >&2
    tail -20 "$LOG_FILE" >&2
    rm -f "$PID_FILE"
    return 1
  fi

  echo "✅ LoomBridge 已启动  pid=$pid"
  echo "   pid  : $PID_FILE"
  echo "   log  : $LOG_FILE"
  echo ""
  echo "   测试: bash $0 ping"
  echo "   停止: bash $0 stop"
}

cmd_stop() {
  local pid
  if ! pid="$(pid_of)"; then
    echo "ℹ️  没在运行"
    return 0
  fi
  echo "🛑  停止 pid=$pid ..."
  # 优雅退出（先发 SIGTERM，不行再 SIGKILL）
  kill "$pid" 2>/dev/null || true
  local waited=0
  while kill -0 "$pid" 2>/dev/null && [ $waited -lt 3 ]; do
    sleep 0.5
    waited=$((waited + 1))
  done
  if kill -0 "$pid" 2>/dev/null; then
    echo "   没响应，发 SIGKILL"
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$PID_FILE"
  echo "✅ 已停止"
}

cmd_status() {
  local pid
  if pid="$(pid_of)"; then
    local bridge_path
    bridge_path="$(resolve_bridge 2>/dev/null || echo "$BRIDGE")"
    echo "✅ LoomBridge 运行中"
    echo "   pid     : $pid"
    echo "   bridge  : $bridge_path"
    echo "   log     : $LOG_FILE"
    echo "   root    : $ROOT"
    # 附加一行进程信息
    local cmdline
    cmdline="$(tr '\0' ' ' < /proc/"$pid"/cmdline 2>/dev/null || echo "(无法读取)")"
    echo "   cmdline : $cmdline"
    return 0
  fi
  echo "⏸️  LoomBridge 未运行"
  return 1
}

cmd_ping() {
  # 向 bridge 发一行 ping JSON，收 pong
  local bridge
  bridge="$(resolve_bridge)" || return 1
  echo -n '{"op":"ping"}' | "$bridge" | head -1
}

cmd_restart() {
  cmd_stop || true
  sleep 0.3
  cmd_start
}

cmd_logs() {
  # 尾追日志
  tail -n 50 -f "$LOG_FILE" 2>/dev/null || echo "日志文件不存在: $LOG_FILE"
}

# ── dispatch ─────────────────────────────────────────────────

main() {
  local sub="${1:-status}"
  case "$sub" in
    start)   cmd_start ;;
    stop)    cmd_stop ;;
    restart) cmd_restart ;;
    status)  cmd_status ;;
    ping)    cmd_ping ;;
    run)     cmd_run ;;
    logs)    cmd_logs ;;
    *)
      echo "用法: $0 {start|stop|restart|status|ping|run|logs}" >&2
      exit 1
      ;;
  esac
}

main "$@"
