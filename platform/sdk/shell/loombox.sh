#!/usr/bin/env sh
# LoomDB Shell SDK（P3 平台功能）——bridge JSON RPC 的 POSIX sh 封装。
# 形态：one-shot 调用（协议 v2：data 走 stdin 段、响应 appendedEvents 追加写盘）。
# 定位：CI / 脚本 / 无 Python·Node 环境的轻量集成——大盒高频写建议用 Python/JS SDK。
#
# 用法（source 本文件后调用，或直接 ./loombox.sh <命令>）：
#   loombox_create <task> [agent]                 # 建盒（box.json）
#   loombox_list [root]                           # 盒列表
#   loombox_context <task> [root]                 # ContextPack JSON
#   loombox_timeline <task> [root]                # 时间线 JSON
#   loombox_health <task> [root]                  # 健康检查 JSON
#   loombox_set <task> <field> <value> [agent] [root]
#   loombox_fact <task> <subject> <predicate> <object> [agent] [root]
#
# 环境变量：
#   LOOMBOX_ROOT      默认盒根目录（缺省 ./.loombox）
#   LOOMBOX_BRIDGE    bridge 可执行路径（缺省 dist/loombox-bridge → _build 产物 → PATH）

LOOMBOX_ROOT="${LOOMBOX_ROOT:-.loombox}"

