import { spawn, spawnSync } from "node:child_process";
import { createHash, randomBytes } from "node:crypto";
import {
  appendFileSync,
  closeSync,
  existsSync,
  mkdirSync,
  openSync,
  readFileSync,
  readSync,
  readdirSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import readline from "node:readline";

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, "..");

// ── 存储加密（encryptBox）默认参数：salt 必存 box.json（明文），
// key 由 passphrase 经 PBKDF2 派生、永不落盘。与 Python SDK 对齐。
const ENC_SCHEME = "LOOMBOX-ENC1";
const ENC_ALGO = "chacha20-poly1305";
const ENC_KDF = "pbkdf2-hmac-sha256";
const DEFAULT_KDF_ITERATIONS = 100000; // native bridge 实测 100k 约 0.25s（一次性派生）

function defaultPassphrase() {
  return process.env.LOOMBOX_KEY || null;
}

function defaultKdfIterations() {
  const raw = process.env.LOOMBOX_KDF_ITERATIONS;
  const parsed = raw ? Number.parseInt(raw, 10) : NaN;
  return Number.isFinite(parsed) && parsed > 0 ? parsed : DEFAULT_KDF_ITERATIONS;
}

export class LoomError extends Error {
  constructor(code, message = "") {
    super(message ? `${code}: ${message}` : code);
    this.code = code;
  }
}

