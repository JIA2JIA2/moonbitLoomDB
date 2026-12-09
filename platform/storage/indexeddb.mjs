function storeError(code, message) {
  const error = new Error(message ? `${code}: ${message}` : code);
  error.code = code;
  return error;
}

// ── 存储加密（encryptBox）常量：与 FileStore/SDK 对齐 ──────────
const ENC_SCHEME = "LOOMBOX-ENC1";
const ENC_ALGO = "chacha20-poly1305";
const ENC_KDF = "pbkdf2-hmac-sha256";
const DEFAULT_KDF_ITERATIONS = 100000;

function randomHex(bytes) {
  const buf = new Uint8Array(bytes);
  // WebCrypto 全平台可用（浏览器 + node 20 globalThis.crypto）
  crypto.getRandomValues(buf);
  return Array.from(buf)
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

export class IndexedDBStore {
  constructor(options = {}) {
    this.databaseName = options.databaseName || "loombox";
    this.storeName = options.storeName || "boxes";
    this.database = null;
    // 加密上下文：passphrase 与 bridge 实例（加密 op 走 bridge 同一条
    // MoonBit 实现）。IndexedDB 事务本身原子，无 FileStore 的断电窗口。
    this.passphrase = options.passphrase !== undefined ? options.passphrase : null;
    this.cryptoBridge = options.cryptoBridge || null;
    this.cryptoKeys = new Map();
  }

  async requireKey(task, encMeta) {
    if (!this.passphrase) {
      throw storeError(
        "E_KEY_REQUIRED",
        `box ${task} is encrypted; pass passphrase`,
      );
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

  encryptionMeta(record) {
    return (record && record.encryption) || null;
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
    // AAD 绑定盒身份与文件类型：防密文跨盒/跨存储移植。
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
    return (
      await this.cryptoBridge.call({
        op: "decrypt_lines",
        key,
        aad,
        data,
      })
    ).plainData;
  }

  async encryptText(key, nonce, aad, data, clock) {
    return (
      await this.cryptoBridge.call({
        op: "encrypt_text",
        key,
        nonce,
        aad,
        data,
        clock: clock ?? 0,
      })
    ).cipher;
  }

  async decryptText(key, aad, data) {
    return (
      await this.cryptoBridge.call({
        op: "decrypt_text",
        key,
        aad,
        data,
      })
    ).plain;
  }

  async open() {
    if (this.database) return this.database;
    this.database = await new Promise((resolve, reject) => {
      const request = indexedDB.open(this.databaseName, 1);
      request.onupgradeneeded = () => {
        const database = request.result;
        if (!database.objectStoreNames.contains(this.storeName)) {
          database.createObjectStore(this.storeName, { keyPath: "task" });
        }
      };
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    });
    return this.database;
  }

  async _putRecord(record) {
    const database = await this.open();
    await new Promise((resolve, reject) => {
      const transaction = database.transaction(this.storeName, "readwrite");
      transaction.objectStore(this.storeName).put(record);
      transaction.oncomplete = () => resolve();
      transaction.onerror = () => reject(transaction.error);
    });
  }

  async put(task, agent, events) {
    await this._putRecord({ task, agent, events, updatedAt: Date.now() });
  }

  async get(task) {
    const database = await this.open();
    return await new Promise((resolve, reject) => {
      const request = database
        .transaction(this.storeName, "readonly")
        .objectStore(this.storeName)
        .get(task);
      request.onsuccess = () => resolve(request.result || null);
      request.onerror = () => reject(request.error);
    });
  }

  async create(task, agent, encrypt = false) {
    if (await this.get(task)) throw storeError("E_BOX_EXISTS", task);
    if (encrypt && !this.passphrase) {
      throw storeError(
        "E_KEY_REQUIRED",
        "create with encrypt requires passphrase",
      );
    }
    const record = { task, agent, events: "", updatedAt: Date.now() };
    if (encrypt) record.encryption = this.newEncryptionMeta();
    await this._putRecord(record);
  }

  async metadata(task) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    const meta = { task: record.task, agent: record.agent };
    if (record.encryption) meta.encryption = record.encryption;
    return meta;
  }

  // ── 读写透明加解密（明文盒直通；IndexedDB 事务原子 = 断电安全）──

  async events(task) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    const enc = this.encryptionMeta(record);
    const raw = record.events || "";
    if (!enc) return raw;
    if (!raw.trim()) return "";
    const key = await this.requireKey(task, enc);
    return await this.decryptLines(key, this.aad(task, "events"), raw);
  }

  async saveEvents(task, events) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    const enc = this.encryptionMeta(record);
    let stored = events;
    if (enc && events.trim()) {
      const key = await this.requireKey(task, enc);
      stored = await this.encryptLines(
        key,
        randomHex(8),
        this.aad(task, "events"),
        events,
      );
    }
    await this._putRecord({ ...record, events: stored, updatedAt: Date.now() });
  }

  async list() {
    const records = await this._allRecords();
    return records
      .map((record) => ({ task: record.task, agent: record.agent }))
      .sort((a, b) => a.task.localeCompare(b.task));
  }

  async _allRecords() {
    const database = await this.open();
    return await new Promise((resolve, reject) => {
      const request = database
        .transaction(this.storeName, "readonly")
        .objectStore(this.storeName)
        .getAll();
      request.onsuccess = () => resolve(request.result || []);
      request.onerror = () => reject(request.error);
    });
  }

  async remove(task) {
    const database = await this.open();
    await new Promise((resolve, reject) => {
      const transaction = database.transaction(this.storeName, "readwrite");
      transaction.objectStore(this.storeName).delete(task);
      transaction.oncomplete = () => resolve();
      transaction.onerror = () => reject(transaction.error);
    });
  }

  // ── checkpoint 管理（与 FileStore 对齐，存储在记录内）──────────

  checkpointPath(task) {
    return `indexeddb://${this.databaseName}/${this.storeName}/${task}/checkpoint.json`;
  }

  checkpointEventsPath(task) {
    return `indexeddb://${this.databaseName}/${this.storeName}/${task}/checkpoint.events.jsonl`;
  }

  async hasCheckpoint(task) {
    const record = await this.get(task);
    return Boolean(record && record.checkpoint && typeof record.checkpointEvents === "string");
  }

  async readCheckpoint(task) {
    const record = await this.get(task);
    if (!record || !record.checkpoint) throw storeError("E_NO_CHECKPOINT", task);
    const enc = this.encryptionMeta(record);
    if (!enc) return record.checkpoint;
    const key = await this.requireKey(task, enc);
    const plain = await this.decryptText(
      key,
      this.aad(task, "checkpoint"),
      record.checkpoint,
    );
    return JSON.parse(plain);
  }

  async deltaEvents(task) {
    if (!(await this.hasCheckpoint(task))) return await this.events(task);
    const checkpoint = await this.readCheckpoint(task);
    const cpClock = Number(checkpoint.clock || 0);
    return (await this.events(task))
      .split(/\r?\n/)
      .filter((line) => {
        if (!line.trim()) return false;
        const event = JSON.parse(line);
        return Number(event.clock ?? event.lamport ?? 0) > cpClock;
      })
      .join("\n");
  }

  async writeCheckpoint(task, clock, checkpointEvents, stateHash) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    const checkpoint = { task, clock, timestamp: Math.floor(Date.now() / 1000) };
    if (stateHash) checkpoint.stateHash = stateHash;
    const enc = this.encryptionMeta(record);
    let storedCheckpoint = checkpoint;
    if (enc) {
      // 加密路径：checkpoint 文本容器加密后存字符串；明文路径保持对象
      // （旧契约，readCheckpoint 直接返回）。
      const key = await this.requireKey(task, enc);
      const checkpointText = `${JSON.stringify(checkpoint, null, 2)}\n`;
      storedCheckpoint = await this.encryptText(
        key,
        randomHex(12),
        this.aad(task, "checkpoint"),
        checkpointText,
        clock,
      );
      if (checkpointEvents.trim()) {
        checkpointEvents = await this.encryptLines(
          key,
          randomHex(8),
          this.aad(task, "checkpoint-events"),
          checkpointEvents,
        );
      }
    }
    await this._putRecord({
      ...record,
      checkpoint: storedCheckpoint,
      checkpointEvents,
      updatedAt: Date.now(),
    });
    return checkpoint;
  }

  async clearCheckpoint(task) {
    const record = await this.get(task);
    if (!record) return;
    const { checkpoint, checkpointEvents, ...rest } = record;
    await this._putRecord({ ...rest, updatedAt: Date.now() });
  }
}

export default IndexedDBStore;
