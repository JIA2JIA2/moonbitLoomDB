// ──────────────────────────────────────────────────────────────
// J5：OPFS（Origin Private File System）存储适配层
//
// 与 IndexedDBStore 同接口，但用 OPFS 文件系统持久化。OPFS 适合大文件
// （事件日志、快照）——浏览器原生、原子写入、配额比 IndexedDB 更大。
//
// 浏览器环境：navigator.storage.getDirectory() → FileSystemDirectoryHandle
// Node.js 测试：注入内存 mock（MemoryOPFS）。
// ──────────────────────────────────────────────────────────────

function storeError(code, message) {
  const error = new Error(message ? `${code}: ${message}` : code);
  error.code = code;
  return error;
}

// ── 加密常量（与 IndexedDBStore / FileStore 对齐）─────────────
const ENC_SCHEME = "LOOMBOX-ENC1";
const ENC_ALGO = "chacha20-poly1305";
const ENC_KDF = "pbkdf2-hmac-sha256";
const DEFAULT_KDF_ITERATIONS = 100000;

function randomHex(bytes) {
  const buf = new Uint8Array(bytes);
  crypto.getRandomValues(buf);
  return Array.from(buf)
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

// ── 内存 OPFS mock（Node.js 测试用）───────────────────────────
class MemoryOPFS {
  constructor() {
    this.files = new Map(); // path → string content
  }

  async getFile(path, create = false) {
    if (!this.files.has(path)) {
      if (create) {
        this.files.set(path, "");
      } else {
        return null;
      }
    }
    return {
      path,
      read: async () => this.files.get(path) || "",
      write: async (content) => {
        this.files.set(path, content);
      },
      remove: async () => {
        this.files.delete(path);
      },
    };
  }

  async list(dirPath) {
    const prefix = dirPath.endsWith("/") ? dirPath : dirPath + "/";
    const tasks = new Set();
    for (const path of this.files.keys()) {
      if (path.startsWith(prefix)) {
        const relative = path.slice(prefix.length);
        const parts = relative.split("/");
        if (parts.length >= 2 && parts[0]) {
          // root/task/file → task 是第一级目录名
          tasks.add(parts[0]);
        }
      }
    }
    return Array.from(tasks).sort();
  }
}

// ── OPFSStore ─────────────────────────────────────────────────

export class OPFSStore {
  constructor(options = {}) {
    this.rootName = options.rootName || "loombox";
    this.opfs = options.opfs || null; // 浏览器注入 navigator.storage.getDirectory()
    this.passphrase = options.passphrase !== undefined ? options.passphrase : null;
    this.cryptoBridge = options.cryptoBridge || null;
    this.cryptoKeys = new Map();
  }

  // ── 路径工具 ──────────────────────────────────────────────
  _dir(task) {
    return `${this.rootName}/${task}`;
  }
  _metaPath(task) {
    return `${this._dir(task)}/box.json`;
  }
  _eventsPath(task) {
    return `${this._dir(task)}/events.jsonl`;
  }
  _snapshotPath(task) {
    return `${this._dir(task)}/box.snapshot`;
  }
  _checkpointPath(task) {
    return `${this._dir(task)}/checkpoint.json`;
  }
  _checkpointEventsPath(task) {
    return `${this._dir(task)}/checkpoint.events.jsonl`;
  }

  // ── 加密（与 IndexedDBStore 对齐）─────────────────────────
  async requireKey(task, encMeta) {
    if (!this.passphrase) {
      throw storeError("E_KEY_REQUIRED", `box ${task} is encrypted; pass passphrase`);
    }
    const cacheKey = `${this.passphrase}\u0000${encMeta.salt}\u0000${encMeta.iterations}`;
    if (!this.cryptoKeys.has(cacheKey)) {
      const result = await this.cryptoBridge.call({
        op: "derive_key",
        passphrase: this.passphrase,
        salt: encMeta.salt,
        iterations: Number(encMeta.iterations || DEFAULT_KDF_ITERATIONS),
      });
      this.cryptoKeys.set(cacheKey, result.key);
    }
    return this.cryptoKeys.get(cacheKey);
  }

  newEncryptionMeta(iterations) {
    return {
      scheme: ENC_SCHEME,
      algo: ENC_ALGO,
      kdf: ENC_KDF,
      salt: randomHex(16),
      iterations: iterations || DEFAULT_KDF_ITERATIONS,
    };
  }

  aad(task, kind) {
    return `${task}:${kind}`;
  }

  async encryptLines(key, nonceSeed, aad, data) {
    const result = await this.cryptoBridge.call({
      op: "encrypt_lines",
      key,
      nonceSeed,
      aad,
      data,
    });
    return `${result.cipherData}\n`;
  }

  async decryptLines(key, aad, data) {
    return (await this.cryptoBridge.call({
      op: "decrypt_lines",
      key,
      aad,
      data,
    })).plainData;
  }

  async encryptText(key, nonce, aad, data, clock) {
    return (await this.cryptoBridge.call({
      op: "encrypt_text",
      key,
      nonce,
      aad,
      data,
      clock: clock ?? 0,
    })).cipher;
  }

  async decryptText(key, aad, data) {
    return (await this.cryptoBridge.call({
      op: "decrypt_text",
      key,
      aad,
      data,
    })).plain;
  }

  // ── 核心 CRUD ─────────────────────────────────────────────

  async create(task, agent, encrypt = false) {
    const existing = await this._readJSON(this._metaPath(task));
    if (existing) throw storeError("E_BOX_EXISTS", task);
    if (encrypt && !this.passphrase) {
      throw storeError("E_KEY_REQUIRED", "create with encrypt requires passphrase");
    }
    const meta = { task, agent, createdAt: Date.now() };
    if (encrypt) meta.encryption = this.newEncryptionMeta();
    await this._writeJSON(this._metaPath(task), meta);
    await this._writeText(this._eventsPath(task), "");
  }

  async metadata(task) {
    const meta = await this._readJSON(this._metaPath(task));
    if (!meta) throw storeError("E_TASK_NOT_FOUND", task);
    const result = { task: meta.task, agent: meta.agent };
    if (meta.encryption) result.encryption = meta.encryption;
    return result;
  }

  async events(task) {
    const meta = await this.metadata(task);
    const raw = await this._readText(this._eventsPath(task));
    if (!meta.encryption) return raw;
    if (!raw.trim()) return "";
    const key = await this.requireKey(task, meta.encryption);
    return await this.decryptLines(key, this.aad(task, "events"), raw);
  }

  async saveEvents(task, events) {
    const meta = await this.metadata(task);
    let stored = events;
    if (meta.encryption && events.trim()) {
      const key = await this.requireKey(task, meta.encryption);
      stored = await this.encryptLines(key, randomHex(8), this.aad(task, "events"), events);
    }
    await this._writeText(this._eventsPath(task), stored);
  }

  async list() {
    const tasks = await this.opfs.list(this.rootName);
    const results = [];
    for (const task of tasks) {
      try {
        const meta = await this.metadata(task);
        results.push({ task: meta.task, agent: meta.agent });
      } catch {
        // 跳过损坏目录
      }
    }
    return results.sort((a, b) => a.task.localeCompare(b.task));
  }

  async remove(task) {
    const metaPath = this._metaPath(task);
    const meta = await this._readJSON(metaPath);
    if (!meta) throw storeError("E_TASK_NOT_FOUND", task);
    await this._removeFile(this._eventsPath(task));
    await this._removeFile(this._snapshotPath(task));
    await this._removeFile(this._checkpointPath(task));
    await this._removeFile(this._checkpointEventsPath(task));
    await this._removeFile(metaPath);
  }

  // ── checkpoint（与 IndexedDBStore 对齐）────────────────────

  async hasCheckpoint(task) {
    const cp = await this._readJSON(this._checkpointPath(task));
    return cp !== null;
  }

  async readCheckpoint(task) {
    const meta = await this.metadata(task);
    let cp = await this._readJSON(this._checkpointPath(task));
    if (!cp) throw storeError("E_NO_CHECKPOINT", task);
    if (!meta.encryption) return cp;
    // 加密路径：checkpoint 是密文字符串
    const key = await this.requireKey(task, meta.encryption);
    const plain = await this.decryptText(key, this.aad(task, "checkpoint"), cp.cipher);
    return JSON.parse(plain);
  }

  async writeCheckpoint(task, clock, checkpointEvents, stateHash) {
    const meta = await this.metadata(task);
    const checkpoint = { task, clock, timestamp: Math.floor(Date.now() / 1000) };
    if (stateHash) checkpoint.stateHash = stateHash;
    if (meta.encryption) {
      const key = await this.requireKey(task, meta.encryption);
      const checkpointText = `${JSON.stringify(checkpoint, null, 2)}\n`;
      const cipher = await this.encryptText(
        key, randomHex(12), this.aad(task, "checkpoint"), checkpointText, clock,
      );
      await this._writeJSON(this._checkpointPath(task), { cipher });
      if (checkpointEvents.trim()) {
        const encryptedEvents = await this.encryptLines(
          key, randomHex(8), this.aad(task, "checkpoint-events"), checkpointEvents,
        );
        await this._writeText(this._checkpointEventsPath(task), encryptedEvents);
      }
    } else {
      await this._writeJSON(this._checkpointPath(task), checkpoint);
      if (checkpointEvents.trim()) {
        await this._writeText(this._checkpointEventsPath(task), checkpointEvents);
      }
    }
    return checkpoint;
  }

  async clearCheckpoint(task) {
    await this._removeFile(this._checkpointPath(task));
    await this._removeFile(this._checkpointEventsPath(task));
  }

  // ── 底层文件操作（浏览器 OPFS / 内存 mock 通用）─────────────

  async _readJSON(path) {
    const text = await this._readText(path);
    if (text === null) return null;
    if (!text.trim()) return null;
    try {
      return JSON.parse(text);
    } catch {
      return null;
    }
  }

  async _writeJSON(path, obj) {
    await this._writeText(path, JSON.stringify(obj, null, 2) + "\n");
  }

  async _readText(path) {
    const file = await this.opfs.getFile(path);
    if (!file) return null;
    return await file.read();
  }

  async _writeText(path, content) {
    const file = await this.opfs.getFile(path, true);
    await file.write(content);
  }

  async _removeFile(path) {
    const file = await this.opfs.getFile(path);
    if (file) await file.remove();
  }
}

export { MemoryOPFS };
export default OPFSStore;
