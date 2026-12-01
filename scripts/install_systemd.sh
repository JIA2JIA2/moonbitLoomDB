#!/usr/bin/env bash
# LoomDB Bridge systemd 用户服务一键安装 / 卸载
#
# 用法:
#   scripts/install_systemd.sh install   # 安装 + 启动 + 自启
#   scripts/install_systemd.sh start     # 已安装后单独启动
#   scripts/install_systemd.sh stop
#   scripts/install_systemd.sh restart
#   scripts/install_systemd.sh status
#   scripts/install_systemd.sh logs      # journalctl -f
#   scripts/install_systemd.sh uninstall  # 停 + 禁用 + 删除 service 文件

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVICE_NAME="loombridge"
SERVICE_SRC="$REPO/systemd/loombridge.service"
SYSTEMD_USER_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
SERVICE_DST="$SYSTEMD_USER_DIR/$SERVICE_NAME.service"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

say()    { echo -e "${GREEN}✓${NC} $*"; }
warn()   { echo -e "${YELLOW}!${NC} $*"; }
err()    { echo -e "${RED}✗${NC} $*" >&2; }
step()   { echo -e "${CYAN}→${NC} $*"; }

# ── 前置检查 ──────────────────────────────────────────────────

have() { command -v "$1" >/dev/null 2>&1; }

check_systemd() {
  if ! have systemctl; then
    err "systemctl 不存在（非 systemd 系统？），无法安装"
    exit 1
  fi
  # 检查 systemd --user 是否可用（容器 / WSL 可能不支持）
  if ! systemctl --user show-environment >/dev/null 2>&1; then
    err "systemd --user 不可用"
    echo "   可能原因：WSL / Docker 容器 / 未启用 user session" >&2
    echo "   替代方案：用 scripts/loombridge.sh 直接后台启动" >&2
    exit 1
  fi
}

ensure_bridge() {
  local bridge="$REPO/dist/loombox-bridge"
  if [ -x "$bridge" ]; then
    say "bridge 已就绪: $bridge ($(stat -c%s "$bridge" 2>/dev/null || echo '?') bytes)"
    return 0
  fi
  warn "dist/loombox-bridge 不存在，尝试编译..."
  if ! have moon; then
    err "未找到 moon 编译器"
    echo "   安装: curl -fsSL https://cli.moonbitlang.com/install/unix.sh | bash" >&2
    exit 1
  fi
  step "moon build cmd/bridge --target native --release"
  moon build cmd/bridge --target native --release || {
    err "编译失败"
    exit 1
  }
  cp "$REPO/_build/native/release/build/cmd/bridge/bridge.exe" "$bridge"
  say "bridge 已编译: $bridge"
}

# ── install ──────────────────────────────────────────────────

cmd_install() {
  check_systemd
  ensure_bridge

  step "准备 systemd user 目录: $SYSTEMD_USER_DIR"
  mkdir -p "$SYSTEMD_USER_DIR"

  # 写 service 文件：把 %h 替换成实际 HOME，路径按当前 user 展开
  step "生成 service 文件: $SERVICE_DST"
  sed "s|%h|$HOME|g; s|__REPO__|$REPO|g" "$SERVICE_SRC" > "$SERVICE_DST"
  # 如果 REPO 不是 ~/moonbitLoomDB，替换里面写死的路径
  #（service 文件默认写 %h/moonbitLoomDB，sed 已经转成 $HOME/moonbitLoomDB）
  # 如果用户 repo 在别的位置，再精确替换一次
  if [ "$REPO" != "$HOME/moonbitLoomDB" ]; then
    sed -i "s|$HOME/moonbitLoomDB|$REPO|g" "$SERVICE_DST"
    warn "检测到非默认 Repo 路径，已替换为: $REPO"
  fi

  step "daemon-reload"
  systemctl --user daemon-reload

  step "enable --now"
  systemctl --user enable --now "$SERVICE_NAME.service"

  # 等一下再检查状态
  sleep 0.5
  if systemctl --user is-active --quiet "$SERVICE_NAME.service"; then
    say "服务运行中 ✅"
  else
    err "服务未正常启动"
    echo ""
    echo "  诊断:"
    systemctl --user status "$SERVICE_NAME.service" --no-pager -l 2>&1 | head -15 | sed 's/^/  /'
    echo ""
    echo "  最近日志:"
    journalctl --user -u "$SERVICE_NAME.service" -n 10 --no-pager 2>&1 | sed 's/^/  /'
    exit 1
  fi

  echo ""
  echo "══════════════════════════════════════════════════════"
  echo "  LoomBridge 已安装 ✅"
  echo "══════════════════════════════════════════════════════"
  echo ""
  echo "  状态  : systemctl --user status $SERVICE_NAME"
  echo "  日志  : journalctl --user -u $SERVICE_NAME -f"
  echo "  重启  : systemctl --user restart $SERVICE_NAME"
  echo "  停止  : systemctl --user stop $SERVICE_NAME"
  echo "  卸载  : $0 uninstall"
  echo ""
  echo "  可选：让登出后继续跑"
  echo "    sudo loginctl enable-linger $USER"
  echo ""
}

# ── uninstall ────────────────────────────────────────────────

cmd_uninstall() {
  check_systemd
  step "stop + disable"
  systemctl --user stop "$SERVICE_NAME.service" 2>/dev/null || true
  systemctl --user disable "$SERVICE_NAME.service" 2>/dev/null || true
  rm -f "$SERVICE_DST"
  systemctl --user daemon-reload
  say "已卸载 $SERVICE_NAME.service"
}

# ── 状态 / 控制 ──────────────────────────────────────────────

cmd_status()  { systemctl --user status "$SERVICE_NAME.service" --no-pager -l; }
cmd_start()   { systemctl --user start  "$SERVICE_NAME.service"; cmd_status; }
cmd_stop()    { systemctl --user stop   "$SERVICE_NAME.service"; say "已停止"; }
cmd_restart() { systemctl --user restart "$SERVICE_NAME.service"; cmd_status; }
cmd_logs()    { journalctl --user -u "$SERVICE_NAME.service" -f; }

# ── dispatch ─────────────────────────────────────────────────

main() {
  local sub="${1:-install}"
  case "$sub" in
    install)   cmd_install ;;
    uninstall) cmd_uninstall ;;
    start)     cmd_start ;;
    stop)      cmd_stop ;;
    restart)   cmd_restart ;;
    status)    cmd_status ;;
    logs)      cmd_logs ;;
    *)
      echo "用法: $0 {install|uninstall|start|stop|restart|status|logs}" >&2
      exit 1
      ;;
  esac
}

main "$@"
