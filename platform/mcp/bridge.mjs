// 常驻 bridge JSON 行协议客户端（MCP Server 专用）。
// 对照 Python SDK Bridge（platform/sdk/python/loomdb.py）语义：
// - 常驻进程 + stdin/stdout 行协议；行协议一次一请求 → promise 队列串行化
// - BoxCache：cache 命中（非 reload）省略 data 段；本地标记随进程死亡失效
// - 协议 v2：请求声明 protocolVersion=2，data 段 @@stdin + __END__ 结尾
// - 仅桥接级故障（E_BRIDGE_FAILED）降级 one-shot 并在本实例内永久禁用常驻；
//   应用级错误（权限/校验等）如实抛出，避免回退重发导致重复 apply
import { spawn, spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import readline from "node:readline";

const DATA_VIA_STDIN = "@@stdin";
const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, "..", "..");

export class LoomError extends Error {
  constructor(code, message = "") {
    super(message ? `${code}: ${message}` : code);
    this.code = code;
  }
}

function findBridge(explicit) {
  const candidates = [
    explicit,
    process.env.LOOMBOX_BRIDGE,
    join(repo, "_build", "native", "release", "build", "cmd", "bridge", "bridge.exe"),
    join(repo, "dist", "loombox-bridge"),
  ];
  for (const candidate of candidates) {
    if (candidate && existsSync(candidate)) return candidate;
  }
  throw new LoomError(
    "E_BRIDGE_MISSING",
    "run scripts/build_bridge.sh to build the native bridge",
  );
}

export class PersistentBridge {
  constructor(explicit) {
    this.path = findBridge(explicit);
    this.proc = null;
    this.pending = null;
    this.cacheTasks = new Set();
    this.usePersistent = process.env.LOOMBOX_BRIDGE_PERSISTENT !== "0";
    this.queue = Promise.resolve();
  }

  call(payload) {
    const run = this.queue.then(() =>
      this.usePersistent ? this._callPersistent(payload) : this._callOneShot(payload),
    );
    this.queue = run.catch(() => {}); // 队列不因单次失败卡死
    return run;
  }

  async _callPersistent(payload) {
    this._ensureRunning();
    try {
      const result = await this._request(payload);
      // P2-1 关键配套：按响应 cacheHit 判定（LRU/TTL 逐出后自动回退全量）
      this._updateCacheState(payload.taskId, result);
      return result;
    } catch (error) {
      if (error instanceof LoomError && error.code === "E_BRIDGE_FAILED") {
        this.close();
        this.usePersistent = false;
        return this._callOneShot(payload);
      }
      throw error;
    }
  }

  _ensureRunning() {
    // exitCode（正常退出）与 signalCode（被信号杀死）都为 null 才算存活：
    // SIGKILL 后 exitCode 保持 null，仅查它会误复用死进程导致请求挂死
    const proc = this.proc;
    const alive =
      proc && proc.exitCode === null && proc.signalCode === null && !proc.killed;
    if (alive) return;
    // 新进程 BoxCache 为空：本地缓存标记必须失效，否则会错误省略 data
    // 导致 bridge 用空 box 覆盖真实状态
    this.cacheTasks.clear();
    this.proc = spawn(this.path, [], { stdio: ["pipe", "pipe", "pipe"] });
    this.proc.stderr.resume(); // 错误经响应行协议传递，stderr 仅防缓冲堆积
    const rl = readline.createInterface({ input: this.proc.stdout });
    rl.on("line", (line) => {
      if (!line.trim() || !this.pending) return;
      const pending = this.pending;
      this.pending = null;
      let result;
      try {
        result = JSON.parse(line);
      } catch (error) {
        pending.reject(new LoomError("E_BRIDGE_FAILED", `bad json: ${line.trim()}`));
        return;
      }
      if (!result.ok) {
        pending.reject(new LoomError(result.code || "E_BRIDGE_FAILED"));
        return;
      }
      pending.resolve(result);
    });
    this.proc.on("error", () => this._failPending("spawn failed"));
    this.proc.on("close", () => this._failPending("bridge exited"));
    this.proc.stdin.on("error", () => this._failPending("stdin write failed")); // EPIPE
  }