function quoteTask(task) {
  return encodeURIComponent(task).replace(
    /[!'()*]/g,
    (char) => `%${char.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function findBridge(explicit) {
  const candidates = [
    explicit,
    process.env.LOOMBOX_BRIDGE,
    join(repo, "_build/native/release/build/cmd/bridge/bridge.exe"),
    join(repo, "dist/loombox-bridge"),
  ];
  for (const candidate of candidates) {
    if (candidate && existsSync(candidate)) return candidate;
  }
  throw new LoomError(
    "E_BRIDGE_MISSING",
    "run scripts/build_bridge.sh to build the native bridge",
  );
}

export class Bridge {
  constructor(explicit) {
    this.path = findBridge(explicit);
    this.proc = null;
    this.pending = null;
    this.cacheTasks = new Set(); // bridge BoxCache 内已知 task（命中省略 data 传输）
    this.usePersistent = process.env.LOOMBOX_BRIDGE_PERSISTENT !== "0";
    this.queue = Promise.resolve(); // 行协议一次一请求：promise 队列串行化
    // 空闲自动回收：bridge 对 stdin EOF 不退出（read_until 阻塞，README 已记录），
    // 宿主存活的空闲场景由 SDK 侧 30s 空闲计时器主动 close，防止孤儿进程累积；
    // 下一次调用自动 respawn（缓存标记清空，data 重传）。
    this.idleTimer = null;
  }

  // 拆分 payload：data/otherData 非空时替换为 "@@stdin" 标记并作为独立 stdin 段传输
  // （每段以独立行 __END__ 结束，data 段在前、otherData 段在后——与 bridge 协议一致）。
  // 同时声明 protocolVersion=2：bridge 下 apply 仅回传 appendedEvents 增量；
  // 旧 bridge 忽略未知字段，仍回全量 events（能力探测降级）。
  // BoxCache 命中（非 reload）时省略 data：bridge 用内存 box 服务请求。
  // 注意：SDK 常驻模式为单进程独占假设（对齐 Python SDK）——外部进程改写
  // events.jsonl 后请置 LOOMBOX_BRIDGE_PERSISTENT=0 或重开实例。
  _prepare(payload) {
    const prepared = {
      ...payload,
      // P2 升级：JS 侧恢复声明 v4（节流/组合/merge 增量）。当初回退 v3 的
      // 「appendedEvents 空与事件 id 停 #1」大事件回归已定位并修复——真凶是
      // upsert_search_hit 遗留调试 println 污染协议流 + 降级 one-shot 空 data
      // 空盒毒化（详见 loomdb-sdk_test 大事件用例与 p0_acceptance）。v4 下
      // lastSnapshotClock 节流生效，落后窗口由 _data() 的同步态直载/回退
      // events 全量兜底（慢但正确）。
      protocolVersion: payload.protocolVersion ?? 4,
    };
    const segments = [];
    const taskId = typeof prepared.taskId === "string" ? prepared.taskId : "";
    const data = prepared.data;
    const hasEvents = typeof data === "string" && data.trim().length > 0;
    if (hasEvents && (prepared.reload || !this.cacheTasks.has(taskId))) {
      prepared.data = "@@stdin";
      segments.push(data);
    } else {
      delete prepared.data;
    }
    const otherData = prepared.otherData;
    if (typeof otherData === "string" && otherData.trim()) {
      prepared.otherData = "@@stdin";
      segments.push(otherData);
    } else {
      delete prepared.otherData;
    }
    return [JSON.stringify(prepared), segments];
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
      // P2-1 关键配套：bridge 开启 LRU/TTL 逐出后按响应 cacheHit 判定
      // （bridge 真缓存了才允许后续省略 data），逐出后自动回退全量传输。
      this._updateCacheState(payload.taskId, result);
      return result;
    } catch (error) {
      // 仅桥接级故障回退 one-shot；应用级错误（权限/校验等）如实抛出，
      // 避免回退重发导致丢 data 或重复 apply。与 Python SDK 语义一致。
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
    this._unref(); // 空闲时不阻塞宿主进程退出；请求在途时动态 ref（见 _request）
    this.proc.stderr.resume(); // 错误经响应行协议传递，stderr 仅防缓冲堆积
    const rl = readline.createInterface({ input: this.proc.stdout });
    rl.on("line", (line) => {
      if (!line.trim() || !this.pending) return;
      const pending = this.pending;
      this.pending = null;
      this._unref();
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
    this._unref();
    pending.reject(new LoomError("E_BRIDGE_FAILED", reason));
  }

  _ref() {
    clearTimeout(this.idleTimer); // 请求在途：取消空闲回收
    this.idleTimer = null;
    const proc = this.proc;
    if (!proc) return;
    proc.ref();
    if (proc.stdin) proc.stdin.ref();
    if (proc.stdout) proc.stdout.ref();
  }

  _unref() {
    const proc = this.proc;
    if (!proc) return;
    proc.unref();
    if (proc.stdin) proc.stdin.unref();
    if (proc.stdout) proc.stdout.unref();
    if (proc.stderr) proc.stderr.unref(); // 不 unref 会让宿主进程挂住不退出
    // 空闲 30s 后自动 close：bridge 对 stdin EOF 不退出，防止孤儿进程累积
    clearTimeout(this.idleTimer);
    this.idleTimer = setTimeout(() => this.close(), 30000);
    if (this.idleTimer.unref) this.idleTimer.unref(); // 计时器不阻塞宿主退出
  }

  close() {
    clearTimeout(this.idleTimer);
    this.idleTimer = null;
    const proc = this.proc;
    if (!proc) return;
    this.proc = null;
    this.pending = null;
    // bridge 对 stdin EOF 不退出，必须显式发 exit 行（end 兜底）
    try {
      proc.stdin.write("exit\n");
      proc.stdin.end();
    } catch {
      proc.kill();
    }
    const timer = setTimeout(() => proc.kill(), 500);
    proc.once("exit", () => clearTimeout(timer));
  }

  _request(payload) {
    return new Promise((resolveRequest, rejectRequest) => {
      const [request, segments] = this._prepare(payload);
      const body = segments.length
        ? `${request}\n${segments.map((segment) => `${segment}\n__END__\n`).join("")}`
        : `${request}\n`;
      this.pending = { resolve: resolveRequest, reject: rejectRequest };
      this._ref(); // 在途请求撑住 event loop，等待响应
      // P1：body 分块写——moonbit async stdio 对单次大 write（~40KB）会
      // 静默退出，16KB 块写规避（__END__ 边界不变）。
      for (let offset = 0; offset < body.length; offset += 16384) {
        this.proc.stdin.write(body.slice(offset, offset + 16384));
      }
    });
  }

  _updateCacheState(taskId, result) {
    // 仅持久模式可标记缓存：one-shot 每次都是新进程（无 BoxCache），若标记
    // 会导致后续调用省略 data，bridge 用空盒覆盖真实状态（对齐 Python SDK）。
    // P2-1 关键配套：按响应 cacheHit 判定（bridge 开启 LRU/TTL 逐出后，
    // cacheHit=false 也可能是「曾被缓存但已被逐出」）。
    if (!taskId || !this.usePersistent) return;
    if (result && result.cacheHit) {
      this.cacheTasks.add(taskId);
    }
  }

  // 同步 one-shot 调用：FileStore 的加密读写挂钩（同步 API）专用，
  // 不走常驻进程——加密盒的加解密/KDF 频次低且与 bridge 协议无关。
  callSync(payload) {
    const proc = spawnSync(this.path, [JSON.stringify(payload)], {
      encoding: "utf8",
      maxBuffer: 64 * 1024 * 1024,
    });
    if (proc.error) throw new LoomError("E_BRIDGE_FAILED", proc.error.message);
    const lines = String(proc.stdout || "")
      .split(/\r?\n/)
      .filter((line) => line.trim());
    if (!lines.length) {
      throw new LoomError("E_BRIDGE_FAILED", "bridge returned no output");
    }
    let result;
    try {
      result = JSON.parse(lines[lines.length - 1]);
    } catch (error) {
      throw new LoomError("E_BRIDGE_FAILED", error.message);
    }
    if (!result.ok) throw new LoomError(result.code || "E_BRIDGE_FAILED");
    return result;
  }

  _callOneShot(payload) {
    const [request, segments] = this._prepare(payload);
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
}

class BridgeCrypto {
  // 加密 passphrase → key 派生（bridge derive_key op），带进程内缓存。
  // key 派生是纯函数（PBKDF2-HMAC-SHA256），同 (passphrase, salt, iterations)
  // 恒等——缓存只省 bridge 往返。key 不落盘。
  constructor(bridge) {
    this.bridge = bridge;
    this.keys = new Map();
  }

  keyFor(passphrase, salt, iterations) {
    const cacheKey = `${passphrase}\u0000${salt}\u0000${iterations}`;
    if (!this.keys.has(cacheKey)) {
      const result = this.bridge.callSync({
        op: "derive_key",
        passphrase,
        salt,
        iterations: Number(iterations),
      });
      this.keys.set(cacheKey, result.key);
    }
    return this.keys.get(cacheKey);
  }
}

class FileStore {
  constructor(root = ".loombox", passphrase = null) {
    this.root = resolve(String(root));
    this.passphrase = passphrase !== null ? passphrase : defaultPassphrase();
    this.cryptoBridge = null;
    this.crypto = null;
  }

  // ── 加密（encryptBox）内部设施 ──────────────────────────────

  attachCryptoBridge(bridge) {
    this.cryptoBridge = bridge;
    this.crypto = null;
  }

  ensureCrypto() {
    if (!this.crypto) {
      this.crypto = new BridgeCrypto(this.cryptoBridge || new Bridge());
      this.cryptoBridge = this.crypto.bridge;
    }
    return this.crypto;
  }

  encryptionMeta(task) {
    if (!existsSync(this.metadataPath(task))) return null;
    try {
      const meta = JSON.parse(readFileSync(this.metadataPath(task), "utf8"));
      return meta.encryption || null;
    } catch {
      return null;
    }
  }

  newEncryptionMeta(iterations) {
    return {
      scheme: ENC_SCHEME,
      algo: ENC_ALGO,
      kdf: ENC_KDF,
      salt: randomBytes(16).toString("hex"),
      iterations: iterations || defaultKdfIterations(),
    };
  }

  requireKey(task, encMeta) {
    if (!this.passphrase) {
      throw new LoomError(
        "E_KEY_REQUIRED",
        `box ${task} is encrypted; set LOOMBOX_KEY or pass passphrase`,
      );
    }
    return this.ensureCrypto().keyFor(
      this.passphrase,
      encMeta.salt,
      Number(encMeta.iterations || DEFAULT_KDF_ITERATIONS),
    );
  }

  static aad(task, kind) {
    // AAD 绑定盒身份与文件类型：防止密文行/文件跨盒、跨文件移植。
    return `${task}:${kind}`;
  }

  looksEncrypted(text) {
    return text.startsWith(`${ENC_SCHEME} `) || text.startsWith("ENC1:");
  }

  // box.snapshot 头部锚（O(头) 读取，不解密 payload）。
  // 明文快照读 LOOMDB1 的 clock| 行 + count| 行（P1 计数锚）；加密快照读
  // LOOMBOX-ENC1 容器 JSON 头的 clock/count 字段（P0-c/P2 计数锚）。
  // 解析失败返回 null（调用方回退直载/全量）；count 缺失（存量容器）为 -1
  // （调用方退化为 clock 对照，与 Python snapshot_anchor 兼容）。
  snapshotAnchor(task) {
    const path = this.snapshotPath(task);
    if (!existsSync(path)) return null;
    try {
      const fd = openSync(path, "r");
      const head = Buffer.alloc(256);
      const bytesRead = readSync(fd, head, 0, 256, 0);
      closeSync(fd);
      const headText = head.toString("utf8", 0, bytesRead);
      const lines = headText.split("\n");
      if (lines[0].startsWith(`${ENC_SCHEME} `)) {
        const meta = JSON.parse(lines[0].slice(ENC_SCHEME.length + 1));
        const clock = Number(meta.clock ?? -1);
        if (clock < 0) return null;
        // 存量容器头无 count 字段 → -1（未知，clock 对照兜底）
        const count = Number(meta.count ?? -1);
        return { clock, count };
      }
      let idx = 2; // LOOMDB1=0、task=1，从 template/clock 行起
      while (idx < lines.length && lines[idx].startsWith("template|")) idx += 1;
      const clockLine = lines[idx];
      if (!clockLine || !clockLine.startsWith("clock|")) return null;
      const clock = Number.parseInt(clockLine.slice(6), 10);
      if (!Number.isFinite(clock)) return null;
      const countLine = lines[idx + 1];
      const count =
        countLine && countLine.startsWith("count|")
          ? Number.parseInt(countLine.slice(6), 10)
          : -1; // 旧版快照无 count| 行 → 未知
      return { clock, count: Number.isFinite(count) ? count : -1 };
    } catch {
      return null;
    }
  }

  // box.snapshot 头部时钟（O(头) 读取，不解密 payload）——anchor 的 clock 快捷取值。
  snapshotClock(task) {
    const anchor = this.snapshotAnchor(task);
    return anchor ? anchor.clock : null;
  }

  // events.jsonl 行数（O(全量) 读，P1 计数锚的对照值）。
  eventsLineCount(task) {
    const path = this.eventsPath(task);
    if (!existsSync(path)) return null;
    try {
      const data = readFileSync(path, "utf8");
      return data.split(/\r?\n/).filter((line) => line.trim()).length;
    } catch {
      return null;
    }
  }

  // events.jsonl 尾行事件 clock（尾部 8KB 读，O(尾块)）。
  eventsTailClock(task) {
    const path = this.eventsPath(task);
    if (!existsSync(path)) return null;
    const size = statSync(path).size;
    if (size === 0) return 0;
    // P1 教训：大事件（单条 JSON 行可 >10KB）下尾 8KB 可能整段落在
    // object 值内部 → 提取 None。加大到 64KB 覆盖多个完整事件行。
    const start = Math.max(0, size - 65536);
    const fd = openSync(path, "r");
    const buf = Buffer.alloc(size - start);
    readSync(fd, buf, 0, size - start, start);
    closeSync(fd);
    const lines = buf
      .toString("utf8")
      .split(/\r?\n/)
      .filter((line) => line.trim());
    if (!lines.length) return null;
    return FileStore.extractEventClock(lines[lines.length - 1]);
  }

  indexPath(task) {
    return join(this.taskDir(task), "box.index");
  }

  // P0-e search_index 持久化：payload 含 clock/count/hits，容器加密落盘。
  // 仅在 snapshot 同步写入时同批生成（锚 = snapshot clock）；apply 后盘面
  // 演进由 load 时的锚校验兜底。
  writeIndex(task, payload, key) {
    let data = JSON.stringify(payload);
    const snapClock = this.snapshotClock(task);
    if (key) {
      data = this.ensureCrypto().bridge.callSync({
        op: "encrypt_text",
        key,
        nonce: randomBytes(12).toString("hex"),
        aad: FileStore.aad(task, "index"),
        data,
        clock: snapClock ?? 0,
      }).cipher;
    }
    this.writeAtomic(this.indexPath(task), data);
  }

  readIndex(task, key) {
    const path = this.indexPath(task);
    if (!existsSync(path)) return null;
    try {
      let data = readFileSync(path, "utf8");
      if (data.startsWith(`${ENC_SCHEME} `)) {
        if (!key) return null;
        data = this.ensureCrypto().bridge.callSync({
          op: "decrypt_text",
          key,
          aad: FileStore.aad(task, "index"),
          data,
        }).plain;
      }
      const payload = JSON.parse(data);
      if (
        payload.clock === undefined ||
        payload.count === undefined ||
        payload.hits === undefined
      ) {
        return null;
      }
      return payload;
    } catch {
      return null;
    }
  }

  // 事件 JSON 行内 clock 快速提取（子串定位，免完整 JSON 解析——冷启动
  // delta 过滤热路径）。
  static extractEventClock(line) {
    const idx = line.indexOf('"clock":');
    if (idx < 0) return null;
    const start = idx + 8;
    let end = start;
    while (end < line.length && line[end] >= "0" && line[end] <= "9") end += 1;
    if (end === start) return null;
    const value = Number.parseInt(line.slice(start, end), 10);
    return Number.isFinite(value) ? value : null;
  }

  writeAtomic(path, content) {
    // 先写临时文件再原子替换：转换途中崩溃不会破坏原文件。
    const tmp = `${path}.tmp-enc`;
    writeFileSync(tmp, content, "utf8");
    renameSync(tmp, path);
  }

  setMetadata(task, meta) {
    this.writeAtomic(this.metadataPath(task), `${JSON.stringify(meta, null, 2)}\n`);
  }

  taskDir(task) {
    if (!task || task === "." || task === "..") {
      throw new LoomError("E_INVALID_ARGUMENT", `invalid task name: ${task}`);
    }
    return join(this.root, quoteTask(task));
  }

  eventsPath(task) {
    return join(this.taskDir(task), "events.jsonl");
  }

  metadataPath(task) {
    return join(this.taskDir(task), "box.json");
  }

  create(task, agent, encrypt = false) {
    if (existsSync(this.metadataPath(task))) {
      throw new LoomError("E_BOX_EXISTS", task);
    }
    if (encrypt && !this.passphrase) {
      throw new LoomError(
        "E_KEY_REQUIRED",
        "create with encrypt requires LOOMBOX_KEY or passphrase",
      );
    }
    mkdirSync(this.taskDir(task), { recursive: true });
    const meta = { task, agent };
    if (encrypt) meta.encryption = this.newEncryptionMeta();
    writeFileSync(this.metadataPath(task), `${JSON.stringify(meta, null, 2)}\n`, "utf8");
    writeFileSync(this.eventsPath(task), "", "utf8");
  }

  metadata(task) {
    if (!existsSync(this.metadataPath(task))) {
      throw new LoomError("E_TASK_NOT_FOUND", task);
    }
    return JSON.parse(readFileSync(this.metadataPath(task), "utf8"));
  }

  // ── 读写加解密挂钩（明文盒零开销直通）──────────────────────

  readEvents(task, raw) {
    const enc = this.encryptionMeta(task);
    if (!enc) return raw;
    if (!raw.trim()) return "";
    const key = this.requireKey(task, enc);
    return this.ensureCrypto().bridge.callSync({
      op: "decrypt_lines",
      key,
      aad: FileStore.aad(task, "events"),
      data: raw,
    }).plainData;
  }

  writeEvents(task, events) {
    const enc = this.encryptionMeta(task);
    if (!enc) return events;
    if (!events.trim()) return events;
    const key = this.requireKey(task, enc);
    return `${this.ensureCrypto().bridge.callSync({
      op: "encrypt_lines",
      key,
      nonceSeed: randomBytes(8).toString("hex"),
      aad: FileStore.aad(task, "events"),
      data: events,
    }).cipherData}\n`;
  }

  events(task) {
    if (!existsSync(this.eventsPath(task))) {
      throw new LoomError("E_TASK_NOT_FOUND", task);
    }
    return this.readEvents(task, readFileSync(this.eventsPath(task), "utf8"));
  }

  saveEvents(task, events) {
    writeFileSync(this.eventsPath(task), this.writeEvents(task, events), "utf8");
  }

  appendEvents(task, events) {
    // 追加写（协议 v2 O(增量) 路径）。加密盒逐行加密后追加。
    if (!events.trim()) return;
    const enc = this.encryptionMeta(task);
    if (!enc) {
      appendFileSync(this.eventsPath(task), events, "utf8");
      return;
    }
    const key = this.requireKey(task, enc);
    const cipher = this.ensureCrypto().bridge.callSync({
      op: "encrypt_lines",
      key,
      nonceSeed: randomBytes(8).toString("hex"),
      aad: FileStore.aad(task, "events"),
      data: events,
    }).cipherData;
    appendFileSync(this.eventsPath(task), `${cipher}\n`, "utf8");
  }

  snapshotPath(task) {
    return join(this.taskDir(task), "box.snapshot");
  }

  hasSnapshot(task) {
    return existsSync(this.snapshotPath(task));
  }

  snapshot(task) {
    const raw = readFileSync(this.snapshotPath(task), "utf8");
    const enc = this.encryptionMeta(task);
    if (!enc) return raw;
    const key = this.requireKey(task, enc);
    return this.ensureCrypto().bridge.callSync({
      op: "decrypt_text",
      key,
      aad: FileStore.aad(task, "snapshot"),
      data: raw,
    }).plain;
  }

  fingerprintPath(task) {
    // 快照前缀指纹锚 sidecar（对齐 Python box.fingerprint）：保存快照时
    // events.jsonl 前 snap_count 行的 sha256。P1 计数锚只比行数，等行数
    // 篡改在同步态直载与落后组合态两条路径上都会被旧快照静默遮蔽——
    // 锚不符即回退 events 重放（事件日志唯一真相源）；SDK 正常追加只落
    // 在前缀之后，锚保持相符（P0-c 组合优化不受影响）。
    return join(this.taskDir(task), "box.fingerprint");
  }

  writeSnapshotPrefixFingerprint(task, snapCount) {
    if (!snapCount || snapCount <= 0) return;
    let raw;
    try {
      raw = readFileSync(this.eventsPath(task), "utf8");
    } catch {
      return;
    }
    const lines = raw.split(/\r?\n/).filter((l) => l.trim());
    const prefix = lines.slice(0, snapCount).join("\n");
    const digest = createHash("sha256").update(prefix, "utf8").digest("hex");
    writeFileSync(
      this.fingerprintPath(task),
      JSON.stringify({ count: snapCount, digest }) + "\n",
      "utf8",
    );
  }

  snapshotPrefixMatches(task) {
    const path = this.fingerprintPath(task);
    if (!existsSync(path)) return true; // 存量盒（无锚）→ 保守旧语义
    const events = this.eventsPath(task);
    if (!existsSync(events)) return true; // events 缺失 → 快照是唯一恢复源
    try {
      const { count, digest } = JSON.parse(readFileSync(path, "utf8"));
      if (!count || count <= 0) return true;
      const lines = readFileSync(events, "utf8")
        .split(/\r?\n/)
        .filter((l) => l.trim());
      if (lines.length < count) return false;
      const prefix = lines.slice(0, count).join("\n");
      return createHash("sha256").update(prefix, "utf8").digest("hex") === digest;
    } catch {
      return true;
    }
  }

  saveSnapshot(task, snapshot) {
    if (snapshot === undefined || snapshot === null) {
      // bridge 省略 snapshot = 无 compact 基座：删除可能陈旧的旧文件，
      // 避免 _data() 误用过期快照（回退 events.jsonl）——对齐 Python save_snapshot
      try {
        unlinkSync(this.snapshotPath(task));
      } catch {}
      try {
        unlinkSync(this.fingerprintPath(task));
      } catch {}
      return;
    }
    // 前缀指纹锚：快照覆盖的 event 行数（快照文本自身计数，须在加密
    // 改写前取值——对齐 Python _save_snapshot_locked）
    const snapEventCount = snapshot
      .split("\n")
      .filter((l) => l.startsWith("event|")).length;
    const enc = this.encryptionMeta(task);
    if (enc) {
      const key = this.requireKey(task, enc);
      snapshot = this.ensureCrypto().bridge.callSync({
        op: "encrypt_text",
        key,
        nonce: randomBytes(12).toString("hex"),
        aad: FileStore.aad(task, "snapshot"),
        data: snapshot,
        clock: this.eventsTailClock(task) ?? 0,
      }).cipher;
    }
    writeFileSync(this.snapshotPath(task), snapshot, "utf8");
    // 前缀指纹锚与快照同步刷新（对齐 Python _save_snapshot_locked）
    this.writeSnapshotPrefixFingerprint(task, snapEventCount);
  }

  checkpointPath(task) {
    return join(this.taskDir(task), "checkpoint.json");
  }

  checkpointEventsPath(task) {
    return join(this.taskDir(task), "checkpoint.events.jsonl");
  }

  hasCheckpoint(task) {
    return (
      existsSync(this.checkpointPath(task)) &&
      existsSync(this.checkpointEventsPath(task))
    );
  }

  readCheckpoint(task) {
    const path = this.checkpointPath(task);
    if (!existsSync(path)) throw new LoomError("E_NO_CHECKPOINT", task);
    let raw = readFileSync(path, "utf8");
    const enc = this.encryptionMeta(task);
    if (enc) {
      const key = this.requireKey(task, enc);
      raw = this.ensureCrypto().bridge.callSync({
        op: "decrypt_text",
        key,
        aad: FileStore.aad(task, "checkpoint"),
        data: raw,
      }).plain;
    }
    return JSON.parse(raw);
  }

  readCheckpointEvents(task) {
    // checkpoint.events.jsonl 内容（加密盒自动解密）。
    const raw = readFileSync(this.checkpointEventsPath(task), "utf8");
    const enc = this.encryptionMeta(task);
    if (!enc) return raw;
    const key = this.requireKey(task, enc);
    return this.ensureCrypto().bridge.callSync({
      op: "decrypt_lines",
      key,
      aad: FileStore.aad(task, "checkpoint-events"),
      data: raw,
    }).plainData;
  }

  deltaEvents(task) {
    if (!this.hasCheckpoint(task)) return this.events(task);
    const checkpoint = this.readCheckpoint(task);
    const cpClock = Number(checkpoint.clock || 0);
    return this.events(task)
      .split(/\r?\n/)
      .filter((line) => {
        if (!line.trim()) return false;
        const event = JSON.parse(line);
        return Number(event.clock ?? event.lamport ?? 0) > cpClock;
      })
      .join("\n");
  }

  writeCheckpoint(task, clock, checkpointEvents, stateHash) {
    mkdirSync(this.taskDir(task), { recursive: true });
    const checkpoint = { task, clock, timestamp: Math.floor(Date.now() / 1000) };
    if (stateHash) checkpoint.stateHash = stateHash;
    const enc = this.encryptionMeta(task);
    let checkpointText = `${JSON.stringify(checkpoint, null, 2)}\n`;
    if (enc) {
      const key = this.requireKey(task, enc);
      const crypto = this.ensureCrypto();
      checkpointText = crypto.bridge.callSync({
        op: "encrypt_text",
        key,
        nonce: randomBytes(12).toString("hex"),
        aad: FileStore.aad(task, "checkpoint"),
        data: checkpointText,
      }).cipher;
      if (checkpointEvents.trim()) {
        checkpointEvents = `${crypto.bridge.callSync({
          op: "encrypt_lines",
          key,
          nonceSeed: randomBytes(8).toString("hex"),
          aad: FileStore.aad(task, "checkpoint-events"),
          data: checkpointEvents,
        }).cipherData}\n`;
      }
    }
    writeFileSync(this.checkpointPath(task), checkpointText, "utf8");
    writeFileSync(this.checkpointEventsPath(task), checkpointEvents, "utf8");
    return checkpoint;
  }

  clearCheckpoint(task) {
    for (const path of [this.checkpointPath(task), this.checkpointEventsPath(task)]) {
      try {
        unlinkSync(path);
      } catch {}
    }
  }

  list() {
    if (!existsSync(this.root)) return [];
    const boxes = [];
    for (const entry of readdirSync(this.root, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue;
      const metaPath = join(this.root, entry.name, "box.json");
      if (existsSync(metaPath)) {
        boxes.push(JSON.parse(readFileSync(metaPath, "utf8")));
      }
    }
    return boxes.sort((a, b) => a.task.localeCompare(b.task));
  }
}

export class LoomBox {
  constructor(store, task, agent, bridge) {
    this.store = store;
    this.task = task;
    this.agent = agent;
    this.bridge = bridge;
    // P0-d v4 节流：盘上 snapshot 的时钟（open 时读头、写 snapshot 后更新）。
    this.lastSnapshotClock = store.snapshotClock(task) ?? 0;
    // P0-e：box.index 与 snapshot 时钟一致时注入 search_index（免惰性重建）。
    // P2 性能修复：注入从构造挪到首个读查询前（惰性）——构造时立即注入会
    // 强制 bridge spawn+import_box 全量快照（10k 盒 ~60ms），且 fire-and-forget
    // 的 Promise 仍排在调用队列首位阻塞后续调用；锚校验仍由 bridge 的
    // load_search_index op 做，锚不符/解析失败惰性重建兜底不变。
    const indexPayload = store.readIndex(task, store.passphrase);
    this.pendingIndexPayload =
      indexPayload && indexPayload.clock === this.lastSnapshotClock
        ? indexPayload
        : null;
  }

  // 首个消费倒排的读查询（context）前注入 box.index（一次）。
  async ensureIndexLoaded() {
    if (!this.pendingIndexPayload) return;
    const payload = this.pendingIndexPayload;
    this.pendingIndexPayload = null;
    try {
      await this.bridge.call({
        op: "load_search_index",
        taskId: this.task,
        agentId: this.agent ?? "agent:planner",
        data: "",
        clock: payload.clock,
        count: payload.count,
        hits: payload.hits,
      });
    } catch {
      // 锚不符/解析失败 → 惰性重建兜底
    }
  }

  static create(task, options = {}) {
    const agent = options.agent || "agent:planner";
    const store = new FileStore(options.root || ".loombox", options.passphrase ?? null);
    store.create(task, agent, !!options.encrypt);
    const bridge = new Bridge(options.bridge);
    store.attachCryptoBridge(bridge);
    return new LoomBox(store, task, agent, bridge);
  }

  static open(task, options = {}) {
    const store = new FileStore(options.root || ".loombox", options.passphrase ?? null);
    const meta = store.metadata(task);
    const bridge = new Bridge(options.bridge);
    store.attachCryptoBridge(bridge);
    return new LoomBox(
      store,
      task,
      options.agent || meta.agent || "agent:planner",
      bridge,
    );
  }

  static list(options = {}) {
    return new FileStore(options.root || ".loombox").list();
  }

  get eventsPath() {
    return this.store.eventsPath(this.task);
  }

  events() {
    return this.store.events(this.task);
  }

  // 传给 bridge 的加载数据：优先完整快照（含 base），回退旧事件 JSONL。
  // P0-c 断电一致性 + P0-d v4 组合：快照落后于事件日志（节流窗口）时，
  // 明文盒拼 snapshot+delta 组合 data（bridge 按行首切分，免全量 JSONL
  // 解析）；加密盒容器不可拼接 → 回退 events 全量（慢但正确），宁可慢
  // 不可丢事件。
  _data() {
    if (this.store.hasSnapshot(this.task)) {
      const anchor = this.store.snapshotAnchor(this.task);
      const evCount = this.store.eventsLineCount(this.task);
      if (anchor === null || evCount === null) return this.events();
      // 快照前缀指纹守卫（同步态直载与落后组合态共用闸门）：快照覆盖的
      // events 前缀与锚摘要不符 → 快照不可信，整体回退 events.jsonl 全量
      // 重放（事件日志唯一真相源，对齐 Python _data）。
      if (!this.store.snapshotPrefixMatches(this.task)) {
        return this.events();
      }
      const { clock: snapClock, count: snapCount } = anchor;
      // 落后检测：count>=0 用 P1 计数锚（严格单调，行数 != count 即落后）；
      // count<0（存量加密容器无 count 字段/旧版快照）退化为 clock 对照——
      // clock 与行数在无 base 盒上等价，同 clock 并发盲区由旧 P0-c 语义
      // 承担（存量兼容），与 Python _data 分支对齐。
      const behind =
        snapCount >= 0 ? evCount !== snapCount : evCount !== snapClock;
      if (behind) {
        const snapPath = this.store.snapshotPath(this.task);
        const raw = readFileSync(snapPath, "utf8");
        if (!raw.startsWith("LOOMDB1")) {
          // 加密盒容器不可拼接 → 回退 events.jsonl 全量（v2 路径，慢但
          // 正确），宁可慢不可丢事件。
          return this.events();
        }
        // P2 组合段（对齐 Python）：快照文本 + delta JSONL，bridge 按行首
        // 切分（event| 管道行 vs { 开头 JSON 行），免全量 JSONL 解析。
        const snapEventCount = raw
          .split("\n")
          .filter((line) => line.startsWith("event|")).length;
        const deltaLines = this.events()
          .split(/\r?\n/)
          .filter((line) => line.trim())
          .slice(snapEventCount);
        if (deltaLines.length) {
          return raw.endsWith("\n")
            ? raw + deltaLines.join("\n")
            : raw + "\n" + deltaLines.join("\n");
        }
        return raw;
      }
      // 同步态：前缀锚相符 → v4 直载快照（锚一致，快照含全部事件）
      return this.store.snapshot(this.task);
    }
    return this.events();
  }

  async _apply(ops) {
    const result = await this.bridge.call({
      op: "apply",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      ops,
      lastSnapshotClock: this.lastSnapshotClock,
    });
    const appended = result.appendedEvents;
    if (appended !== undefined && appended !== null) {
      // 协议 v2：bridge 只回传本次新增事件 → 追加写盘 O(增量)，写内容与
      // bridge store 尾部严格一致；空串表示本次无新增事件。
      if (appended) {
        this.store.appendEvents(this.task, appended);
      }
    } else {
      // 旧 bridge（无 v2 感知）：回退全量覆盖写盘
      this.store.saveEvents(this.task, result.events);
    }
    // P0-d v4 节流：bridge 按阈值决定是否带 snapshot（base/template 盒
    // 必带）；未带时盘上 snapshot 保留旧版，落后窗口由 _data() 的组合
    // data（明文盒）/落后回退兜底。
    if (result.snapshot !== undefined && result.snapshot !== null) {
      this.store.saveSnapshot(this.task, result.snapshot);
      this.lastSnapshotClock = this.store.eventsTailClock(this.task) ?? 0;
      // P0-e：snapshot 同步窗口内一并固化 search_index（锚=clock/count），
      // 冷启动经 load_search_index 注入免惰性重建；锚由 bridge 校验。
      await this.persistSearchIndex();
    }
    return result;
  }

  async persistSearchIndex() {
    try {
      const dump = await this.bridge.call({
        op: "dump_search_index",
        taskId: this.task,
        agentId: this.agent,
        data: this._data(),
      });
      this.store.writeIndex(
        this.task,
        { clock: dump.clock, count: dump.count, hits: dump.hits },
        this.store.passphrase,
      );
    } catch {
      // 索引固化失败不影响正确性（惰性重建兜底）
    }
  }

  async stateHash() {
    // 轻量只读 op：bridge 命中缓存后 O(1)，避免全量 events/snapshot 序列化
    const result = await this.bridge.call({
      op: "state_hash",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.stateHash;
  }

  async set(field, value) {
    return this._apply([{ op: "set_task", field, value }]);
  }

  async fact(subject, predicate, object, source) {
    const op = { op: "put_fact", subject, predicate, object };
    if (source) op.source = source;
    return this._apply([op]);
  }

  async observe(tool, status, summary, outputRef) {
    const op = { op: "add_observation", tool, status, summary };
    if (outputRef) op.outputRef = outputRef;
    return this._apply([op]);
  }

  async decide(question, choice, rationale, options = {}) {
    const op = { op: "add_decision", question, choice, rationale };
    if (options.supersedes) op.supersedes = options.supersedes;
    if (options.dependsOn) op.dependsOn = options.dependsOn;
    return this._apply([op]);
  }

  async artifact(name, uri, contentHash) {
    return this._apply([{ op: "add_artifact", name, uri, contentHash }]);
  }

  async retractFact(subject, predicate) {
    return this._apply([{ op: "retract_fact", subject, predicate }]);
  }

  async retractObservation(observationId) {
    return this._apply([{ op: "retract_observation", observationId }]);
  }

  async retractArtifact(artifactId) {
    return this._apply([{ op: "retract_artifact", artifactId }]);
  }

  async retractDecision(decisionId) {
    return this._apply([{ op: "retract_decision", decisionId }]);
  }

  async clearField(field) {
    return this._apply([{ op: "clear_task_field", field }]);
  }

  async policy(key, value, options = {}) {
    return this._apply([
      {
        op: "set_policy",
        key,
        value,
        enabled: options.enabled !== false,
        scope: options.scope || "box",
      },
    ]);
  }

  async permission(agent, access) {
    return this._apply([{ op: "set_permission", agent, access }]);
  }

  async sensitive(field, sensitive = true) {
    return this._apply([{ op: "set_sensitive", field, sensitive: !!sensitive }]);
  }

  async visibility(field, agent, visible = true) {
    return this._apply([
      { op: "set_field_visibility", field, agent, visible: !!visible },
    ]);
  }

  async context(options = {}) {
    await this.ensureIndexLoaded();
    const payload = {
      op: "context",
      taskId: this.task,
      agentId: options.agent || this.agent,
      data: this._data(),
    };
    if (options.view) payload.view = options.view;
    if (options.asOf) payload.asOf = options.asOf;
    if (options.sort) payload.sort = options.sort;
    const result = await this.bridge.call(payload);
    return result.context;
  }

  async why(field) {
    const result = await this.bridge.call({
      op: "why",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      field,
    });
    return result.why;
  }

  async next(options = {}) {
    const result = await this.bridge.call({
      op: "next",
      taskId: this.task,
      agentId: options.agent || this.agent,
      data: this._data(),
    });
    return result.actions;
  }

  async health() {
    const result = await this.bridge.call({
      op: "health",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.health;
  }

  check() {
    return this.health();
  }

  async timeline() {
    const result = await this.bridge.call({
      op: "timeline",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.timeline;
  }

  async causal() {
    const result = await this.bridge.call({
      op: "causal",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.edges;
  }

  async audit() {
    const result = await this.bridge.call({
      op: "audit",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.audit;
  }

  async snapshot(clock) {
    const payload = {
      op: "snapshot",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      reload: true,
    };
    if (clock !== undefined && clock !== null) payload.clock = clock;
    const result = await this.bridge.call(payload);
    const cpClock = Number(result.clock);
    this.store.writeCheckpoint(
      this.task,
      cpClock,
      result.checkpoint,
      result.stateHash,
    );
    return {
      clock: cpClock,
      stateHash: result.stateHash || "",
      checkpoint: result.checkpoint,
      delta: result.delta,
      checkpointPath: this.store.checkpointPath(this.task),
      eventCount: Number(result.eventCount || 0),
    };
  }

  async restoreFromCheckpoint() {
    if (!this.store.hasCheckpoint(this.task)) {
      throw new LoomError("E_NO_CHECKPOINT", this.task);
    }
    const checkpointEvents = this.store.readCheckpointEvents(this.task);
    const delta = this.store.deltaEvents(this.task);
    const result = await this.bridge.call({
      op: "restore_checkpoint",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      reload: true,
      checkpoint: checkpointEvents,
      delta,
    });
    this.store.saveEvents(this.task, result.events);
    this.store.clearCheckpoint(this.task);
    return {
      stateHash: result.stateHash,
      clock: Number(result.clock),
      eventCount: result.events.split(/\r?\n/).filter((line) => line.trim()).length,
    };
  }

  // P1-b 跨盒查询：filter/limit/cursor 下推（top-k 合并）。协议 stdin 两
  // 段限制：支持自身 + 至多 1 个 other 盒，更多盒由调用方分批。cursor 可
  // 由末尾 hit 的 position:taskId 构造续页。
  async queryAcross(others, options = {}) {
    const payload = {
      op: "query_across",
      taskIds: [this.task, ...others.map((other) => other.task)],
      agentId: this.agent,
      kind: options.kind || "",
      field: options.field || "",
      value: options.value || "",
      limit: options.limit || 0,
      cursor: options.cursor || "",
      data: this._data(),
      protocolVersion: 4,
    };
    if (others.length) {
      payload.otherData = others[0]._data();
      payload.otherTaskId = others[0].task;
    }
    return await this.bridge.call(payload);
  }

  // bridge events op：rewrite 后的权威全量事件 JSONL（v4 merge 增量响应
  // 下盘上历史段可能是 import 前原始行——权威视图用本方法）。
  async exportEventsJsonl() {
    const result = await this.bridge.call({
      op: "events",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    });
    return result.events;
  }

  async merge(other) {
    const result = await this.bridge.call({
      op: "merge",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      otherData: other._data(),
      otherTaskId: other.task,
      lastSnapshotClock: this.lastSnapshotClock,
    });
    if (result.appendedEvents !== undefined && result.appendedEvents !== null) {
      // P0-d v4：merge 增量响应——追加新增事件 O(增量)，全量导出被省略。
      if (result.appendedEvents) {
        this.store.appendEvents(this.task, result.appendedEvents);
      }
    } else {
      // 旧协议兼容：全量 events 覆盖写。
      this.store.saveEvents(this.task, result.events);
    }
    if (result.snapshot !== undefined && result.snapshot !== null) {
      this.store.saveSnapshot(this.task, result.snapshot);
      this.lastSnapshotClock = this.store.eventsTailClock(this.task) ?? 0;
    }
    return result;
  }

  async fork(newTaskId) {
    if (!newTaskId || newTaskId === this.task) {
      throw new LoomError(
        "E_INVALID_ARGUMENT",
        `newTaskId must differ from ${this.task}`,
      );
    }
    const result = await this.bridge.call({
      op: "fork",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      newTaskId,
    });
    const dir = this.store.taskDir(newTaskId);
    mkdirSync(dir, { recursive: true });
    // 源盒加密 → 新盒继承加密属性（新 salt 隔离，iterations/kdf 沿用）。
    const forkMeta = { task: newTaskId, agent: this.agent };
    const encSrc = this.store.encryptionMeta(this.task);
    if (encSrc) {
      forkMeta.encryption = this.store.newEncryptionMeta(
        Number(encSrc.iterations || DEFAULT_KDF_ITERATIONS),
      );
    }
    writeFileSync(
      join(dir, "box.json"),
      `${JSON.stringify(forkMeta, null, 2)}\n`,
      "utf8",
    );
    this.store.saveEvents(newTaskId, result.events);
    this.store.saveSnapshot(newTaskId, result.snapshot);
    return new LoomBox(this.store, newTaskId, this.agent, this.bridge);
  }

  // ── 显式加密 / 解密转换（encryptBox）────────────────────────

  _cryptoHelper(passphrase) {
    const enc = this.store.newEncryptionMeta();
    const crypto = this.store.ensureCrypto();
    const key = crypto.keyFor(passphrase, enc.salt, Number(enc.iterations));
    return { crypto, enc, key };
  }

  async encryptBox(passphrase) {
    // 明文盒 → 加密盒（就地转换，原子写入）。stateHash 语义不变：
    // 加密只发生在持久化边界，内存态始终明文。
    if (this.store.encryptionMeta(this.task)) {
      throw new LoomError("E_INVALID_ARGUMENT", `box ${this.task} is already encrypted`);
    }
    const resolved = passphrase || this.store.passphrase;
    if (!resolved) {
      throw new LoomError("E_KEY_REQUIRED", "encryptBox requires LOOMBOX_KEY or passphrase");
    }
    this.store.passphrase = resolved;
    const { crypto, enc, key } = this._cryptoHelper(resolved);
    const eventsPath = this.store.eventsPath(this.task);
    const snapshotPath = this.store.snapshotPath(this.task);
    const cpPath = this.store.checkpointPath(this.task);
    const cpEventsPath = this.store.checkpointEventsPath(this.task);
    // 读明文（此刻 box.json 尚无标记，读写直通）
    const eventsPlain = existsSync(eventsPath) ? readFileSync(eventsPath, "utf8") : "";
    const snapshotPlain = existsSync(snapshotPath) ? readFileSync(snapshotPath, "utf8") : null;
    const cpPlain = existsSync(cpPath) ? readFileSync(cpPath, "utf8") : null;
    const cpEventsPlain =
      existsSync(cpEventsPath) ? readFileSync(cpEventsPath, "utf8") : null;
    for (const text of [eventsPlain, snapshotPlain, cpPlain, cpEventsPlain]) {
      if (text && this.store.looksEncrypted(text)) {
        throw new LoomError(
          "E_INVALID_ARGUMENT",
          `box ${this.task} content looks already encrypted (no marker in box.json)`,
        );
      }
    }
    const eventsCipher = eventsPlain.trim()
      ? `${crypto.bridge.callSync({
          op: "encrypt_lines",
          key,
          nonceSeed: randomBytes(8).toString("hex"),
          aad: FileStore.aad(this.task, "events"),
          data: eventsPlain,
        }).cipherData}\n`
      : "";
    const snapshotCipher = snapshotPlain !== null
      ? crypto.bridge.callSync({
          op: "encrypt_text",
          key,
          nonce: randomBytes(12).toString("hex"),
          aad: FileStore.aad(this.task, "snapshot"),
          data: snapshotPlain,
          clock: this.store.eventsTailClock(this.task) ?? 0,
        }).cipher
      : null;
    const cpCipher = cpPlain !== null
      ? crypto.bridge.callSync({
          op: "encrypt_text",
          key,
          nonce: randomBytes(12).toString("hex"),
          aad: FileStore.aad(this.task, "checkpoint"),
          data: cpPlain,
        }).cipher
      : null;
    const cpEventsCipher =
      cpEventsPlain !== null && cpEventsPlain.trim()
        ? `${crypto.bridge.callSync({
            op: "encrypt_lines",
            key,
            nonceSeed: randomBytes(8).toString("hex"),
            aad: FileStore.aad(this.task, "checkpoint-events"),
            data: cpEventsPlain,
          }).cipherData}\n`
        : null;
    // 原子替换：先数据文件，最后 box.json 标记（标记落地即转换完成）
    this.store.writeAtomic(eventsPath, eventsCipher);
    if (snapshotCipher !== null) this.store.writeAtomic(snapshotPath, snapshotCipher);
    if (cpCipher !== null) this.store.writeAtomic(cpPath, cpCipher);
    if (cpEventsCipher !== null) this.store.writeAtomic(cpEventsPath, cpEventsCipher);
    const meta = this.store.metadata(this.task);
    meta.encryption = enc;
    this.store.setMetadata(this.task, meta);
    // 转换后索引失效：删除 box.index（下次 open 惰性重建）
    try {
      unlinkSync(this.store.indexPath(this.task));
    } catch {}
    return {
      task: this.task,
      scheme: enc.scheme,
      algo: enc.algo,
      salt: enc.salt,
      iterations: enc.iterations,
    };
  }

  async decryptBox(passphrase) {
    // 加密盒 → 明文盒（就地转换，原子写入）。box.json 移除 encryption 标记。
    const enc = this.store.encryptionMeta(this.task);
    if (!enc) {
      throw new LoomError("E_INVALID_ARGUMENT", `box ${this.task} is not encrypted`);
    }
    const resolved = passphrase || this.store.passphrase;
    if (!resolved) {
      throw new LoomError(
        "E_KEY_REQUIRED",
        `box ${this.task} is encrypted; set LOOMBOX_KEY or pass passphrase`,
      );
    }
    const key = this.store
      .ensureCrypto()
      .keyFor(resolved, enc.salt, Number(enc.iterations || DEFAULT_KDF_ITERATIONS));
    const crypto = this.store.ensureCrypto();
    const eventsPath = this.store.eventsPath(this.task);
    const snapshotPath = this.store.snapshotPath(this.task);
    const cpPath = this.store.checkpointPath(this.task);
    const cpEventsPath = this.store.checkpointEventsPath(this.task);
    const eventsCipher = existsSync(eventsPath) ? readFileSync(eventsPath, "utf8") : "";
    const snapshotCipher = existsSync(snapshotPath) ? readFileSync(snapshotPath, "utf8") : null;
    const cpCipher = existsSync(cpPath) ? readFileSync(cpPath, "utf8") : null;
    const cpEventsCipher =
      existsSync(cpEventsPath) ? readFileSync(cpEventsPath, "utf8") : null;
    const eventsPlain = eventsCipher.trim()
      ? crypto.bridge.callSync({
          op: "decrypt_lines",
          key,
          aad: FileStore.aad(this.task, "events"),
          data: eventsCipher,
        }).plainData
      : "";
    const snapshotPlain = snapshotCipher !== null
      ? crypto.bridge.callSync({
          op: "decrypt_text",
          key,
          aad: FileStore.aad(this.task, "snapshot"),
          data: snapshotCipher,
        }).plain
      : null;
    const cpPlain = cpCipher !== null
      ? crypto.bridge.callSync({
          op: "decrypt_text",
          key,
          aad: FileStore.aad(this.task, "checkpoint"),
          data: cpCipher,
        }).plain
      : null;
    const cpEventsPlain =
      cpEventsCipher !== null && cpEventsCipher.trim()
        ? crypto.bridge.callSync({
            op: "decrypt_lines",
            key,
            aad: FileStore.aad(this.task, "checkpoint-events"),
            data: cpEventsCipher,
          }).plainData
        : null;
    // 原子替换：先移除 box.json 标记（读路径立即回落明文直通），再写明文数据
    const meta = this.store.metadata(this.task);
    delete meta.encryption;
    this.store.setMetadata(this.task, meta);
    // 转换后索引失效：删除 box.index（下次 open 惰性重建）
    try {
      unlinkSync(this.store.indexPath(this.task));
    } catch {}
    this.store.writeAtomic(eventsPath, eventsPlain);
    if (snapshotPlain !== null) this.store.writeAtomic(snapshotPath, snapshotPlain);
    if (cpPlain !== null) this.store.writeAtomic(cpPath, cpPlain);
    if (cpEventsPlain !== null) this.store.writeAtomic(cpEventsPath, cpEventsPlain);
    return { task: this.task, decrypted: true };
  }
}

export default LoomBox;