function storeError(code, message) {
  const error = new Error(message ? `${code}: ${message}` : code);
  error.code = code;
  return error;
}

export class IndexedDBStore {
  constructor(options = {}) {
    this.databaseName = options.databaseName || "loombox";
    this.storeName = options.storeName || "boxes";
    this.database = null;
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

  async create(task, agent) {
    if (await this.get(task)) throw storeError("E_BOX_EXISTS", task);
    await this.put(task, agent, "");
  }

  async metadata(task) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    return { task: record.task, agent: record.agent };
  }

  async events(task) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    return record.events || "";
  }

  async saveEvents(task, events) {
    const record = await this.get(task);
    if (!record) throw storeError("E_TASK_NOT_FOUND", task);
    await this._putRecord({ ...record, events, updatedAt: Date.now() });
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
    return record.checkpoint;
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
    await this._putRecord({
      ...record,
      checkpoint,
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
