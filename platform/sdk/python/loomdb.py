"""LoomDB host SDK: filesystem storage plus the native JSON bridge."""

from __future__ import annotations

import atexit
import base64
import hashlib
import json
import os
import subprocess
import threading
import time
import urllib.parse
import zlib
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

# H1：跨进程文件锁（POSIX fcntl.flock）。Windows 无 fcntl——退化到进程内
# threading.Lock（单进程独占假设），不阻塞导入。
try:
    import fcntl  # type: ignore[attr-defined]

    _HAS_FCNTL = True
except ImportError:  # pragma: no cover - Windows
    fcntl = None  # type: ignore[assignment]
    _HAS_FCNTL = False

DEFAULT_AGENT = "agent:planner"
DEFAULT_ROOT = Path(".loombox")

# 常驻锁文件句柄上限（写路径性能优化引入）：每盒一个 flock 句柄常驻复用，
# 免逐次 open/close；盒数极多时按插入序淘汰最旧，避免 fd 耗尽。
_LOCK_HANDLE_MAX = 64

# 常驻 bridge 进程的空闲回收窗口（秒）：无调用即 close，下次调用自动重启。
_IDLE_TIMEOUT_SECONDS = 30.0

# bridge 响应压缩协商（F5）：默认关闭——Python SDK 的 bridge 是本地 stdio
# 子进程，同机管道传输远快于 bridge 侧纯 MoonBit deflate（实测压缩占写路径
# bridge CPU 约 72%）。跨网络传输场景置 LOOMBOX_BRIDGE_ENC=gzip 开启。
_BRIDGE_ENC = "gzip" if os.environ.get("LOOMBOX_BRIDGE_ENC") == "gzip" else "none"


def _prefix_digest(lines: list[str], count: int) -> str:
    """events.jsonl 前 count 行的内容摘要（快照前缀指纹锚）。

    与历史实现 `sha256("\\n".join(lines[:count]).encode())` **字节等价**
    （行间插 \\n、末尾无换行、UTF-8 编码）。`count` 超出实际行数时与切片
    语义一致按实际行数截断（group commit 等场景 snapshot 事件数可能暂
    领先 events.jsonl 行数）。改为逐行喂给 hashlib，免去 3MB 级前缀字符串
    的 join 与 encode 两次全量分配——冷启动路径上该前缀摘要占 SDK 侧可观
    的 CPU。
    """
    digest = hashlib.sha256()
    end = min(count, len(lines))
    for index in range(end):
        if index > 0:
            digest.update(b"\n")
        digest.update(lines[index].encode())
    return digest.hexdigest()

# ── 存储加密（encryptBox）默认参数 ─────────────────────────────
# salt 必存 box.json（明文），key 由 passphrase 经 PBKDF2 派生、永不落盘。
ENC_SCHEME = "LOOMBOX-ENC1"
ENC_ALGO = "chacha20-poly1305"
ENC_KDF = "pbkdf2-hmac-sha256"
DEFAULT_KDF_ITERATIONS = 100_000  # 实测 native bridge 100k 约 0.25s（一次性派生成本）


class LoomError(RuntimeError):
    def __init__(self, code: str, message: str = "") -> None:
        self.code = code
        self.message = message or code
        super().__init__(f"{code}: {message}" if message else code)


def valid_agent_id(agent: str) -> bool:
    """与内核 box.mbt valid_agent_id 同规则：非空白、无空白/控制字符
    (<=0x20)、无 DEL(0x7F)、无事件 id 分隔符 '#'(0x23)。"""
    if not agent or not agent.strip():
        return False
    for ch in agent:
        code = ord(ch)
        if code <= 0x20 or code == 0x7F or code == 0x23:
            return False
    return True


def default_root() -> Path:
    return Path(os.environ.get("LOOMBOX_ROOT", str(DEFAULT_ROOT)))


def default_passphrase() -> str | None:
    """加密 passphrase 来源：LOOMBOX_KEY 环境变量（不落盘）。"""
    return os.environ.get("LOOMBOX_KEY") or None


def default_kdf_iterations() -> int:
    value = os.environ.get("LOOMBOX_KDF_ITERATIONS")
    try:
        return int(value) if value else DEFAULT_KDF_ITERATIONS
    except ValueError:
        return DEFAULT_KDF_ITERATIONS


class BridgeCrypto:
    """加密 passphrase → key 派生（经 bridge derive_key op），带进程内缓存。

    key 派生是纯函数（PBKDF2-HMAC-SHA256），同 (passphrase, salt, iterations)
    恒等——缓存只省 bridge 往返，不改变语义。key 不落盘。
    """

    def __init__(self, bridge: Bridge) -> None:
        self.bridge = bridge
        self._keys: dict[tuple[str, str, int], str] = {}

    def key_for(self, passphrase: str, salt: str, iterations: int) -> str:
        cache_key = (passphrase, salt, int(iterations))
        if cache_key not in self._keys:
            result = self.bridge.call(
                {
                    "op": "derive_key",
                    "passphrase": passphrase,
                    "salt": salt,
                    "iterations": int(iterations),
                }
            )
            self._keys[cache_key] = result["key"]
        return self._keys[cache_key]


def bridge_candidates() -> list[Path]:
    here = Path(__file__).resolve()
    repo = here.parents[3]
    return [
        repo / "_build" / "native" / "release" / "build" / "cmd" / "bridge" / "bridge.exe",
        repo / "dist" / "loombox-bridge",
        Path("loombox-bridge"),
    ]


# ──────────────────────────────────────────────────────────────
# Bridge: 长驻进程，stdin/stdout JSON RPC
#
# 为什么不用每 subprocess.run()？
#   每 spawn + argv 解析 + exit 约 5-8ms。LoomDB 读操作（context/timeline/
#   state_hash）每次调 bridge 都要重建 Box。长驻进程可以：
#   1. 消除 spawn 开销
#   2. （后续扩展）bridge 内按 task_id 缓存 Box，读操作秒回
# ──────────────────────────────────────────────────────────────


class Subscription:
    """H5：订阅句柄。由 LoomBox.subscribe() 返回，调 .stop() 停止后台轮询。"""

    def __init__(self, state: dict[str, Any], thread: Any) -> None:
        self._state = state
        self._thread = thread

    def stop(self) -> None:
        """停止后台轮询线程（daemon，进程退出自动清理）。"""
        self._state["stop"] = True

    def is_running(self) -> bool:
        return not self._state["stop"]