  _failPending(reason) {
    if (!this.pending) return;
    const pending = this.pending;
    this.pending = null;
    pending.reject(new LoomError("E_BRIDGE_FAILED", reason));
  }

  _request(payload) {
    return new Promise((resolveRequest, rejectRequest) => {
      const [request, segments] = this._prepareRequest(payload);
      const body = segments.length
        ? `${request}\n${segments.map((segment) => `${segment}\n__END__\n`).join("")}`
        : `${request}\n`;
      this.pending = { resolve: resolveRequest, reject: rejectRequest };
      // P1：body 分块写（对齐 loomdb-sdk.mjs——moonbit async stdio 对
      // 单次大 write（~40KB）会静默退出，16KB 块写规避）。
      for (let offset = 0; offset < body.length; offset += 16384) {
        this.proc.stdin.write(body.slice(offset, offset + 16384));
      }
    });
  }

  // 对照 Python _prepare_request：cache 命中（非 reload）省略 data；
  // 空 data 整字段不传（bridge 按空 events 语义处理）
  _prepareRequest(payload) {
    const prepared = { ...payload, protocolVersion: payload.protocolVersion ?? 2 };
    const segments = [];
    const taskId = typeof prepared.taskId === "string" ? prepared.taskId : "";
    const data = prepared.data;
    const hasEvents = typeof data === "string" && data.trim().length > 0;
    // Python 语义：force_data || reload || cache miss → 传 data；
    // reload 强制 bridge 从 data 重建（外部写感知）
    if (hasEvents && (prepared.reload || !this.cacheTasks.has(taskId))) {
      prepared.data = DATA_VIA_STDIN;
      segments.push(data);
    } else {
      delete prepared.data;
    }
    return [JSON.stringify(prepared), segments];
  }

  _updateCacheState(taskId, result) {
    // 仅持久模式可标记缓存（对齐 loomdb-sdk.mjs）；P2-1 关键配套：按响应
    // cacheHit 判定——LRU/TTL 逐出后 cacheHit=false，须回退全量传输。
    if (!taskId || !this.usePersistent) return;
    if (result && result.cacheHit) {
      this.cacheTasks.add(taskId);
    }
  }

  _callOneShot(payload) {
    const [request, segments] = this._prepareRequest(payload);
    const input = segments.length
      ? segments.map((segment) => `${segment}\n__END__\n`).join("")
      : undefined;
    const proc = spawnSync(this.path, [request], {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
      ...(input !== undefined ? { input } : {}),
    });
    if (proc.error) throw new LoomError("E_BRIDGE_FAILED", proc.error.message);
    const lines = String(proc.stdout || "")
      .split(/\r?\n/)
      .filter((line) => line.trim());
    if (!lines.length) {
      throw new LoomError("E_BRIDGE_FAILED", String(proc.stderr || "no output"));
    }
    let result;
    try {
      result = JSON.parse(lines[lines.length - 1]);
    } catch (error) {
      throw new LoomError("E_BRIDGE_FAILED", error.message);
    }
    if (!result.ok) throw new LoomError(result.code || "E_BRIDGE_FAILED");
    this._updateCacheState(payload.taskId);
    return result;
  }

  close(onExit) {
    if (!this.proc) {
      if (onExit) onExit();
      return;
    }
    const proc = this.proc;
    this.proc = null;
    this.pending = null;
    // bridge 对 stdin EOF 不退出，必须显式发 exit 行（end 兜底）
    try {
      proc.stdin.write("exit\n");
      proc.stdin.end();
    } catch {
      proc.kill();
      if (onExit) onExit();
    }
    const timer = setTimeout(() => {
      proc.kill();
      if (onExit) onExit();
    }, 500);
    proc.once("exit", () => {
      clearTimeout(timer);
      if (onExit) onExit();
    });
  }
}