loombox_bridge_path() {
  if [ -n "${LOOMBOX_BRIDGE:-}" ] && [ -x "$LOOMBOX_BRIDGE" ]; then
    printf '%s' "$LOOMBOX_BRIDGE"
    return 0
  fi
  # 定位本文件：bash source 时 $0 是宿主 shell，须用 BASH_SOURCE[0]（数组
  # 语法 dash 不支持——经 BASH_VERSION 条件 + eval 延迟展开，dash 安全）；
  # POSIX dot（. file）无路径信息 → $0 失效，靠 cwd 相对的 dist/_build fallback。
  self="$0"
  if [ -n "${BASH_VERSION:-}" ]; then
    eval 'self=${BASH_SOURCE[0]}'
  fi
  here=$(CDPATH= cd -- "$(dirname -- "$self")" && pwd -P 2>/dev/null) || here=""
  repo=""
  if [ -n "$here" ]; then
    repo=$(dirname "$(dirname "$(dirname "$here")")")
  fi
  for candidate in \
    "$repo/dist/loombox-bridge" \
    "$repo/_build/native/release/build/cmd/bridge/bridge.exe" \
    "$PWD/dist/loombox-bridge" \
    "$PWD/_build/native/release/build/cmd/bridge/bridge.exe" \
    "$(command -v loombox-bridge 2>/dev/null)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# loombox_call <payload-json> <data-file-or-"">
# payload 的 data 字段由调用方按盘面状态定死（空盒无 data / 非空 data:"@@stdin"）；
# data_file 非空时走 stdin 段（argv request 行 + stdin data+"__END__"）。
loombox_call() {
  payload=$1
  data_file=$2
  bridge=$(loombox_bridge_path) || {
    echo "loombox.sh: bridge 可执行未找到（设 LOOMBOX_BRIDGE）" >&2
    return 1
  }
  if [ -n "$data_file" ] && [ -s "$data_file" ]; then
    {
      printf '%s\n' "$payload"
      cat "$data_file"
      printf '\n__END__\n'
    } | "$bridge" >"$LOOMBOX_TMP_OUT" 2>"$LOOMBOX_TMP_ERR"
  else
    "$bridge" "$payload" >"$LOOMBOX_TMP_OUT" 2>"$LOOMBOX_TMP_ERR"
  fi
  rc=$?
  if [ $rc -ne 0 ]; then
    cat "$LOOMBOX_TMP_ERR" >&2
    return $rc
  fi
  # 输出最后一行 JSON（one-shot 历史教训：防 DBG 残留行）
  tail -n 1 "$LOOMBOX_TMP_OUT"
}

# 临时文件（调用间复用，exit 时清理）
LOOMBOX_TMP_OUT=$(mktemp)
LOOMBOX_TMP_ERR=$(mktemp)
LOOMBOX_TMP_APP=$(mktemp)
LOOMBOX_TMP_OK=$(mktemp)
trap 'rm -f "$LOOMBOX_TMP_OUT" "$LOOMBOX_TMP_ERR" "$LOOMBOX_TMP_APP" "$LOOMBOX_TMP_OK"' EXIT INT TERM

loombox_task_dir() {
  task=$1
  root=${LOOMBOX_ROOT}
  # 第 3 起可能传 root（便捷函数的第 2/第 5 参数），此处由调用方覆写
  printf '%s/%s' "$root" "$task"
}

loombox_create() {
  task=$1
  agent=${2:-agent:planner}
  dir="$LOOMBOX_ROOT/$task"
  if [ -e "$dir" ]; then
    echo "loombox.sh: box exists: $task" >&2
    return 1
  fi
  mkdir -p "$dir"
  printf '{"task":"%s","agent":"%s"}\n' "$task" "$agent" >"$dir/box.json"
  printf '%s' "$agent"
}

loombox_list() {
  root=${1:-$LOOMBOX_ROOT}
  for f in "$root"/*/box.json; do
    [ -e "$f" ] || continue
    printf '%s\n' "$(dirname "$f" | sed "s|^$root/||")"
  done
}

# 内部：构造 apply payload 并调用（协议 v2：appendedEvents 追加写盘）。
# 盘面状态定死 data：events.jsonl 有内容 → data:"@@stdin"+stdin 段；
# 空盒（无文件）→ 无 data 字段（bridge cache miss 时 create_box 空盒起步）。
loombox_apply() {
  task=$1
  agent=$2
  ops_json=$3
  dir="$LOOMBOX_ROOT/$task"
  events_file="$dir/events.jsonl"
  if [ -s "$events_file" ]; then
    payload=$(printf '{"op":"apply","taskId":"%s","agentId":"%s","data":"@@stdin","protocolVersion":2,"ops":%s}' \
      "$task" "$agent" "$ops_json")
  else
    payload=$(printf '{"op":"apply","taskId":"%s","agentId":"%s","protocolVersion":2,"ops":%s}' \
      "$task" "$agent" "$ops_json")
  fi
  response=$(loombox_call "$payload" "$events_file") || return 1
  # P2 追加写盘：响应整行交 python3 解析——JSON 值提取与反转义一步完成。
  # sed 的 \([^"]*\) 提取在转义引号 \" 处必然截断（首版曾把盘面写坏成垃圾行）。
  printf '%s' "$response" | python3 -c '
import json, sys
r = json.loads(sys.stdin.read())
s = r.get("appendedEvents") or ""
sys.stdout.write(s if s.endswith("\n") else s + "\n")
sys.stderr.write(str(r.get("ok")))
' >"$LOOMBOX_TMP_APP" 2>"$LOOMBOX_TMP_OK" || {
    echo "loombox.sh: 响应解析失败（需 python3）: $(cat "$LOOMBOX_TMP_ERR")" >&2
    return 1
  }
  if [ -s "$LOOMBOX_TMP_APP" ]; then
    cat "$LOOMBOX_TMP_APP" >>"$events_file"
  fi
  [ "$(cat "$LOOMBOX_TMP_OK")" = "True" ] || {
    echo "loombox.sh: apply not ok: $response" >&2
    return 1
  }
  printf '%s' "$response"
}

loombox_set() {
  task=$1
  field=$2
  value=$3
  agent=${4:-}
  if [ -z "$agent" ]; then
    agent=$(sed -n 's/.*"agent":"\([^"]*\)".*/\1/p' "$LOOMBOX_ROOT/$task/box.json" 2>/dev/null)
    agent=${agent:-agent:planner}
  fi
  loombox_apply "$task" "$agent" \
    "[{\"op\":\"set_task\",\"field\":\"$field\",\"value\":\"$value\"}]"
}

loombox_fact() {
  task=$1
  subject=$2
  predicate=$3
  object=$4
  agent=${5:-}
  if [ -z "$agent" ]; then
    agent=$(sed -n 's/.*"agent":"\([^"]*\)".*/\1/p' "$LOOMBOX_ROOT/$task/box.json" 2>/dev/null)
    agent=${agent:-agent:planner}
  fi
  loombox_apply "$task" "$agent" \
    "[{\"op\":\"put_fact\",\"subject\":\"$subject\",\"predicate\":\"$predicate\",\"object\":\"$object\"}]"
}

loombox_context() {
  task=$1
  root=${2:-$LOOMBOX_ROOT}
  dir="$root/$task"
  events_file="$dir/events.jsonl"
  agent=$(sed -n 's/.*"agent":"\([^"]*\)".*/\1/p' "$dir/box.json" 2>/dev/null)
  agent=${agent:-agent:planner}
  if [ -s "$events_file" ]; then
    payload=$(printf '{"op":"context","taskId":"%s","agentId":"%s","data":"@@stdin","protocolVersion":2}' \
      "$task" "$agent")
  else
    payload=$(printf '{"op":"context","taskId":"%s","agentId":"%s","protocolVersion":2}' \
      "$task" "$agent")
  fi
  loombox_call "$payload" "$events_file" | sed 's/.*"context":\(.*\)}$/\1/'
}

loombox_timeline() {
  task=$1
  root=${2:-$LOOMBOX_ROOT}
  dir="$root/$task"
  events_file="$dir/events.jsonl"
  agent=$(sed -n 's/.*"agent":"\([^"]*\)".*/\1/p' "$dir/box.json" 2>/dev/null)
  agent=${agent:-agent:planner}
  if [ -s "$events_file" ]; then
    payload=$(printf '{"op":"timeline","taskId":"%s","agentId":"%s","data":"@@stdin","protocolVersion":2}' \
      "$task" "$agent")
  else
    payload=$(printf '{"op":"timeline","taskId":"%s","agentId":"%s","protocolVersion":2}' \
      "$task" "$agent")
  fi
  loombox_call "$payload" "$events_file"
}

loombox_health() {
  task=$1
  root=${2:-$LOOMBOX_ROOT}
  dir="$root/$task"
  events_file="$dir/events.jsonl"
  agent=$(sed -n 's/.*"agent":"\([^"]*\)".*/\1/p' "$dir/box.json" 2>/dev/null)
  agent=${agent:-agent:planner}
  if [ -s "$events_file" ]; then
    payload=$(printf '{"op":"health","taskId":"%s","agentId":"%s","data":"@@stdin","protocolVersion":2}' \
      "$task" "$agent")
  else
    payload=$(printf '{"op":"health","taskId":"%s","agentId":"%s","protocolVersion":2}' \
      "$task" "$agent")
  fi
  loombox_call "$payload" "$events_file"
}

# 直接执行入口：./loombox.sh <命令> <参数…>
if [ -n "${1:-}" ] && [ "${0##*/}" = "loombox.sh" ]; then
  cmd=$1
  shift
  case "$cmd" in
    create) loombox_create "$@" ;;
    list) loombox_list "$@" ;;
    context) loombox_context "$@" ;;
    timeline) loombox_timeline "$@" ;;
    health) loombox_health "$@" ;;
    set) loombox_set "$@" ;;
    fact) loombox_fact "$@" ;;
    *) echo "用法: loombox.sh {create|list|context|timeline|health|set|fact} …（或 source 后调用 loombox_* 函数）" >&2; exit 2 ;;
  esac
fi