class Bridge:
    def __init__(self, path: str | Path | None = None) -> None:
        configured = path or os.environ.get("LOOMBOX_BRIDGE")
        self.path = Path(configured) if configured else next(
            (item for item in bridge_candidates() if item.exists()), None
        )
        if self.path is None or not self.path.exists():
            raise LoomError(
                "E_BRIDGE_MISSING",
                "build the native bridge with: moon build cmd/bridge --target native --release",
            )
        self._proc: subprocess.Popen[str] | None = None
        self._lock = threading.Lock()
        self._use_persistent = os.environ.get("LOOMBOX_BRIDGE_PERSISTENT", "1") != "0"
        self._cache_tasks: set[str] = set()  # 已知在 bridge BoxCache 里的 task_id
        # P3 残余修复：invalidate 后待 reload 的 task——bridge 端 BoxCache
        # cache-hit 时 get_or_load 直接返回缓存盒（data 参数被忽略），SDK 侧
        # 清标记/重传 data 均无法让 bridge 端盒重载盘面 → daemon 长驻进程
        # 盒冻结旧状态（sync_watch_probe 双 daemon 实证）。invalidate 时
        # 加入 pending，下一次 call 自动带 reload=true 走 load_box 全量重载。
        self._reload_pending: set[str] = set()
        # P2：持久→one-shot 降级回调（LoomBox 注册）。降级后「cache hit 省略
        # data」的空串语义失效，回调负责按当前模式重算 payload data。
        self._on_persistent_loss = None
        # P2 孤儿治理：30s 无调用自动 close（对齐 JS/MCP idle timer）——
        # bridge 对 stdin EOF 不退出，宿主异常退出（被 kill/崩溃）时
        # __del__ 不执行会留孤儿进程堆积。
        self._idle_timer: threading.Timer | None = None
        # 最近一次成功调用的时刻（time.monotonic）——惰性 idle 判定用：
        # 调用只更新此时间戳，在途 Timer 到期时核对空闲时长决定续期/回收
        # （避免每次调用都重建 Timer 线程）。
        self._last_call_ts: float | None = None
        # __del__ 在 CPython 退出序列不可靠（threading 已 teardown 时锁/进程
        # 操作失败被吞）——atexit 在解释器退出早期按注册序执行，close 的
        # exit 行照常送达。close 幂等，多实例各自注册互不影响。
        atexit.register(self.close)

    # ── 进程管理 ────────────────────────────────────────────────

    def _reset_idle_timer(self) -> None:
        """每次持久调用成功后标记「有活动」；30s 无调用 → close（daemon
        线程，不阻塞宿主退出；下次 call 时 _ensure_running 自动重启进程）。

        性能（perf：逐条 append 单元 1000 次写入）：原实现每次调用都
        cancel 旧 Timer + 新建 Timer + start()（1000 次写入 = 1000 次
        线程创建）。改为惰性续期——调用侧只更新最近活动时刻，由在途的
        单发 Timer 到期时核对空闲时长：未满 30s 则重新排期，已满则
        close。语义等价（30s 空闲即回收），写路径省掉每写一次线程创建。
        """
        self._last_call_ts = time.monotonic()
        if self._idle_timer is not None:
            return  # 已有在途 Timer——它到期时按 _last_call_ts 决定续期或回收
        self._arm_idle_timer()

    def _arm_idle_timer(self) -> None:
        timer = threading.Timer(_IDLE_TIMEOUT_SECONDS, self._idle_check)
        timer.daemon = True
        timer.start()
        self._idle_timer = timer

    def _idle_check(self) -> None:
        """在途 Timer 到期：距上次调用已超 30s → close 回收常驻进程；
        否则续期一轮（等下一个空闲窗口）。"""
        self._idle_timer = None
        last = self._last_call_ts
        if last is not None and (time.monotonic() - last) < _IDLE_TIMEOUT_SECONDS:
            self._arm_idle_timer()
            return
        self.close()

    def _ensure_running(self) -> None:
        if self._proc is not None and self._proc.poll() is None:
            return
        # 新进程的 BoxCache 为空：本地缓存的 task 标记必须失效，否则会错误省略 data
        # 导致 bridge 用空 box 覆盖真实状态。
        self._cache_tasks.clear()
        # 先试一次性（传 argv JSON），不支持 stdin 协议时回退
        self._proc = subprocess.Popen(
            [str(self.path)],  # 无 argv → 走 stdin 模式（空命令行）
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=16384,  # 16KB 块缓冲——line buffered(bufsize=1) 对
            # 1.3MB 快照+delta 数据每 \n 一次 pipe flush（10k 次 flush
            # ≈ 35-79ms），是冷启动 <100ms 门禁的主瓶颈；16KB 块缓冲将
            # flush 次数降至 ~80 次，写路径 <1ms。读侧响应仅 115B 单行，
            # 块缓冲不影响 readline 语义。
        )
        # C10 冷启动：放大 stdin pipe buffer 至 1MB——Linux 默认 64KB
        # pipe buffer 使 1.3MB 写路径每 64KB 阻塞一次等 bridge 读取
        #（20 次阻塞 ≈ 83ms），是冷启动 <100ms 门禁的主瓶颈。1MB
        # pipe buffer 使 1.3MB 单次写入不阻塞，写路径 <5ms。
        # fcntl 仅 Unix 可用，Windows 无此 API（try-except 兜底）。
        try:
            import fcntl
            fcntl.fcntl(
                self._proc.stdin.buffer.fileno(),
                fcntl.F_SETPIPE_SZ,
                1048576,
            )
        except Exception:
            pass

    def is_cached(self, task_id: str) -> bool:
        """当前持久进程是否已缓存该 task 的 box（命中则可省略 data 传输）。"""
        if not self._use_persistent or not task_id:
            return False
        if self._proc is None or self._proc.poll() is not None:
            return False
        return task_id in self._cache_tasks

    def invalidate(self, task_id: str) -> None:
        """外部进程更新盘面后强制失效持久缓存标记（下次调用重传全量 data 并
        带 reload=true）。

        daemon 长驻进程场景：events.jsonl 被外部（其他机器/探针/另一 SDK
        进程）写入后，daemon 进程内 _cache_tasks 仍标记已缓存——bridge 端
        cache-hit 时 get_or_load 直接返回缓存盒（data 参数被忽略），仅清
        SDK 标记/重传 data 会导致 bridge 端盒停在旧状态（stale 冻结，
        sync_watch_probe 双 daemon 实证）——invalidate 同时加入
        _reload_pending，下一次调用带 reload=true 强制 load_box 全量重载。"""
        self._cache_tasks.discard(task_id)
        self._reload_pending.add(task_id)

    def close(self) -> None:
        # 锁保护：idle timer 的 daemon 线程回调与主线程 call 并发
        with self._lock:
            if self._idle_timer is not None:
                self._idle_timer.cancel()
                self._idle_timer = None
            if self._proc is not None:
                try:
                    assert self._proc.stdin is not None
                    self._proc.stdin.write("exit\n")
                    self._proc.stdin.flush()
                    self._proc.wait(timeout=2)
                except Exception:  # noqa: BLE001
                    try:
                        self._proc.kill()
                    except Exception:  # noqa: BLE001
                        pass
                try:
                    stderr_out = self._proc.stderr.read() if self._proc.stderr else ""
                    if stderr_out:
                        print(f"DBG bridge stderr: {stderr_out[:500]}")
                except Exception:
                    pass
                self._proc = None
                # P1 关键修复：bridge 死亡后 cache 标记必须失效——否则降级到
                # one-shot 后 is_cached(task) 仍为 True，data 被省略，bridge 用
                # 空盒应答（stateHash 全零/丢事件）。
                self._cache_tasks = set()

    def __del__(self) -> None:
        try:
            self.close()
        except Exception:  # noqa: BLE001
            pass

    # ── 两种调用模式 ─────────────────────────────────────────────

    DATA_VIA_STDIN = "@@stdin"  # bridge 协议：events JSONL 从 stdin 单独传

    def call(self, payload: dict[str, Any], force_data: bool = False) -> dict[str, Any]:
        """发 JSON 请求，收 JSON 响应。

        - data 字段自动走 stdin（不嵌 argv）
        - 空 events 不传 data（bridge 用 BoxCache / create_box）
        - 非 reload + 已知 cache hit → 不传 data（bridge cache hit 时完全忽略 data）
        - force_data=True：daemon 长驻进程外部更新盘面后强制重传全量 data
          （cache-hit 省略 data 会让 bridge 端盒冻结在旧状态——stale 冻结防御）
        - 响应里的 cacheHit 自动更新本地 _cache_tasks 状态
        """
        task_id = payload.get("taskId", "")
        persistent_error: LoomError | None = None
        if self._use_persistent:
            try:
                result = self._call_persistent(payload, force_data=force_data)
                self._update_cache_state(task_id, result)
                return result
            except LoomError as error:
                # 仅“桥接级”故障才走 respawn/降级；应用级错误（权限/校验等）
                # 直接抛出，避免回退重发导致丢 data 或重复 apply。
                if error.code not in ("E_BRIDGE_FAILED", "E_BRIDGE_RESTARTED"):
                    raise
                persistent_error = error
            except Exception as raw:  # noqa: BLE001
                # P2-5 混沌测试（crash_recovery_probe）：BrokenPipeError（write
                # 到被 kill -9 的 bridge）等 OSError 是「进程死」的另一种表现
                # ——与 LoomError 同路径处置（respawn 重试/降级）。此前该分支
                # 无条件降级，kill 后吞吐从 1606 ops/s 崩回 spawn 开销且永不恢复。
                persistent_error = LoomError("E_BRIDGE_FAILED", f"unexpected: {raw}")
            if persistent_error is not None:
                # P2-5：kill -9 后「进程死」不该永久降级——respawn 新进程干净
                # （_ensure_running 清缓存标记 + data 全量重传）。区分两类故障：
                #   进程已死（kill/崩溃）→ respawn 重试一次 persistent；
                #   进程仍活但响应污染（半行 JSON 等）→ one-shot 降级
                #   （moonc 20261207 stdio 教训防御：respawn 后崩点可能复发）。
                # died 判定用 wait(timeout) 而非 poll()：SIGKILL 是异步的——
                # readline 抛错瞬间进程可能尚未终止（poll 仍 None，混沌探针
                # 实证该窗口致 died 误判 False 走降级）；SIGKILL 后必在数百
                # ms 内终止，wait 立即返回 True；真活进程（污染）0.5s 超时。
                died = False
                if self._proc is not None:
                    try:
                        self._proc.wait(timeout=0.5)
                        died = True
                    except subprocess.TimeoutExpired:
                        died = False  # 仍活——协议污染路径（one-shot 降级）
                self.close()
                if died:
                    try:
                        result = self._call_persistent(payload, force_data=force_data)
                        self._update_cache_state(task_id, result)
                        return result
                    except (LoomError, OSError):
                        pass  # respawn 重试仍败 → 落入 one-shot 降级兜底
                self._use_persistent = False
                # P2 修复：降级后持久缓存标记已失效，原 payload 的 data 可能
                # 是「cache hit 省略」的空串——one-shot 新进程 cache miss 时
                # bridge 用空盒 create_box 应答，事件 id 从 #1 重新分配与已有
                # 事件撞车（毒盒/毒快照 → E_IMPORT_FAILED）。重算回调按当前
                # 模式回落真实数据（_request_data 在此时刻已不走持久缓存）。
                if self._on_persistent_loss is not None:
                    self._on_persistent_loss(payload)
        result = self._call_one_shot(payload, force_data=force_data)
        self._update_cache_state(task_id, result)
        return result

    def _prepare_request(
        self, payload: dict[str, Any], force_data: bool = False
    ) -> tuple[str, list[str]]:
        """拆分 payload：返回 (payload_json_line, data_segments)。

        - 空 events 不传；已知 task 在 bridge cache 且非 reload → 不传 data
        - otherData 作为独立 stdin 段传输，避免大字符串嵌入 JSON 行被二次转义
        """
        payload = dict(payload)  # 不修改调用方入参（回退 one-shot 时仍需原始 data）
        # 声明协议版本：v4 = v2 增量 apply + v3 预解析快照 + 节流 snapshot
        # （lastSnapshotClock）+ merge 增量响应 + v4 组合 data（snapshot+delta）。
        # 旧 bridge 忽略未知字段，仍按旧行为返回全量 events（能力探测降级）。
        payload.setdefault("protocolVersion", 4)
        # F5 传输压缩协商：声明宿主支持 gzip 解压——bridge 压缩白名单
        # 大文本响应字段（"GZ:" 前缀 + base64(zlib)）。旧 bridge 忽略
        # 未知字段返回原文（自动降级，零兼容风险）。
        #
        # 本 SDK 默认**不请求**压缩：bridge 是本地 stdio 子进程，同机管道
        # 传 594KB 快照约 1ms，而 bridge 侧纯 MoonBit deflate 同量级数据
        # 约 70ms/次——写路径实测压缩占 bridge CPU 约 72%（batch_apply_10k
        # 643ms → 298ms），同机场景压缩是纯负优化。需跨网络传输时置
        # LOOMBOX_BRIDGE_ENC=gzip 开启（bridge 侧能力不变）。
        payload.setdefault("enc", _BRIDGE_ENC)
        task_id = payload.get("taskId", "")
        # P3 残余修复：invalidate 后首次调用带 reload=true——bridge 端
        # get_or_load 走 load_box 全量重载（cache-hit 忽略 data 的语义缺口）。
        if task_id and task_id in self._reload_pending:
            payload["reload"] = True
            self._reload_pending.discard(task_id)
        reload_flag = bool(payload.get("reload"))
        segments: list[str] = []

        data = payload.pop("data", None)
        has_events = bool(data and data.strip())  # 空字符串也视为无 data
        send_data = (
            force_data
            or reload_flag
            or (task_id not in self._cache_tasks)  # 首次 call / cache miss：必须传
        )
        send_data = send_data and has_events
        if send_data:
            payload["data"] = self.DATA_VIA_STDIN
            segments.append(data)

        other = payload.pop("otherData", None)
        if other and other.strip():
            payload["otherData"] = self.DATA_VIA_STDIN
            segments.append(other)

        return json.dumps(payload, separators=(",", ":")), segments

    @staticmethod
    def _encode_segments(segments: list[str]) -> str:
        """把各数据段编码为 request 行之后的 stdin 负载（每段以独立 __END__ 结束）。"""
        return "".join(seg + "\n__END__\n" for seg in segments)

    def _call_persistent(
        self, payload: dict[str, Any], force_data: bool = False
    ) -> dict[str, Any]:
        with self._lock:
            self._ensure_running()
            assert self._proc is not None
            assert self._proc.stdin is not None and self._proc.stdout is not None
            request, segments = self._prepare_request(payload, force_data)
            # C10 冷启动：body 直接写 stdin.buffer（二进制）绕过
            # TextIOWrapper 的逐字符 UTF-8 编码——1.3MB 文本经
            # TextIOWrapper.write 编码耗时 ~411ms（Python 3.14），是
            # 冷启动 <100ms 门禁的主瓶颈。buffer.write 直接透传字节。
            # request 行 + __END__ 段边界不变（UTF-8 编码与
            # TextIOWrapper 默认 encoding 一致）。先 flush TextIOWrapper
            # 确保无残留混序，再写 buffer。
            self._proc.stdin.flush()
            body_bytes = (request + "\n").encode("utf-8")
            if segments:
                body_bytes += self._encode_segments(segments).encode("utf-8")
            # P1：单次 buffer.write——BufferedWriter 以 16KB 块 flush 到
            # pipe（每次 pipe write 16KB << 40KB 桥退出阈值，安全），
            # 免 80 次逐块 Python 调用开销（80ms → 1ms）。
            self._proc.stdin.buffer.write(body_bytes)
            self._proc.stdin.buffer.flush()
            line = self._proc.stdout.readline()
            if not line:
                stderr = self._proc.stderr.read() if self._proc.stderr else ""
                raise LoomError("E_BRIDGE_FAILED", f"bridge exited. stderr: {stderr.strip()}")
            # 存活调用 → 重置 idle 计时（锁内：与 timer 回调的 close 互斥）
            self._reset_idle_timer()
        try:
            result = json.loads(line)
        except json.JSONDecodeError as exc:
            raise LoomError("E_BRIDGE_FAILED", f"bad json: {line.strip()}") from exc
        if not result.get("ok"):
            raise LoomError(result.get("code", "E_BRIDGE_FAILED"))
        return result

    def _call_one_shot(
        self, payload: dict[str, Any], force_data: bool = False
    ) -> dict[str, Any]:
        request, segments = self._prepare_request(payload, force_data)
        input_text = self._encode_segments(segments) if segments else None
        proc = subprocess.run(
            [str(self.path), request],
            input=input_text,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise LoomError("E_BRIDGE_FAILED", proc.stderr.strip() or proc.stdout.strip())
        lines = [line for line in proc.stdout.splitlines() if line.strip()]
        if not lines:
            raise LoomError("E_BRIDGE_FAILED", "bridge returned no output")
        try:
            result = json.loads(lines[-1])
        except json.JSONDecodeError as error:
            raise LoomError("E_BRIDGE_FAILED", str(error)) from error
        if not result.get("ok"):
            raise LoomError(result.get("code", "E_BRIDGE_FAILED"))
        return result

    # F5 传输压缩：bridge 协商 enc=gzip 后，白名单大文本字段带 "GZ:"
    # 前缀（自描述）——base64(zlib(utf8 原文))。逐字段检测前缀还原，
    # 未压缩字段原样（小文本 bridge 侧压缩无收益自动回退原文）。
    _GZ_FIELDS = ("events", "appendedEvents", "snapshot", "audit")
    _GZ_PREFIX = "GZ:"

    def _decode_gzip_fields(self, result: dict[str, Any]) -> None:
        """响应压缩字段解压（原地）：GZ: 前缀 → base64 解码 + zlib 解压。"""
        for field in self._GZ_FIELDS:
            value = result.get(field)
            if isinstance(value, str) and value.startswith(self._GZ_PREFIX):
                result[field] = (
                    zlib.decompress(base64.b64decode(value[len(self._GZ_PREFIX):]))
                    .decode("utf-8")
                )

    def _update_cache_state(self, task_id: str, result: dict[str, Any]) -> None:
        """根据 bridge 返回的 cacheHit 字段更新本地 _cache_tasks。"""
        # F5：响应解压单点覆盖（persistent/respawn/one-shot 三条路径的
        # result 都经此处，解码必须先于缓存消费与返回）。
        self._decode_gzip_fields(result)
        if not task_id:
            return
        # 仅持久模式可标记缓存：one-shot 每次都是新进程（无 BoxCache），
        # 若标记会导致后续调用省略 data，bridge 用空盒覆盖真实状态。
        # （潜伏 bug：此前验证链全部跑 persistent 模式未暴露。）
        if not self._use_persistent:
            return
        # P2-1 关键配套：bridge 开启 LRU/TTL 逐出后，cacheHit=false 也可能
        # 是「曾被缓存但已被逐出」——按响应 cacheHit 判定（bridge 真缓存了
        # 才允许后续省略 data），逐出后自动回退全量传输。
        if result.get("cacheHit"):
            self._cache_tasks.add(task_id)


class FileStore:
    def __init__(
        self,
        root: str | Path | None = None,
        passphrase: str | None = None,
    ) -> None:
        self.root = Path(root) if root is not None else default_root()
        # 加密上下文：passphrase 缺省取 LOOMBOX_KEY；bridge 惰性创建（加密盒
        # 的加解密/KDF 都走 native bridge 的同一条 MoonBit 实现）。
        self.passphrase = passphrase if passphrase is not None else default_passphrase()
        self._crypto_bridge: Bridge | None = None
        self._crypto: BridgeCrypto | None = None
        # 写路径热缓存（perf：逐条 append 单元 1000 次写入，路径构造 +
        # 目录探测 + 锁文件 open/close 是 Python 侧前三开销）：
        #   _task_dirs    task → 已 quote 的目录 Path（免每次 quote+Path 拼接）
        #   _lock_handles task → 常驻锁文件句柄（免每次 open/close）
        #   _write_locks  task → 进程内互斥锁（flock 为进程级，同 fd 不互斥，
        #                  同进程多线程写同一盒需线程锁补齐）
        # _lock_handles 上限 _LOCK_HANDLE_MAX：盒数极多时按插入序淘汰最旧，
        # 避免 fd 耗尽（淘汰后重新 open，flock 语义不变）。
        self._task_dirs: dict[str, Path] = {}
        self._lock_handles: dict[str, Any] = {}
        self._write_locks: dict[str, threading.Lock] = {}
        self._lock_handle_order: list[str] = []

    # ── 加密（encryptBox）内部设施 ──────────────────────────────

    def attach_crypto_bridge(self, bridge: Bridge) -> None:
        """复用调用方已有的 bridge 实例，避免双常驻进程。"""
        self._crypto_bridge = bridge
        self._crypto = None

    def _ensure_crypto(self) -> BridgeCrypto:
        if self._crypto is None:
            bridge = self._crypto_bridge or Bridge()
            self._crypto_bridge = bridge
            self._crypto = BridgeCrypto(bridge)
        return self._crypto

    def _encryption_meta(self, task: str) -> dict[str, Any] | None:
        """box.json 里的 encryption 配置；明文盒返回 None。"""
        path = self.metadata_path(task)
        if not path.exists():
            return None
        try:
            meta = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return None
        return meta.get("encryption")

    def _new_encryption_meta(self, iterations: int | None = None) -> dict[str, Any]:
        return {
            "scheme": ENC_SCHEME,
            "algo": ENC_ALGO,
            "kdf": ENC_KDF,
            "salt": os.urandom(16).hex(),
            "iterations": iterations or default_kdf_iterations(),
        }

    def _require_key(self, task: str, enc_meta: dict[str, Any]) -> str:
        if not self.passphrase:
            raise LoomError(
                "E_KEY_REQUIRED",
                f"box {task!r} is encrypted; set LOOMBOX_KEY or pass passphrase",
            )
        return self._ensure_crypto().key_for(
            self.passphrase, enc_meta["salt"], int(enc_meta.get("iterations", DEFAULT_KDF_ITERATIONS))
        )

    @staticmethod
    def _aad(task: str, kind: str) -> str:
        # AAD 绑定盒身份与文件类型：防止密文行/文件跨盒、跨文件移植。
        return f"{task}:{kind}"

    @staticmethod
    def _looks_encrypted(text: str) -> bool:
        return text.startswith(f"{ENC_SCHEME} ") or text.startswith("ENC1:")

    def snapshot_anchor(self, task: str) -> tuple[int, int] | None:
        """box.snapshot 头部锚（O(头) 读取，不解密 payload）：(clock, count)。

        P1 计数锚：clock 数值无法区分「同 clock 不同 author」的并发事件
        （executor#2 与 planner#2 同 clock=2）——快照直载按 clock 判同步
        会丢同 clock 的事件。事件计数严格单调（每事件 +1）作第二锚。
        明文快照读 LOOMDB1 的 clock|/count| 行；加密快照读 LOOMBOX-ENC1
        容器 JSON 头的 clock 字段（count 由 events.jsonl 行数对照）；
        解析失败返回 None（回退全量）。"""
        path = self.snapshot_path(task)
        if not path.exists():
            return None
        try:
            with open(path, encoding="utf-8") as handle:
                head = handle.readline()
                if head.startswith(f"{ENC_SCHEME} "):
                    meta = json.loads(head.split(" ", 1)[1])
                    value = int(meta.get("clock", -1))
                    if value < 0:
                        return None
                    # P2 计数锚：新容器头带 count（快照事件数）；存量容器无
                    # 此字段 → -1（调用方按「未知」走 clock 对照/保守回退）。
                    count = int(meta.get("count", -1))
                    return (value, count)
                handle.readline()  # task|
                line = handle.readline()
                clock = None
                count = -1
                while line.startswith("template|") or line.startswith("clock|") or line.startswith("count|"):
                    if line.startswith("clock|"):
                        clock = int(line.strip().split("|", 1)[1])
                    elif line.startswith("count|"):
                        count = int(line.strip().split("|", 1)[1])
                    line = handle.readline()
                if clock is None:
                    return None
                return (clock, count)
        except (OSError, json.JSONDecodeError, ValueError):
            return None
        return None

    def events_line_count(self, task: str, lines: list[str] | None = None) -> int | None:
        """events.jsonl 事件行数（P1 计数锚，行数严格单调：每事件 +1）。

        lines：调用方已读出的非空事件行——传入则免一次全文件读（_data()
        单次读复用路径）。
        """
        if lines is not None:
            return len(lines)
        path = self.events_path(task)
        if not path.exists():
            return None
        return len([line for line in path.read_text(encoding="utf-8").splitlines() if line.strip()])

    def fingerprint_path(self, task: str) -> Path:
        """快照前缀指纹锚 sidecar：保存快照时 events.jsonl 前 snap_count 行
        的 sha256（{"count": N, "digest": "sha256hex"}）。

        P1 计数锚只比行数，等行数篡改（改值不改行）在两条快照消费路径上
        都会被静默遮蔽：同步态直载整份旧快照；落后组合态信任「events 前
        snap_count 行 == 快照内容」只拼 delta。前缀指纹锚定快照所覆盖的
        事件区间——锚不符 = 快照前缀被篡改/替换 → 回退 events.jsonl 全量
        重放（事件日志是唯一真相源）。SDK 正常追加只改前缀之后的行，锚
        保持相符（P0-c 落后窗口组合优化不受影响）。"""
        return self.task_dir(task) / "box.fingerprint"

    def write_snapshot_prefix_fingerprint(self, task: str, snap_count: int) -> None:
        """锚定 events.jsonl 前 snap_count 行的内容摘要（须与快照写同锁）。"""
        if snap_count <= 0:
            return
        path = self.events_path(task)
        if not path.exists():
            return
        lines = [l for l in path.read_text(encoding="utf-8").splitlines() if l.strip()]
        digest = _prefix_digest(lines, snap_count)
        self._write_atomic(
            self.fingerprint_path(task),
            json.dumps({"count": snap_count, "digest": digest}) + "\n",
        )

    def snapshot_prefix_matches(self, task: str, lines: list[str] | None = None) -> bool:
        """快照前缀可否信任：锚缺失（存量盒）或 events.jsonl 缺失（快照是
        唯一恢复源）→ True（保守旧语义）；前缀摘要不符 → False。

        lines：调用方已读出的非空事件行——传入则免一次全文件读（_data()
        单次读复用路径）。摘要比对语义不变。
        """
        path = self.fingerprint_path(task)
        if not path.exists():
            return True
        events = self.events_path(task)
        if not events.exists():
            return True
        try:
            meta = json.loads(path.read_text(encoding="utf-8"))
            count = int(meta["count"])
            expected = str(meta["digest"])
            if count <= 0:
                return True
            if lines is None:
                lines = [
                    l for l in events.read_text(encoding="utf-8").splitlines() if l.strip()
                ]
            if len(lines) < count:
                return False
            actual = _prefix_digest(lines, count)
        except (OSError, json.JSONDecodeError, KeyError, ValueError):
            return True
        return actual == expected

    @staticmethod
    def _extract_event_clock(line: str) -> int | None:
        """事件 JSON 行内 clock 快速提取（子串定位，免完整 JSON 解析）。"""
        marker = '"clock":'
        idx = line.find(marker)
        if idx < 0:
            marker = '"clock": '
            idx = line.find(marker)
            if idx < 0:
                return None
        start = idx + len(marker)
        end = start
        while end < len(line) and (line[end].isdigit()):
            end += 1
        if end == start:
            return None
        try:
            return int(line[start:end])
        except ValueError:
            return None

    def index_path(self, task: str) -> Path:
        """旧 box.index 文件路径（P0-e 遗留）——盒清理时顺带删除残留文件，
        不再写入（C10：JSON 通道索引持久化已移除，见 open 注释）。"""
        return self.task_dir(task) / "box.index"

    # C10：P0-e 的 box.index 持久化（write_index/read_index/index_path）已
    # 移除——JSON 通道索引注入实测负优化（见 open 注释）；内核 import_box
    # 的 warm_derived_indexes 在冷启动反序列化收尾内存构建全部读路径索引。
    # 旧盒残留的 box.index 文件不再被读写，无害。

    def events_tail_clock(self, task: str) -> int | None:
        """events.jsonl 尾行事件 clock（尾部 8KB seek，O(尾块)）。"""
        path = self.events_path(task)
        if not path.exists():
            return None
        size = path.stat().st_size
        if size == 0:
            return 0
        # P1 教训：大事件（单条 JSON 行可 >10KB）下尾 8KB 可能整段落在
        # object 值内部（0 个完整事件行）→ 提取 None。加大到 64KB 覆盖
        # 多个完整事件行。
        with open(path, encoding="utf-8") as handle:
            handle.seek(max(0, size - 65536))
            tail = handle.read()
        lines = [line for line in tail.splitlines() if line.strip()]
        if not lines:
            return None
        clock = self._extract_event_clock(lines[-1])
        return clock

    @staticmethod
    def _write_atomic(path: Path, content: str) -> None:
        """先写临时文件再原子替换：转换途中崩溃不会破坏原文件。"""
        tmp = path.with_suffix(path.suffix + ".tmp-enc")
        tmp.write_text(content, encoding="utf-8")
        os.replace(tmp, path)

    @contextmanager
    def _task_lock(self, task: str) -> Iterator[None]:
        """H1 跨进程写锁：包住单盒的读-改-写周期，防止两进程并发写同一
        events.jsonl 产生半截行/丢事件。

        锁载体为 task_dir 下的 `.loombox.lock` 文件（flock 关联打开的文件
        描述符，进程退出/崩溃自动释放——无需人工 unlock，崩溃安全）。
        POSIX 用 `fcntl.flock(LOCK_EX)` 阻塞式排他锁；Windows（无 fcntl）
        退化为无操作（维持单进程独占假设）。锁不跨网络文件系统保证。

        性能（perf：逐条 append 单元 1000 次写入）：锁文件句柄常驻复用，
        免每次 open/close；目录存在性改由 open 的 FileNotFoundError 隐式
        判定，免每次 mkdir syscall（目录被外部删除后 open 失败 → 重建
        目录与句柄，自愈）。flock 语义不变：同一 fd 重复 LOCK_EX 重入
        不阻塞，不同 fd 之间仍互斥（跨进程互斥由不同 fd 保证）。
        进程内多线程写同一盒由 _write_locks 线程锁串行——flock 是进程级
        锁，同 fd 不提供线程间互斥。
        """
        if not _HAS_FCNTL:
            yield
            return
        handle = self._lock_handle(task)
        local_lock = self._local_write_lock(task)
        local_lock.acquire()
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
            try:
                yield
            finally:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        finally:
            local_lock.release()

    def _lock_handle(self, task: str) -> Any:
        """取（并缓存）该盒的常驻锁文件句柄；句柄失效时重新打开。

        失效判定含 **inode 比对**：目录被外部删除重建后，缓存句柄仍指向
        旧 inode（已 unlink），此时 flock 落在旧 inode 上，与新进程的锁
        互不相干——H1 跨进程互斥保证会被静默削弱。比对 lock 文件当前
        inode 与句柄 inode，不一致即重开（恢复跨进程互斥）。仅在目录
        未被动过时命中快路径（2 次 stat）。
        """
        handle = self._lock_handles.get(task)
        if handle is not None:
            try:
                fd_ino = os.fstat(handle.fileno()).st_ino
                path_ino = os.stat(self.task_dir(task) / ".loombox.lock").st_ino
                if fd_ino == path_ino:
                    return handle
            except OSError:
                pass
            self._lock_handles.pop(task, None)
            try:
                handle.close()
            except OSError:
                pass
        directory = self.task_dir(task)
        lock_path = directory / ".loombox.lock"
        try:
            handle = open(lock_path, "a+")
        except FileNotFoundError:
            directory.mkdir(parents=True, exist_ok=True)
            handle = open(lock_path, "a+")
        self._lock_handles[task] = handle
        self._lock_handle_order.append(task)
        # fd 上限保护：盒数极多时淘汰最旧句柄（淘汰后按需重开，语义不变）
        while len(self._lock_handle_order) > _LOCK_HANDLE_MAX:
            oldest = self._lock_handle_order.pop(0)
            stale = self._lock_handles.pop(oldest, None)
            if stale is not None:
                try:
                    stale.close()
                except OSError:
                    pass
        return handle

    def _local_write_lock(self, task: str) -> threading.Lock:
        lock = self._write_locks.get(task)
        if lock is None:
            lock = threading.Lock()
            self._write_locks[task] = lock
        return lock

    def _set_metadata(self, task: str, meta: dict[str, Any]) -> None:
        self._write_atomic(
            self.metadata_path(task), json.dumps(meta, indent=2) + "\n"
        )

    # ── 路径 ────────────────────────────────────────────────────

    def task_dir(self, task: str) -> Path:
        if not task or task in (".", ".."):
            raise LoomError("E_INVALID_ARGUMENT", f"invalid task name: {task}")
        cached = self._task_dirs.get(task)
        if cached is not None:
            return cached
        directory = self.root / urllib.parse.quote(task, safe="")
        self._task_dirs[task] = directory
        return directory

    def events_path(self, task: str) -> Path:
        return self.task_dir(task) / "events.jsonl"

    def checkpoint_path(self, task: str) -> Path:
        return self.task_dir(task) / "checkpoint.json"

    def checkpoint_events_path(self, task: str) -> Path:
        return self.task_dir(task) / "checkpoint.events.jsonl"

    def metadata_path(self, task: str) -> Path:
        return self.task_dir(task) / "box.json"

    def ivf_path(self, task: str) -> Path:
        """C6 向量索引持久化文件（IVF 索引 + 向量集指纹锚）——独立于
        三件套（派生缓存语义：锚不符/缺失由内核惰性重建兜底）。"""
        return self.task_dir(task) / "box.ivf"

    def create(self, task: str, agent: str, encrypt: bool = False) -> None:
        if not valid_agent_id(agent):
            raise LoomError("E_INVALID_AGENT_ID", repr(agent))
        directory = self.task_dir(task)
        if (directory / "box.json").exists():
            raise LoomError("E_BOX_EXISTS", task)
        if encrypt and not self.passphrase:
            raise LoomError(
                "E_KEY_REQUIRED", "create(encrypt=True) requires LOOMBOX_KEY or passphrase"
            )
        directory.mkdir(parents=True, exist_ok=True)
        meta: dict[str, Any] = {"task": task, "agent": agent}
        if encrypt:
            meta["encryption"] = self._new_encryption_meta()
        # D6：原子替换统一（create 新文件同目录 tmp + os.replace）
        self._write_atomic(
            directory / "box.json", json.dumps(meta, indent=2) + "\n"
        )
        self._write_atomic(directory / "events.jsonl", "")

    def metadata(self, task: str) -> dict[str, str]:
        path = self.metadata_path(task)
        if not path.exists():
            raise LoomError("E_TASK_NOT_FOUND", task)
        return json.loads(path.read_text(encoding="utf-8"))

    # ── 读写加解密挂钩（明文盒零开销直通）──────────────────────

    def _read_events(self, task: str, raw: str) -> str:
        enc = self._encryption_meta(task)
        if not enc:
            return raw
        if not raw.strip():
            return ""
        key = self._require_key(task, enc)
        return self._ensure_crypto().bridge.call(
            {
                "op": "decrypt_lines",
                "key": key,
                "aad": self._aad(task, "events"),
                "data": raw,
            }
        )["plainData"]

    def _write_events(self, task: str, events: str) -> str:
        enc = self._encryption_meta(task)
        if not enc:
            return events
        if not events.strip():
            return events
        key = self._require_key(task, enc)
        crypto = self._ensure_crypto()
        result = crypto.bridge.call(
            {
                "op": "encrypt_lines",
                "key": key,
                "nonceSeed": os.urandom(8).hex(),
                "aad": self._aad(task, "events"),
                "data": events,
            }
        )
        return result["cipherData"] + "\n"

    def events(self, task: str) -> str:
        path = self.events_path(task)
        if not path.exists():
            raise LoomError("E_TASK_NOT_FOUND", task)
        return self._read_events(task, path.read_text(encoding="utf-8"))

    def save_events(self, task: str, events: str) -> None:
        # D6：原子替换统一——全量覆盖写（旧 bridge 回退/降级路径）崩溃时
        # 不产生半截文件（与追加写 O(增量) 路径并存，后者由 A7 混沌测试
        # 的重开校验兜底）
        # H1：跨进程锁包住整个读-改-写周期。
        with self._task_lock(task):
            self._write_atomic(
                self.events_path(task), self._write_events(task, events)
            )

    def append_events(self, task: str, events: str) -> None:
        """追加写（协议 v2 O(增量) 路径）。加密盒逐行加密后追加。
        H1：跨进程锁包住追加，防两进程并发 append 行交错/丢事件。"""
        if not events.strip():
            return
        with self._task_lock(task):
            enc = self._encryption_meta(task)
            if not enc:
                with open(self.events_path(task), "a", encoding="utf-8") as handle:
                    handle.write(events)
                return
            key = self._require_key(task, enc)
            crypto = self._ensure_crypto()
            result = crypto.bridge.call(
                {
                    "op": "encrypt_lines",
                    "key": key,
                    "nonceSeed": os.urandom(8).hex(),
                    "aad": self._aad(task, "events"),
                    "data": events,
                }
            )
            with open(self.events_path(task), "a", encoding="utf-8") as handle:
                handle.write(result["cipherData"] + "\n")

    # ── 完整快照（含 base）持久化 ───────────────────────────────

    def snapshot_path(self, task: str) -> Path:
        return self.task_dir(task) / "box.snapshot"

    # ── D3 冷热分层：prefix 事件归档 ───────────────────────────

    def archive_path(self, task: str) -> Path:
        """compact 后 prefix 事件行归档（冷段事件本体，热查询不消费）。"""
        return self.task_dir(task) / "box.archive.jsonl"

    def append_archive(self, task: str, lines: list[str]) -> None:
        """归档 prefix 事件行（加密盒 encrypt_lines 一批包装后原子落盘）。"""
        if not lines:
            return
        body = "\n".join(lines) + "\n"
        enc = self._encryption_meta(task)
        if enc:
            key = self._require_key(task, enc)
            body = (
                self._ensure_crypto()
                .bridge.call(
                    {
                        "op": "encrypt_lines",
                        "key": key,
                        "nonceSeed": os.urandom(8).hex(),
                        "aad": self._aad(task, "archive"),
                        "data": body,
                    }
                )["cipherData"]
                + "\n"
            )
        existing = ""
        path = self.archive_path(task)
        if path.exists():
            existing = path.read_text(encoding="utf-8")
        self._write_atomic(path, existing + body)

    def read_archive(self, task: str) -> str:
        """读归档事件行（加密盒自动解密；不存在返回空串）——冷查询按需。"""
        path = self.archive_path(task)
        if not path.exists():
            return ""
        raw = path.read_text(encoding="utf-8")
        enc = self._encryption_meta(task)
        if not enc:
            return raw
        key = self._require_key(task, enc)
        return self._ensure_crypto().bridge.call(
            {
                "op": "decrypt_lines",
                "key": key,
                "aad": self._aad(task, "archive"),
                "data": raw,
            }
        )["plainData"]

    def has_snapshot(self, task: str) -> bool:
        return self.snapshot_path(task).exists()

    def snapshot(self, task: str) -> str:
        raw = self.snapshot_path(task).read_text(encoding="utf-8")
        enc = self._encryption_meta(task)
        if not enc:
            return raw
        key = self._require_key(task, enc)
        return self._ensure_crypto().bridge.call(
            {
                "op": "decrypt_text",
                "key": key,
                "aad": self._aad(task, "snapshot"),
                "data": raw,
            }
        )["plain"]

    def save_snapshot(self, task: str, snapshot: str | None) -> None:
        # H1：与 events 写同锁，避免快照写到一半时另一进程 append 造成
        # 快照/事件日志不一致窗口。
        with self._task_lock(task):
            self._save_snapshot_locked(task, snapshot)

    def _save_snapshot_locked(self, task: str, snapshot: str | None) -> None:
        if snapshot is None:
            # 无 compact 基座时 bridge 省略 snapshot；删除可能陈旧的旧文件，
            # 避免 _data() 误用过期快照（后续回退到 events.jsonl）。
            try:
                self.snapshot_path(task).unlink()
            except FileNotFoundError:
                pass
            try:
                self.fingerprint_path(task).unlink()
            except FileNotFoundError:
                pass
            return
        enc = self._encryption_meta(task)
        # 前缀指纹锚：快照覆盖的 event 行数（快照文本自身计数，密文分支
        # 同值——加密的是同一份文本）。须在加密改写前取值。
        snap_event_count = sum(
            1 for line in snapshot.splitlines() if line.startswith("event|")
        )
        if enc:
            key = self._require_key(task, enc)
            # P2 修复：容器头锚 = 快照文本自身的头 clock/count（P1 计数锚
            # 语义）。此前传 events.jsonl 行数当 clock，且 count 缺失使 P1
            # 计数锚对照失效（anchor count=-1 → 同步态直载旧快照丢尾部事件）。
            snap_clock = 0
            snap_count = -1
            for line in snapshot.splitlines():
                if line.startswith("clock|"):
                    snap_clock = int(line.strip().split("|", 1)[1])
                elif line.startswith("count|"):
                    snap_count = int(line.strip().split("|", 1)[1])
                    break
            snapshot = self._ensure_crypto().bridge.call(
                {
                    "op": "encrypt_text",
                    "key": key,
                    "nonce": os.urandom(12).hex(),
                    "aad": self._aad(task, "snapshot"),
                    "data": snapshot,
                    "clock": snap_clock,
                    "count": snap_count,
                }
            )["cipher"]
        # D6：原子替换统一——snapshot 全量覆盖（659KB 级）崩溃时不再产生
        # 半截快照（旧快照保留可回退）
        self._write_atomic(self.snapshot_path(task), snapshot)
        # 前缀指纹锚与快照同锁刷新：锚定快照覆盖的 events.jsonl 前缀内容，
        # 加载期等行数篡改/替换据此被检出（_data 守卫，同步态与组合态都拦）。
        self.write_snapshot_prefix_fingerprint(task, snap_event_count)

    # ── checkpoint 管理 ──────────────────────────────────────────

    def has_checkpoint(self, task: str) -> bool:
        return self.checkpoint_path(task).exists() and self.checkpoint_events_path(task).exists()

    def read_checkpoint(self, task: str) -> dict[str, Any]:
        """返回 checkpoint.json 的内容，或 raise E_NO_CHECKPOINT。"""
        path = self.checkpoint_path(task)
        if not path.exists():
            raise LoomError("E_NO_CHECKPOINT", task)
        raw = path.read_text(encoding="utf-8")
        enc = self._encryption_meta(task)
        if enc:
            key = self._require_key(task, enc)
            raw = self._ensure_crypto().bridge.call(
                {
                    "op": "decrypt_text",
                    "key": key,
                    "aad": self._aad(task, "checkpoint"),
                    "data": raw,
                }
            )["plain"]
        return json.loads(raw)

    def read_checkpoint_events(self, task: str) -> str:
        """checkpoint.events.jsonl 内容（加密盒自动解密）。"""
        raw = self.checkpoint_events_path(task).read_text(encoding="utf-8")
        enc = self._encryption_meta(task)
        if not enc:
            return raw
        key = self._require_key(task, enc)
        return self._ensure_crypto().bridge.call(
            {
                "op": "decrypt_lines",
                "key": key,
                "aad": self._aad(task, "checkpoint-events"),
                "data": raw,
            }
        )["plainData"]

    def delta_events(self, task: str) -> str:
        """返回 events.jsonl 中 clock > checkpoint.clock 的部分（JSONL 字符串）。
        若没有 checkpoint，返回完整 events。"""
        if not self.has_checkpoint(task):
            return self.events(task)
        cp = self.read_checkpoint(task)
        cp_clock: int = cp.get("clock", 0)
        delta_lines = [
            line for line in self.events(task).splitlines()
            if line.strip() and json.loads(line).get("clock", 0) > cp_clock
        ]
        return "\n".join(delta_lines)

    def write_checkpoint(self, task: str, clock: int, checkpoint_events: str,
                         state_hash: str | None = None) -> dict[str, Any]:
        """写 checkpoint.json + checkpoint.events.jsonl，返回 checkpoint dict。"""
        directory = self.task_dir(task)
        directory.mkdir(parents=True, exist_ok=True)
        cp = {
            "task": task,
            "clock": clock,
            "timestamp": int(os.path.getmtime(self.events_path(task))) if self.events_path(task).exists() else 0,
        }
        if state_hash:
            cp["stateHash"] = state_hash
        enc = self._encryption_meta(task)
        cp_text = json.dumps(cp, indent=2) + "\n"
        if enc:
            key = self._require_key(task, enc)
            crypto = self._ensure_crypto()
            cp_text = crypto.bridge.call(
                {
                    "op": "encrypt_text",
                    "key": key,
                    "nonce": os.urandom(12).hex(),
                    "aad": self._aad(task, "checkpoint"),
                    "data": cp_text,
                }
            )["cipher"]
            if checkpoint_events.strip():
                checkpoint_events = crypto.bridge.call(
                    {
                        "op": "encrypt_lines",
                        "key": key,
                        "nonceSeed": os.urandom(8).hex(),
                        "aad": self._aad(task, "checkpoint-events"),
                        "data": checkpoint_events,
                    }
                )["cipherData"] + "\n"
        # D6：原子替换统一——checkpoint 双文件各自原子（两文件的事务一致性
        # 属 D2 WAL 范畴；此处保证崩溃不产生半截单文件）
        self._write_atomic(self.checkpoint_path(task), cp_text)
        self._write_atomic(
            self.checkpoint_events_path(task), checkpoint_events
        )
        return cp

    def clear_checkpoint(self, task: str) -> None:
        for p in (self.checkpoint_path(task), self.checkpoint_events_path(task)):
            try:
                p.unlink()
            except FileNotFoundError:
                pass

    def list(self) -> list[dict[str, str]]:
        if not self.root.exists():
            return []
        boxes = []
        for path in sorted(self.root.iterdir()):
            meta = path / "box.json"
            if meta.is_file():
                boxes.append(json.loads(meta.read_text(encoding="utf-8")))
        return sorted(boxes, key=lambda item: item.get("task", ""))


class LoomBox:
    def __init__(
        self,
        store: FileStore,
        task: str,
        agent: str,
        bridge: Bridge,
    ) -> None:
        self.store = store
        self.task = task
        self.agent = agent
        self.bridge = bridge
        # P2：注册持久→one-shot 降级回调——降级后「cache hit 省略 data」的
        # 空串失效，按当前模式重算（_request_data 此刻回落真实数据），防止
        # one-shot 空 data 触发 bridge 空盒应答（事件 id 重分配撞车）。
        def _refresh_data_on_fallback(payload: dict[str, Any]) -> None:
            if payload.get("data") == "":
                payload["data"] = self._request_data()

        bridge._on_persistent_loss = _refresh_data_on_fallback
        # 事件缓存：避免每次 bridge.call 都读磁盘 + 传相同字符串
        self._events_cache: str | None = None
        # F3 外部写感知指纹（ino+size+mtime_ns 三元组，见 _disk_fingerprint）
        self._events_cache_fp: tuple[int, int, int] | None = None
        # D5 group commit：批模式增量缓冲（None = 非批模式）。批内 append
        # 事务合并为退出/flush 时一次落盘（高频写吞吐提升，p99 不劣化——
        # 单次 apply 延迟不变、批量端到端省 N-1 次 open/write/close 事务）。
        self._batch_buffer: list[str] | None = None
        # P0-d v4 节流：盘上 snapshot 的时钟（open 时读头、写 snapshot 后更新）。
        # apply/merge 请求透传 lastSnapshotClock，bridge 按增量阈值决定是否导出。
        self._last_snapshot_clock = self.store.snapshot_anchor(self.task)[0] if self.store.snapshot_anchor(self.task) else 0
        # C10：P0-e 的 JSON 通道索引持久化已移除——实测负优化（load_search_index
        # JSON 解析 10k hits 453ms > 内核惰性重建总和 ~110ms）。内核 import_box
        # 反序列化收尾 warm_derived_indexes 顺带内存构建全部读路径索引（首查零
        # 惰性抖动）；bridge 的 dump_search_index/load_search_index op 保留向后
        # 兼容但 SDK 不再调用。
        # C6：盘面 box.ivf 加载（锚不符/缺失静默跳过——内核惰性重建兜底），
        # 重开免 k-means 重建。
        self._load_ivf()

    # ── C6 向量持久化：IVF 索引随盒保存/重开免重建 ──

    def set_vector(self, vector_id: str, components: list[float]) -> dict[str, Any]:
        """写入向量（VectorSet 事件）并落盘 IVF 索引（索引随盒保存）。

        事件落盘（events.jsonl/compact bvec 段，P2-13）保证向量本体恢复；
        box.ivf 缓存 k-means 产物（向量集指纹锚绑定）——重开 load_ivf
        锚匹配即免 O(N·D·iters) 重建，锚不符由内核惰性重建兜底。"""
        result = self.apply(
            [{"op": "set_vector", "vectorId": vector_id, "components": components}]
        )
        self._save_ivf()
        return result

    def search_vectors(
        self,
        query: list[float],
        limit: int | None = None,
        nprobe: int | None = None,
    ) -> list[dict[str, Any]]:
        """盒内向量检索（C5：nprobe 缺省 = 精确暴力，提供 = IVF 近似）。"""
        payload: dict[str, Any] = {
            "op": "search_vectors",
            "taskId": self.task,
            "agentId": self.agent,
            "data": self._request_data(),
            "query": query,
        }
        if limit is not None:
            payload["limit"] = limit
        if nprobe is not None:
            payload["nprobe"] = nprobe
        result = self.bridge.call(payload)
        return result.get("hits") or []

    def _load_ivf(self) -> bool:
        """重开加载盘面 IVF 索引（内核锚校验；失败静默——惰性重建兜底）。"""
        path = self.store.ivf_path(self.task)
        if not path.exists():
            return False
        text = path.read_text(encoding="utf-8")
        try:
            result = self.bridge.call(
                {
                    "op": "load_ivf",
                    "taskId": self.task,
                    "agentId": self.agent,
                    "data": self._request_data(),
                    "ivf": text,
                }
            )
            return bool(result.get("loaded"))
        except LoomError:
            return False  # 旧 bridge 无 load_ivf op——惰性重建兜底

    def _save_ivf(self) -> None:
        """dump IVF 索引落盘（写后保存；失败静默——缓存语义，重开惰性重建兜底）。"""
        try:
            result = self.bridge.call(
                {
                    "op": "dump_ivf",
                    "taskId": self.task,
                    "agentId": self.agent,
                    "data": self._request_data(),
                }
            )
            self.store._write_atomic(
                self.store.ivf_path(self.task), result.get("ivf", "")
            )
        except LoomError:
            pass

    @classmethod
    def create(
        cls,
        task: str,
        agent: str = DEFAULT_AGENT,
        root: str | Path | None = None,
        bridge: Bridge | None = None,
        encrypt: bool = False,
        passphrase: str | None = None,
    ) -> "LoomBox":
        store = FileStore(root, passphrase=passphrase)
        store.create(task, agent, encrypt=encrypt)
        resolved_bridge = bridge or Bridge()
        store.attach_crypto_bridge(resolved_bridge)
        return cls(store, task, agent, resolved_bridge)

    @classmethod
    def open(
        cls,
        task: str,
        agent: str | None = None,
        root: str | Path | None = None,
        bridge: Bridge | None = None,
        passphrase: str | None = None,
    ) -> "LoomBox":
        store = FileStore(root, passphrase=passphrase)
        meta = store.metadata(task)
        resolved_bridge = bridge or Bridge()
        store.attach_crypto_bridge(resolved_bridge)
        return cls(store, task, agent or meta.get("agent", DEFAULT_AGENT), resolved_bridge)

    @classmethod
    def list(
        cls,
        root: str | Path | None = None,
    ) -> list[dict[str, str]]:
        return FileStore(root).list()

    @property
    def events_path(self) -> Path:
        return self.store.events_path(self.task)

    def _disk_fingerprint(self) -> tuple[int, int, int] | None:
        """F3 外部写入感知指纹：(st_ino, st_size, st_mtime_ns) 三元组。

        纯 mtime 检测的同秒盲区（mtime 粒度受限的文件系统上，同秒追加
        mtime 不变 → 缓存误复用/bridge cache-hit 冻结旧态）由 size 变化
        捕捉；原地等长覆盖由 mtime_ns 纳秒精度捕捉；临时文件替换盘面
        （D6 原子写 tmp+rename 路径）由 ino 捕捉。FileNotFoundError =
        盘面不存在 → None（未知态，不误判新鲜度）。"""
        try:
            stat = self.events_path.stat()
        except FileNotFoundError:
            return None
        return (stat.st_ino, stat.st_size, stat.st_mtime_ns)

    def events(self) -> str:
        """带缓存：同文件指纹（ino+size+mtime_ns）未变则复用内存中的
        events 字符串。加密盒经 FileStore.events 自动解密（缓存的是明文）。"""
        fp = self._disk_fingerprint()
        if self._events_cache is not None and fp == self._events_cache_fp:
            return self._events_cache
        self._events_cache = self.store.events(self.task)
        self._events_cache_fp = fp
        return self._events_cache

    def _invalidate_events_cache(self) -> None:
        """写操作后：缓存置空，下次读自动同步磁盘。"""
        self._events_cache = None
        self._events_cache_fp = None

    def _data(self) -> str:
        """传给 bridge 的加载数据：优先完整快照（含 base），回退事件 JSONL。

        P0-c 断电一致性：append（events.jsonl）落盘后 snapshot 尚未重写的
        崩溃窗口内，快照时钟落后于事件日志——此时回退 events.jsonl 全量
        （v2 路径，慢但正确），宁可慢不可丢事件。

        快照前缀指纹守卫（两条消费路径共用的闸门）：快照覆盖的 events
        前缀与锚摘要不符（等行数篡改/外部替换盘面）→ 快照不可信，整体
        回退 events.jsonl 全量重放——同步态直载与落后组合态都会静默遮蔽
        前缀内的篡改内容。SDK 正常追加只落在前缀之后，锚保持相符，
        P0-c 组合优化不受影响；锚缺失（存量盒）保持旧语义。

        性能（perf：10k 盒 _data() 曾把 events.jsonl 读 4 遍——前缀锚校验
        / 行数统计 / delta 提取各读一次，回退路径再读一次）：改为单次
        读取后复用同一份文本与行列表，语义不变。"""
        # 单次读复用：events_text/events_lines 至多读一次盘面。
        events_text: str | None = None
        events_lines: list[str] | None = None

        def load_events() -> tuple[str, list[str]]:
            nonlocal events_text, events_lines
            if events_text is None:
                events_text = self.events()
                events_lines = [l for l in events_text.splitlines() if l.strip()]
            return events_text, events_lines  # type: ignore[return-value]

        if self.store.has_snapshot(self.task):
            # 前缀锚校验需要前缀行 → 先单次读出 events.jsonl（盘上不存在
            # 时保持旧语义：前缀锚视为可信，快照是唯一恢复源）。
            events_path = self.store.events_path(self.task)
            if events_path.exists():
                events_text, events_lines = load_events()
            else:
                events_text, events_lines = None, None
            if not self.store.snapshot_prefix_matches(self.task, events_lines):
                return events_text if events_text is not None else self.events()
            anchor = self.store.snapshot_anchor(self.task)
            ev_count = self.store.events_line_count(self.task, events_lines)
            if anchor is None:
                return load_events()[0]
            snap_clock, snap_count = anchor
            # 落后检测：count>=0 用 P1 计数锚（严格单调）；count<0（存量
            # 加密容器无 count 字段/旧版快照）退化为 clock 对照——clock 与
            # 行数在无 base 盒上等价，多 agent 同 clock 并发的盲区由旧 P0-c
            # 语义承担（存量兼容），新容器恢复计数锚后消除。
            if snap_count >= 0:
                behind = ev_count is not None and ev_count != snap_count
            else:
                behind = ev_count is not None and ev_count != snap_clock
            if behind:
                # P1 计数锚（严格单调）：events.jsonl 行数 != 快照 count 即
                # 落后（含「同 clock 不同 author」并发事件——clock 数值的
                # 盲区，executor#2 与 planner#2 同 clock=2 曾致快照直载丢
                # 事件）。P0-d v4 组合 data：明文盒拼 snapshot+delta（bridge
                # 按行首切分：event| 管道行 vs { 开头的 JSONL 行，delta 增量
                # apply）。加密盒容器不可拼接 → 回退 events 全量（慢但正确）。
                snap_path = self.store.snapshot_path(self.task)
                head = snap_path.open(encoding="utf-8").readline()
                if head.startswith(f"{ENC_SCHEME} "):
                    return load_events()[0]
                snapshot_text = snap_path.read_text(encoding="utf-8")
                snap_event_count = sum(
                    1 for line in snapshot_text.splitlines() if line.startswith("event|")
                )
                delta_lines = load_events()[1][snap_event_count:]
                if delta_lines:
                    return snapshot_text + "\n" + "\n".join(delta_lines)
                return snapshot_text
            # 同步态：前缀锚相符 → v4 直载快照（锚一致，快照含全部事件）
            return self.store.snapshot(self.task)
        return load_events()[0]

    def _request_data(self) -> str:
        """构造请求时的 data。

        bridge 持久进程已缓存该 box（且非 reload）时直接返回空串：
        bridge 的 cache hit 完全忽略 data，读取整份快照只是无谓的磁盘 IO。
        cache miss / 非持久模式 / 进程重启后一律回退到真实数据。

        P2-14 盘面新鲜度检测：events.jsonl 指纹变化（F3 ino+size+mtime_ns
        三元组，替换纯 mtime——同秒写入漏检）= 外部进程（其他机器/探针/
        另一 SDK 实例）更新了盘面——cache 标记失准时 bridge cache-hit
        忽略 data 会冻结旧状态（daemon 冻结同源变体），O(1) 指纹检测触发
        invalidate（reload 通道）+ 返回 fresh data——自愈闭环。指纹 None
        （本地写后缓存失效标记/盘面不存在）视为未知，首次请求记录不触发。"""
        if self.bridge.is_cached(self.task):
            fp = self._disk_fingerprint()
            if self._events_cache_fp is not None and fp is not None and fp != self._events_cache_fp:
                self.bridge.invalidate(self.task)
                return self._data()
            self._events_cache_fp = fp
            return ""
        return self._data()

    def profile(self, reset: bool = False) -> dict[str, Any]:
        """内核 profiler 报告：{"stage": {"calls": N, "elapsedMs": M}, ...}
        （elapsed 降序）。LOOMBOX_PROFILE=1 时 bridge 进程才埋点，未开启时
        各阶段表为空 {}。旧 bridge（无 profile op）也返回 {}。
        阶段：rebuild / canonical / sha256 / index.build / index.upsert /
        index.patch；嵌套口径（rebuild 内的 canonical/sha256 双计入）。
        reset=True 读后清零累计表。"""
        try:
            result = self.bridge.call({"op": "profile", "reset": reset})
        except LoomError:
            return {}  # 旧 bridge 无 profile op
        return json.loads(result.get("profile", "{}"))

    def state_hash(self) -> str:
        result = self.bridge.call(
            {"op": "state_hash", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )
        return result["stateHash"]

    def subscribe(self, callback: Any, interval: float = 1.0) -> "Subscription":
        """H5 订阅与变更通知。后台线程以 interval 秒轮询本盒 stateHash，
        一旦检测到 stateHash 变化（别的进程/作者写入），立即调用
        callback(task_id, new_state_hash)。返回 Subscription 句柄，调
        .stop() 停止轮询。

        典型用法：
            sub = box.subscribe(lambda task, h: print(f"{task} changed: {h}"))
            ...  # 后台自动检测
            sub.stop()

        纯 SDK 层实现（基于 state_hash 轮询 + 变化检测），不改内核/bridge，
        零 stateHash 影响。"""
        import threading

        state = {"hash": self.state_hash(), "stop": False}

        def loop() -> None:
            while not state["stop"]:
                time.sleep(interval)
                try:
                    new_hash = self.state_hash()
                except Exception:
                    continue  # bridge 抖动——下一轮重试
                if new_hash != state["hash"]:
                    state["hash"] = new_hash
                    try:
                        callback(self.task, new_hash)
                    except Exception:
                        pass  # 回调异常不中断订阅
                if state["stop"]:
                    break

        thread = threading.Thread(target=loop, daemon=True)
        thread.start()
        return Subscription(state, thread)

    def _apply(
        self,
        ops: list[dict[str, Any]],
        force_data: bool = False,
        expected_vector: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        # P1 发现：bridge persistent 模式的 stdio read_until 对超大 request
        # 行（~36KB，约 500 ops 嵌 argv）会静默退出（moonbitlang/async
        # 包行为）——SDK 端分片规避，规避大 payload。
        # P2 更新：moonc 20261207 后阈值进一步收紧（~6KB request/响应 ≈
        # 80 ops 短值），bridge 侧 LineBuf 字节级读行后残余的 ops 处理与
        # stdio 交互崩点仍在——分片降到 50 ops/批（request ~3.7KB、响应
        # ~12KB，全部落在实测安全区），大批量场景由降级兜底（正确性优先）。
        # H2 乐观并发：expected_vector 仅在首批带上（写前校验一次即可）。
        results: list[dict[str, Any]] = []
        for start in range(0, len(ops), 50):
            results.append(
                self._apply_chunk(
                    ops[start:start + 50],
                    force_data=force_data,
                    expected_vector=expected_vector if start == 0 else None,
                )
            )
        return results[-1] if results else {"ok": True, "appendedEvents": "", "eventCount": self.store.events_tail_clock(self.task) or 0}

    def _apply_chunk(
        self,
        ops: list[dict[str, Any]],
        force_data: bool = False,
        expected_vector: list[dict[str, Any]] | None = None,
    ) -> dict[str, Any]:
        # D5：请求前记录 SDK 侧驻留判断——was_cached=true 时 data 走 cached
        # 快路径（空串），若响应 cacheHit=false（真 miss：逐出/降级窗口），
        # bridge 从空串重载空盒 → 批内增量全丢（冻结）。响应侧防线据此触发。
        was_cached = self.bridge.is_cached(self.task)
        payload = {
            "op": "apply",
            "taskId": self.task,
            "agentId": self.agent,
            "data": self._request_data(),
            "ops": ops,
            "lastSnapshotClock": self._last_snapshot_clock,
                # P2-4 stateHash 延迟化：SDK 写路径不消费 apply 响应里的
                # stateHash——传 omitStateHash 跳过内核每次 apply 的
                # canonical+sha256 全量重算（逐条 append O(n²) 根因，
                # profiler 实证占 bridge CPU ~68-129%）。需要指纹时显式
                # 调 state_hash()（一次 O(n) 而非每写 O(n)）。
                "omitStateHash": True,
        }
        if expected_vector is not None:
            payload["expectedVersionVector"] = expected_vector
        result = self.bridge.call(payload)
        appended = result.get("appendedEvents")
        if appended is not None:
            # 协议 v2：bridge 只回传本次新增事件 → 追加写本地 events.jsonl，O(增量)，
            # 避免全量覆盖写盘 O(N²)。写入内容与 bridge 的 store 尾部严格一致。
            # 加密盒：append_events 内逐行加密（每批独立 nonce seed）。
            # D5：批模式增量缓冲（退出/flush 时一次落盘）。
            if appended:
                if self._batch_buffer is not None:
                    self._batch_buffer.append(appended)
                else:
                    self.store.append_events(self.task, appended)
            # 缓存置空：下次 _data() 按需从磁盘读取（bridge cache 命中时不读）
            self._events_cache = None
            self._events_cache_fp = None
        else:
            # 旧 bridge：回退全量覆盖
            self.store.save_events(self.task, result["events"])
            self._events_cache = result["events"]
            self._events_cache_fp = self._disk_fingerprint()
        # P0-d v4 节流：bridge 按阈值决定是否带 snapshot（base/template 盒
        # 必带）；未带时盘上 snapshot 保留旧版，落后窗口由 _data() 的组合
        # data（明文盒）/落后回退兜底。
        if result.get("snapshot") is not None:
            self.store.save_snapshot(self.task, result.get("snapshot"))
            tail = self.store.events_tail_clock(self.task) or 0
            # D5 批模式：增量未落盘 → 盘面 tail clock 不变 → 锚卡死旧值会让
            # bridge 判定差值持续超阈值 → 每 apply 都导出 O(N) 全量快照
            # （实测吞吐反转）。锚计入缓冲行数（clock≈行数的单 agent 语义，
            # 多 agent 时偏保守——节流是性能启发，正确性无损）。
            if self._batch_buffer is not None:
                tail += sum(
                    len([l for l in b.splitlines() if l.strip()])
                    for b in self._batch_buffer
                )
            self._last_snapshot_clock = tail
            # C10：P0-e 的 JSON 索引固化已移除（实测负优化，见 open 注释）——
            # 冷启动由内核 import_box 的 warm_derived_indexes 兜底。
        # D5 响应侧防线：was_cached=true（SDK 认为驻留、data 走空串快路径）
        # 却收到 cacheHit=false（真 miss：LRU/TTL 逐出、持久降级窗口）——
        # bridge 已从空串重载空盒，批内增量全丢。落盘缓冲使盘面成真值 +
        # invalidate 强制下次请求走 fresh data 重载完整态（_data() 落后
        # 分支组合快照+盘面 delta），批内继续缓冲。
        # was_cached=false（首次 load/重载）的 cacheHit=false 是正常形态，
        # data 本就是请求时真值，不触发防线（否则把驻留盒踢掉造成每次
        # 重载的合并失效死循环）。
        if (
            self._batch_buffer is not None
            and was_cached
            and not result.get("cacheHit")
        ):
            self._flush_batch()
            self.bridge.invalidate(self.task)
        return result

    def set(self, field: str, value: str) -> dict[str, Any]:
        return self._apply([{"op": "set_task", "field": field, "value": value}])

    def fact(
        self,
        subject: str,
        predicate: str,
        obj: str,
        source: str | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "put_fact",
            "subject": subject,
            "predicate": predicate,
            "object": obj,
        }
        if source:
            op["source"] = source
        return self._apply([op])

    def observe(
        self,
        tool: str,
        status: str,
        summary: str,
        output_ref: str | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "add_observation",
            "tool": tool,
            "status": status,
            "summary": summary,
        }
        if output_ref:
            op["outputRef"] = output_ref
        return self._apply([op])

    def decide(
        self,
        question: str,
        choice: str,
        rationale: str,
        supersedes: str | None = None,
        depends_on: list[str] | None = None,
    ) -> dict[str, Any]:
        op: dict[str, Any] = {
            "op": "add_decision",
            "question": question,
            "choice": choice,
            "rationale": rationale,
        }
        if supersedes:
            op["supersedes"] = supersedes
        if depends_on:
            op["dependsOn"] = depends_on
        return self._apply([op])

    def artifact(self, name: str, uri: str, content_hash: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "add_artifact", "name": name, "uri": uri, "contentHash": content_hash}]
        )

    def retract_fact(self, subject: str, predicate: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "retract_fact", "subject": subject, "predicate": predicate}]
        )

    def retract_observation(self, observation_id: str) -> dict[str, Any]:
        return self._apply(
            [{"op": "retract_observation", "observationId": observation_id}]
        )

    def retract_artifact(self, artifact_id: str) -> dict[str, Any]:
        return self._apply([{"op": "retract_artifact", "artifactId": artifact_id}])

    def retract_decision(self, decision_id: str) -> dict[str, Any]:
        return self._apply([{"op": "retract_decision", "decisionId": decision_id}])

    def clear_field(self, field: str) -> dict[str, Any]:
        return self._apply([{"op": "clear_task_field", "field": field}])

    def policy(self, key: str, value: str, enabled: bool = True, scope: str = "box") -> dict[str, Any]:
        return self._apply(
            [{"op": "set_policy", "key": key, "value": value, "enabled": enabled, "scope": scope}]
        )

    def permission(self, agent: str, access: str) -> dict[str, Any]:
        return self._apply([{"op": "set_permission", "agent": agent, "access": access}])

    def sensitive(self, field: str, sensitive: bool = True) -> dict[str, Any]:
        return self._apply([{"op": "set_sensitive", "field": field, "sensitive": bool(sensitive)}])

    def visibility(self, field: str, agent: str, visible: bool = True) -> dict[str, Any]:
        return self._apply(
            [{"op": "set_field_visibility", "field": field, "agent": agent, "visible": bool(visible)}]
        )

    def context(
        self,
        agent: str | None = None,
        view: str | None = None,
        as_of: str | None = None,
        sort: str | None = None,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = {
            "op": "context",
            "taskId": self.task,
            "agentId": agent or self.agent,
            "data": self._request_data(),
        }
        if view:
            payload["view"] = view
        if as_of:
            payload["asOf"] = as_of
        if sort:
            payload["sort"] = sort
        return self.bridge.call(payload)["context"]

    def why(self, field: str) -> dict[str, Any]:
        return self.bridge.call(
            {"op": "why", "taskId": self.task, "agentId": self.agent, "data": self._request_data(), "field": field}
        )["why"]

    def next_actions(self, agent: str | None = None) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "next", "taskId": self.task, "agentId": agent or self.agent, "data": self._request_data()}
        )["actions"]

    def health(self) -> dict[str, Any]:
        return self.bridge.call(
            {"op": "health", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["health"]

    def check(self) -> dict[str, Any]:
        return self.health()

    def timeline(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "timeline", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["timeline"]

    def causal(self) -> list[dict[str, Any]]:
        return self.bridge.call(
            {"op": "causal", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["edges"]

    def audit(self) -> str:
        return self.bridge.call(
            {"op": "audit", "taskId": self.task, "agentId": self.agent, "data": self._request_data()}
        )["audit"]

    def security_audit(self) -> list[dict[str, Any]]:
        """G6：安全审计日志。返回结构化审计轨迹（list[dict]），每条
        {who, clock, eventId, action, target, detail}——记录权限/字段可见性/
        敏感标记/脱敏策略/seal/policy 等安全敏感动作。纯派生视图，不改
        stateHash。"""
        import json

        raw = self.bridge.call(
            {
                "op": "security_audit",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
            }
        )["entries"]
        return json.loads(raw)

    def version_vector(self) -> list[dict[str, Any]]:
        """H2 乐观并发基线：返回 [{agent, clock}, ...] 版本向量。写前先
        快照本向量，写时通过 _apply(..., expected_vector=...) 带回——若基线后
        有别的进程抢先写，bridge 返回 E_VERSION_CONFLICT。"""
        return self.bridge.call(
            {
                "op": "version_vector",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
            }
        )["vector"]

    def query_across(
        self,
        others: "list[LoomBox]",
        kind: str | None = None,
        field: str | None = None,
        value: str | None = None,
        limit: int | None = None,
        cursor: str | None = None,
        expr: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        """P1-b/C7 跨盒查询：filter/limit/cursor/布尔组合下推到各盒（top-k 合并）。

        协议限制：stdin 只有 data/otherData 两段——本方法支持自身 + 至多
        1 个 other 盒（others[0]）；更多盒由调用方分批查询。返回 hits
        （跨盒排序）与 returned 计数；cursor 可由末尾 hit 的
        position:taskId 构造续页。

        expr 为布尔组合 AST（C7 下推）：{"op":"and"/"or"/"not"/"text"/
        "kind"/"field"/"all", ...}——各盒独立 eval_bool 后合并。"""
        payload = {
            "op": "query_across",
            # P2-14：taskId 键使 _prepare_request 的 reload pending 注入生效
            # （invalidate 后 reload=true 强制 load_box 重载——否则 bridge
            # cache-hit 忽略 fresh data，外部更新被冻结丢失）
            "taskId": self.task,
            "taskIds": [self.task] + [other.task for other in others],
            "agentId": self.agent,
            "kind": kind or "",
            "field": field or "",
            "value": value or "",
            "limit": limit or 0,
            "cursor": cursor or "",
            # C7：布尔组合表达式下推（嵌套 AST 原样透传）。
            "expr": expr or {},
            # P2-14：filter/limit/cursor 下推 bridge（各盒 top-limit 后合并）
            # + data 走 cache 标记（self 的 bridge BoxCache cache-hit 省略
            # data 传输与 load_box 重建；盘面外部更新经 mtime 检测触发
            # invalidate→reload 自愈）——「全量拉取」消除
            "data": self._request_data(),
            "protocolVersion": 4,
        }
        if others:
            # other 盒必须全量 _data()：other 的 cache 标记属于 other 的
            # bridge 进程，与本 bridge 的 BoxCache 无关——省略会落
            # create_box 空盒（b1 丢失实证）
            payload["otherData"] = others[0]._data()
            payload["otherTaskId"] = others[0].task
        return self.bridge.call(payload)

    def export_events_jsonl(self, force_data: bool = False) -> str:
        """bridge events op：rewrite 后的权威全量事件 JSONL。

        P0-d v4 起 merge 响应为增量、盘上 events.jsonl 的历史段可能是
        import 前的原始行（重开时由 bridge import 路径 rewrite）——需要
        rewrite 权威视图的场景（如跨 taskId 重写校验）用本方法。
        force_data=True 用于 daemon 长驻进程外部更新盘面后的强制重传。"""
        data = self._request_data()
        return self.bridge.call(
            {
                "op": "events",
                "taskId": self.task,
                "agentId": self.agent,
                "data": data,
            },
            force_data=force_data,
        )["events"]

    def apply(
        self, ops: list[dict[str, Any]], force_data: bool = False
    ) -> dict[str, Any]:
        """公开写入口：ops 批量 apply（v2 协议），对齐 Go/Rust SDK 的 apply。

        ops 为 bridge op 字典列表（如 {"op":"put_fact",...}）。Phase 0
        sync-import 用本方法做 bundle 幂等导入（merge_events 按 id 去重，
        重复导入无副作用）。force_data=True 用于 daemon 长驻进程外部更新
        盘面后的强制重传（stale 冻结防御）。"""
        return self._apply(ops, force_data=force_data)

    @contextmanager
    def batch_commit(self) -> Iterator["LoomBox"]:
        """D5 group commit：批内写盘合并——高频写场景吞吐提升、p99 不劣化。

        批内 apply/merge 的增量（appendedEvents）缓冲不落盘，退出时合并为
        **一次** append 事务（open/write/close 从 N 次合并为 1 次）。语义：

        - bridge 内存盒批内即新（cacheHit 忽略 data），批内后续 apply 的
          data 为空串（cached 快路径，零盘面 IO）——单次 apply 延迟不变。
        - 批内 bridge cache miss（LRU/TTL 逐出、持久降级）→ data 非空，
          先 flush 缓冲（盘面 = 本地真值）再以 fresh data 重载（防线见
          _apply_chunk），批内继续缓冲。
        - 退出（含异常）best-effort 落盘已收集增量（try/finally）。
        - 崩溃窗口：批内未落盘增量随 SDK 进程丢失（bridge 进程同步崩溃才
          丢）——盘面由 D2 WAL 尾部截断容忍自愈（撕裂行跳过）。
        - 快照节流（P0-d v4）不受影响：批内 snapshot 响应照常独立落盘。

        不可重入（嵌套 batch_commit 抛 E_INVALID_ARGUMENT）。
        """
        if self._batch_buffer is not None:
            raise LoomError(
                "E_INVALID_ARGUMENT", "batch_commit re-entry is not allowed"
            )
        self._batch_buffer = []
        try:
            yield self
        finally:
            self._flush_batch()
            self._batch_buffer = None

    def _flush_batch(self) -> None:
        """D5：落盘批缓冲（若有）。批内 cache-miss 防线与 batch_commit
        退出共用；保持批模式开启（仅清缓冲），批模式由调用方关闭。"""
        if self._batch_buffer is None:
            return
        buffered = "".join(self._batch_buffer)
        self._batch_buffer.clear()
        if buffered.strip():
            self.store.append_events(self.task, buffered)

    def merge(self, other: "LoomBox") -> dict[str, Any]:
        result = self.bridge.call(
            {
                "op": "merge",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                "otherData": other._data(),
                "otherTaskId": other.task,
                "lastSnapshotClock": self._last_snapshot_clock,
            }
        )
        if result.get("appendedEvents") is not None:
            # P0-d v4：merge 增量响应——追加新增事件 O(增量)，全量导出被省略。
            if result.get("appendedEvents"):
                # D5：批模式增量缓冲（退出/flush 时一次落盘）。
                if self._batch_buffer is not None:
                    self._batch_buffer.append(result["appendedEvents"])
                else:
                    self.store.append_events(self.task, result["appendedEvents"])
            self._events_cache = None
            self._events_cache_fp = None
        else:
            # 旧协议兼容：全量 events 覆盖写。
            self.store.save_events(self.task, result["events"])
            self._events_cache = result["events"]
            self._events_cache_fp = self._disk_fingerprint()
        if result.get("snapshot") is not None:
            self.store.save_snapshot(self.task, result.get("snapshot"))
            self._last_snapshot_clock = self.store.events_tail_clock(self.task) or 0
        return result

    def compact(self, at: str | None = None) -> dict[str, Any]:
        """D3 冷热分层：compact 老事件进 base 归约态，盘面三件套分层落盘。

        落盘顺序（D6 原子替换，各文件独立原子）：
        1. box.archive.jsonl ← prefix 事件行（冷段归档，加密盒加密；
           事件本体保留可查——read_archive 按需冷查询）
        2. events.jsonl      ← suffix 事件行（热段——主日志收缩）
        3. box.snapshot      ← 完整快照（base 归约态 + suffix event|）
        snapshot 最后写 = 新状态生效开关；崩溃窗口由旧快照兜底自愈
        （旧快照含全量 event|，恢复链 stateHash 与 compact 契约一致）。
        节流锚同步更新（_last_snapshot_clock = 盘面 events 尾 clock）。
        """
        lines = [
            line
            for line in self.store.events_path(self.task)
            .read_text(encoding="utf-8")
            .splitlines()
            if line.strip()
        ]
        result = self.bridge.call(
            {
                "op": "compact",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                **({"at": at} if at else {}),
            }
        )
        removed = int(result["removed"])
        # 盘面分层落盘（D6 原子序：archive → events → snapshot）
        prefix_lines = lines[:removed]
        suffix_lines = lines[removed:]
        self.store.append_archive(self.task, prefix_lines)
        self.store._write_atomic(
            self.store.events_path(self.task),
            "\n".join(suffix_lines) + ("\n" if suffix_lines else ""),
        )
        self.store.save_snapshot(self.task, result["snapshot"])
        # 节流锚与读缓存同步（suffix 尾 clock 为新快照锚）
        self._last_snapshot_clock = self.store.events_tail_clock(self.task) or 0
        self._events_cache = None
        self._events_cache_fp = None
        return {
            "stateHash": result["stateHash"],
            "removed": removed,
            "kept": int(result["kept"]),
            "eventCount": int(result["eventCount"]),
            "archived": len(prefix_lines),
        }

    def verify_base(self, expected_state_hash: str) -> dict[str, Any]:
        """G8：base 段完整性校验。以 compact 返回的 stateHash 作锚，校验
        compact 进 base 的归约态未被篡改（verify_integrity 的盲区——前缀
        事件已不可逐条哈希）。

        用法：compact 后保存其返回的 stateHash，日后重开/换端时用它调本
        方法——stateHash 漂移即判伪。纯校验，不改任何归约态。"""
        result = self.bridge.call(
            {
                "op": "verify_base",
                "taskId": self.task,
                "agentId": self.agent,
                "expectedStateHash": expected_state_hash,
                "data": self._request_data(),
            }
        )
        return {
            "ok": bool(result["ok"]),
            "checked": int(result["checked"]),
            "expectedHash": result.get("expectedHash", ""),
            "actualHash": result.get("actualHash", ""),
        }

    def apply_retention(self) -> dict[str, Any]:
        """I9：TTL 自动归档。读盒内 retention policy（set_policy("retention",
        N, true)），把最早的 (事件数 - N) 个事件自动 compact 进 base 冷段，
        保留最近 N 个热事件。stateHash 不变（compact hash 不变契约）。

        返回 {archived, kept, stateHash}；archived=0 表示无需归档（未设
        retention / ttl >= 事件数 / disabled）。"""
        result = self.bridge.call(
            {
                "op": "apply_retention",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
            }
        )
        archived = int(result["archived"])
        return {
            "archived": archived,
            "kept": int(result.get("kept", 0)),
            "stateHash": result.get("stateHash", ""),
        }

    def fork(self, new_task_id: str) -> "LoomBox":
        """Fork 当前 box 到一个新 task_id，事件和派生状态自动重写。

        等价于先 save_events() 再在新 task_id 上 import，但 fork 保留
        template / slots / Lamport clock 等元信息，是三方合并前的标准准备。
        """
        if not new_task_id or new_task_id == self.task:
            raise LoomError("E_INVALID_ARGUMENT", f"new_task_id must differ from {self.task!r}")
        result = self.bridge.call(
            {
                "op": "fork",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._request_data(),
                "newTaskId": new_task_id,
            }
        )
        # fork 返回的 events JSONL 写入新 task 的 events.jsonl + box.json
        fork_dir = self.store.task_dir(new_task_id)
        fork_dir.mkdir(parents=True, exist_ok=True)
        # box.json：让 LoomBox.open() 能找到这个 task。
        # 源盒加密 → 新盒继承加密属性（新 salt 隔离，iterations/kdf 沿用）。
        fork_meta: dict[str, Any] = {"task": new_task_id, "agent": self.agent}
        enc_src = self.store._encryption_meta(self.task)
        if enc_src:
            fork_meta["encryption"] = self.store._new_encryption_meta(
                iterations=int(enc_src.get("iterations", DEFAULT_KDF_ITERATIONS))
            )
        # D6：原子替换统一（新目录新文件，同目录 tmp + os.replace）
        self.store._write_atomic(
            fork_dir / "box.json",
            json.dumps(fork_meta, indent=2) + "\n",
        )
        self.store.save_events(new_task_id, result["events"])
        self.store.save_snapshot(new_task_id, result.get("snapshot"))
        # 返回新 LoomBox 实例（同一 store + bridge）
        forked = LoomBox(self.store, new_task_id, self.agent, self.bridge)
        forked._events_cache = result["events"]
        forked._events_cache_fp = forked._disk_fingerprint()
        return forked

    # ── 增量快照 / delta restore ────────────────────────────────

    def snapshot(self, clock: int | None = None) -> dict[str, Any]:
        """为当前 box 做 checkpoint。

        若 clock=None，使用 bridge 缓存里的最新 clock。
        返回 dict：{clock, stateHash, checkpoint (JSONL), delta (JSONL), checkpointPath}
        同时把 checkpoint.json + checkpoint.events.jsonl 写入磁盘。
        """
        # P2-1 修复：无显式 clock 时传当前事件尾 clock 作为切分锚——此前
        # 省略 clock 时 bridge 回落 box.clock，但 data 走 v4 组合段（快照+
        # delta）时 box 的 clock 在 import 过程才到位，切分锚早于最新写入，
        # checkpoint 漏掉尾部事件（restore 回归根因）。
        effective_clock = clock if clock is not None else self.store.events_tail_clock(self.task)
        result = self.bridge.call(
            {
                "op": "snapshot",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._data(),
                "reload": True,
                **({"clock": effective_clock} if effective_clock is not None else {}),
            }
        )
        cp_clock: int = int(result["clock"])
        # 写 checkpoint 到磁盘
        self.store.write_checkpoint(
            self.task,
            clock=cp_clock,
            checkpoint_events=result["checkpoint"],
            state_hash=result.get("stateHash"),
        )
        self.store.save_snapshot(self.task, result.get("snapshot"))
        return {
            "clock": cp_clock,
            "stateHash": result.get("stateHash", ""),
            "checkpoint": result["checkpoint"],
            "delta": result["delta"],
            "checkpointPath": str(self.store.checkpoint_path(self.task)),
            "eventCount": int(result.get("eventCount", 0)),
        }

    def restore_from_checkpoint(self) -> dict[str, Any]:
        """从磁盘 checkpoint + events.jsonl 中 delta 重建 box。

        流程：读取 checkpoint.json → checkpoint.events.jsonl + events.jsonl 中
        clock > checkpoint.clock 的部分 → bridge restore_checkpoint → 更新 events.jsonl
        返回 dict：{stateHash, clock, eventCount}
        """
        if not self.store.has_checkpoint(self.task):
            raise LoomError("E_NO_CHECKPOINT", self.task)
        checkpoint_events = self.store.read_checkpoint_events(self.task)
        delta = self.store.delta_events(self.task)
        result = self.bridge.call(
            {
                "op": "restore_checkpoint",
                "taskId": self.task,
                "agentId": self.agent,
                "data": self._data(),  # 传给 _prepare_request 做 bridge cache 同步
                "reload": True,
                "checkpoint": checkpoint_events,
                "delta": delta,
            }
        )
        # restore_checkpoint 返回完整 events → 覆盖写磁盘
        self.store.save_events(self.task, result["events"])
        self.store.save_snapshot(self.task, result.get("snapshot"))
        self._last_snapshot_clock = self.store.events_tail_clock(self.task) or 0
        self._events_cache = result["events"]
        self._events_cache_fp = self._disk_fingerprint()
        # checkpoint 现在已经不再是 checkpoint 了——delta 被吸收，清除旧 checkpoint
        self.store.clear_checkpoint(self.task)
        return {
            "stateHash": result["stateHash"],
            "clock": int(result["clock"]),
            "eventCount": len(result["events"].splitlines()),
        }

    # ── 显式加密 / 解密转换（encryptBox）────────────────────────

    def _crypto_helper(self, passphrase: str) -> tuple[BridgeCrypto, dict[str, Any], str]:
        """派生 key 并返回 (crypto, enc_meta, key_hex)。"""
        enc = self.store._new_encryption_meta()
        crypto = self.store._ensure_crypto()
        key = crypto.key_for(passphrase, enc["salt"], int(enc["iterations"]))
        return crypto, enc, key

    def encrypt_box(self, passphrase: str | None = None) -> dict[str, Any]:
        """明文盒 → 加密盒（就地转换，原子写入）。

        events.jsonl 行级加密（每批独立 nonce）；box.snapshot 与
        checkpoint* 容器加密；box.json 追加 encryption 标记（新 salt）。
        stateHash 语义不变：加密只发生在持久化边界，内存态始终明文。
        """
        if self.store._encryption_meta(self.task):
            raise LoomError("E_INVALID_ARGUMENT", f"box {self.task!r} is already encrypted")
        resolved = passphrase or self.store.passphrase
        if not resolved:
            raise LoomError("E_KEY_REQUIRED", "encrypt_box requires LOOMBOX_KEY or passphrase")
        self.store.passphrase = resolved
        crypto, enc, key = self._crypto_helper(resolved)
        events_path = self.store.events_path(self.task)
        snapshot_path = self.store.snapshot_path(self.task)
        cp_path = self.store.checkpoint_path(self.task)
        cp_events_path = self.store.checkpoint_events_path(self.task)
        # 读明文（此刻 box.json 尚无标记，读写直通）
        events_plain = events_path.read_text(encoding="utf-8") if events_path.exists() else ""
        snapshot_plain = snapshot_path.read_text(encoding="utf-8") if snapshot_path.exists() else None
        cp_plain = cp_path.read_text(encoding="utf-8") if cp_path.exists() else None
        cp_events_plain = cp_events_path.read_text(encoding="utf-8") if cp_events_path.exists() else None
        if any(
            text and self.store._looks_encrypted(text)
            for text in (events_plain, snapshot_plain, cp_plain, cp_events_plain)
        ):
            raise LoomError(
                "E_INVALID_ARGUMENT",
                f"box {self.task!r} content looks already encrypted (no marker in box.json)",
            )
        events_cipher = (
            crypto.bridge.call(
                {
                    "op": "encrypt_lines",
                    "key": key,
                    "nonceSeed": os.urandom(8).hex(),
                    "aad": self.store._aad(self.task, "events"),
                    "data": events_plain,
                }
            )["cipherData"]
            + "\n"
            if events_plain.strip()
            else ""
        )
        snapshot_cipher = (
            crypto.bridge.call(
                {
                    "op": "encrypt_text",
                    "key": key,
                    "nonce": os.urandom(12).hex(),
                    "aad": self.store._aad(self.task, "snapshot"),
                    "data": snapshot_plain,
                    "clock": self.store.events_tail_clock(self.task) or 0,
                }
            )["cipher"]
            if snapshot_plain is not None
            else None
        )
        cp_cipher = (
            crypto.bridge.call(
                {
                    "op": "encrypt_text",
                    "key": key,
                    "nonce": os.urandom(12).hex(),
                    "aad": self.store._aad(self.task, "checkpoint"),
                    "data": cp_plain,
                    "clock": self.store.events_tail_clock(self.task) or 0,
                }
            )["cipher"]
            if cp_plain is not None
            else None
        )
        cp_events_cipher = (
            crypto.bridge.call(
                {
                    "op": "encrypt_lines",
                    "key": key,
                    "nonceSeed": os.urandom(8).hex(),
                    "aad": self.store._aad(self.task, "checkpoint-events"),
                    "data": cp_events_plain,
                }
            )["cipherData"]
            + "\n"
            if cp_events_plain is not None and cp_events_plain.strip()
            else None
        )
        # 原子替换：先数据文件，最后 box.json 标记（标记落地即转换完成）
        self.store._write_atomic(events_path, events_cipher)
        if snapshot_cipher is not None:
            self.store._write_atomic(snapshot_path, snapshot_cipher)
        if cp_cipher is not None:
            self.store._write_atomic(cp_path, cp_cipher)
        if cp_events_cipher is not None:
            self.store._write_atomic(cp_events_path, cp_events_cipher)
        meta = self.store.metadata(self.task)
        meta["encryption"] = enc
        self.store._set_metadata(self.task, meta)
        # 转换后索引失效：删除 box.index（下次 open 惰性重建）
        if self.store.index_path(self.task).exists():
            self.store.index_path(self.task).unlink()
        # events.jsonl + snapshot 均已重写：刷新前缀指纹锚（转换后快照覆盖
        # 全量事件，锚定全部行；否则旧锚永久失配，同步态一直退化为全量重放）
        self.store.write_snapshot_prefix_fingerprint(
            self.task, self.store.events_line_count(self.task) or 0
        )
        self._invalidate_events_cache()
        return {
            "task": self.task,
            "scheme": enc["scheme"],
            "algo": enc["algo"],
            "salt": enc["salt"],
            "iterations": enc["iterations"],
        }

    def decrypt_box(self, passphrase: str | None = None) -> dict[str, Any]:
        """加密盒 → 明文盒（就地转换，原子写入）。box.json 移除 encryption 标记。"""
        enc = self.store._encryption_meta(self.task)
        if not enc:
            raise LoomError("E_INVALID_ARGUMENT", f"box {self.task!r} is not encrypted")
        resolved = passphrase or self.store.passphrase
        if not resolved:
            raise LoomError(
                "E_KEY_REQUIRED", f"box {self.task!r} is encrypted; set LOOMBOX_KEY or pass passphrase"
            )
        key = self.store._ensure_crypto().key_for(
            resolved, enc["salt"], int(enc.get("iterations", DEFAULT_KDF_ITERATIONS))
        )
        crypto = self.store._ensure_crypto()
        events_path = self.store.events_path(self.task)
        snapshot_path = self.store.snapshot_path(self.task)
        cp_path = self.store.checkpoint_path(self.task)
        cp_events_path = self.store.checkpoint_events_path(self.task)
        events_cipher = events_path.read_text(encoding="utf-8") if events_path.exists() else ""
        snapshot_cipher = snapshot_path.read_text(encoding="utf-8") if snapshot_path.exists() else None
        cp_cipher = cp_path.read_text(encoding="utf-8") if cp_path.exists() else None
        cp_events_cipher = cp_events_path.read_text(encoding="utf-8") if cp_events_path.exists() else None
        events_plain = (
            crypto.bridge.call(
                {
                    "op": "decrypt_lines",
                    "key": key,
                    "aad": self.store._aad(self.task, "events"),
                    "data": events_cipher,
                }
            )["plainData"]
            if events_cipher.strip()
            else ""
        )
        snapshot_plain = (
            crypto.bridge.call(
                {
                    "op": "decrypt_text",
                    "key": key,
                    "aad": self.store._aad(self.task, "snapshot"),
                    "data": snapshot_cipher,
                }
            )["plain"]
            if snapshot_cipher is not None
            else None
        )
        cp_plain = (
            crypto.bridge.call(
                {
                    "op": "decrypt_text",
                    "key": key,
                    "aad": self.store._aad(self.task, "checkpoint"),
                    "data": cp_cipher,
                }
            )["plain"]
            if cp_cipher is not None
            else None
        )
        cp_events_plain = (
            crypto.bridge.call(
                {
                    "op": "decrypt_lines",
                    "key": key,
                    "aad": self.store._aad(self.task, "checkpoint-events"),
                    "data": cp_events_cipher,
                }
            )["plainData"]
            if cp_events_cipher is not None and cp_events_cipher.strip()
            else None
        )
        # 原子替换：先移除 box.json 标记（读路径立即回落明文直通），再写明文数据
        meta = self.store.metadata(self.task)
        meta.pop("encryption", None)
        self.store._set_metadata(self.task, meta)
        # 转换后索引失效：删除 box.index（下次 open 惰性重建）
        if self.store.index_path(self.task).exists():
            self.store.index_path(self.task).unlink()
        self.store._write_atomic(events_path, events_plain)
        if snapshot_plain is not None:
            self.store._write_atomic(snapshot_path, snapshot_plain)
        if cp_plain is not None:
            self.store._write_atomic(cp_path, cp_plain)
        if cp_events_plain is not None:
            self.store._write_atomic(cp_events_path, cp_events_plain)
        # events.jsonl + snapshot 均已重写：刷新前缀指纹锚（同 encrypt_box）
        self.store.write_snapshot_prefix_fingerprint(
            self.task, self.store.events_line_count(self.task) or 0
        )
        self._invalidate_events_cache()
        return {"task": self.task, "decrypted": True}
