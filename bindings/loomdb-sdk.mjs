import { appendFileSync, existsSync, mkdirSync, readFileSync, readdirSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { spawnSync } from "node:child_process";

const here = dirname(fileURLToPath(import.meta.url));
const repo = resolve(here, "..");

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

class Bridge {
  constructor(explicit) {
    this.path = findBridge(explicit);
  }

  // 拆分 payload：data/otherData 非空时替换为 "@@stdin" 标记并作为独立 stdin 段传输
  // （每段以独立行 __END__ 结束，data 段在前、otherData 段在后——与 bridge 协议一致）。
  // 大数据因此不嵌 argv，规避 E2BIG；空数据则整个字段不传。
  // 同时声明 protocolVersion=2：bridge 下 apply 仅回传 appendedEvents 增量；
  // 旧 bridge 忽略未知字段，仍回全量 events（能力探测降级）。
  _prepare(payload) {
    const prepared = {
      ...payload,
      protocolVersion: payload.protocolVersion ?? 2,
    };
    const segments = [];
    const data = prepared.data;
    if (typeof data === "string" && data.trim()) {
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
    return result;
  }
}

class FileStore {
  constructor(root = ".loombox") {
    this.root = resolve(String(root));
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

  create(task, agent) {
    if (existsSync(this.metadataPath(task))) {
      throw new LoomError("E_BOX_EXISTS", task);
    }
    mkdirSync(this.taskDir(task), { recursive: true });
    writeFileSync(
      this.metadataPath(task),
      `${JSON.stringify({ task, agent }, null, 2)}\n`,
      "utf8",
    );
    writeFileSync(this.eventsPath(task), "", "utf8");
  }

  metadata(task) {
    if (!existsSync(this.metadataPath(task))) {
      throw new LoomError("E_TASK_NOT_FOUND", task);
    }
    return JSON.parse(readFileSync(this.metadataPath(task), "utf8"));
  }

  events(task) {
    if (!existsSync(this.eventsPath(task))) {
      throw new LoomError("E_TASK_NOT_FOUND", task);
    }
    return readFileSync(this.eventsPath(task), "utf8");
  }

  saveEvents(task, events) {
    writeFileSync(this.eventsPath(task), events, "utf8");
  }

  snapshotPath(task) {
    return join(this.taskDir(task), "box.snapshot");
  }

  hasSnapshot(task) {
    return existsSync(this.snapshotPath(task));
  }

  snapshot(task) {
    return readFileSync(this.snapshotPath(task), "utf8");
  }

  saveSnapshot(task, snapshot) {
    if (snapshot === undefined || snapshot === null) {
      // bridge 省略 snapshot = 无 compact 基座：删除可能陈旧的旧文件，
      // 避免 _data() 误用过期快照（回退 events.jsonl）——对齐 Python save_snapshot
      try {
        unlinkSync(this.snapshotPath(task));
      } catch {}
      return;
    }
    writeFileSync(this.snapshotPath(task), snapshot, "utf8");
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
    return JSON.parse(readFileSync(path, "utf8"));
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
    writeFileSync(
      this.checkpointPath(task),
      `${JSON.stringify(checkpoint, null, 2)}\n`,
      "utf8",
    );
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
  }

  static create(task, options = {}) {
    const agent = options.agent || "agent:planner";
    const store = new FileStore(options.root || ".loombox");
    store.create(task, agent);
    return new LoomBox(store, task, agent, new Bridge(options.bridge));
  }

  static open(task, options = {}) {
    const store = new FileStore(options.root || ".loombox");
    const meta = store.metadata(task);
    return new LoomBox(
      store,
      task,
      options.agent || meta.agent || "agent:planner",
      new Bridge(options.bridge),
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
  _data() {
    return this.store.hasSnapshot(this.task)
      ? this.store.snapshot(this.task)
      : this.events();
  }

  _apply(ops) {
    const result = this.bridge.call({
      op: "apply",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      ops,
    });
    const appended = result.appendedEvents;
    if (appended !== undefined && appended !== null) {
      // 协议 v2：bridge 只回传本次新增事件 → 追加写盘 O(增量)，写内容与
      // bridge store 尾部严格一致；空串表示本次无新增事件。
      if (appended) {
        appendFileSync(this.store.eventsPath(this.task), appended, "utf8");
      }
    } else {
      // 旧 bridge（无 v2 感知）：回退全量覆盖写盘
      this.store.saveEvents(this.task, result.events);
    }
    this.store.saveSnapshot(this.task, result.snapshot);
    return result;
  }

  stateHash() {
    // 轻量只读 op：bridge 命中缓存后 O(1)，避免全量 events/snapshot 序列化
    return this.bridge.call({
      op: "state_hash",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    }).stateHash;
  }

  set(field, value) {
    return this._apply([{ op: "set_task", field, value }]);
  }

  fact(subject, predicate, object, source) {
    const op = { op: "put_fact", subject, predicate, object };
    if (source) op.source = source;
    return this._apply([op]);
  }

  observe(tool, status, summary, outputRef) {
    const op = { op: "add_observation", tool, status, summary };
    if (outputRef) op.outputRef = outputRef;
    return this._apply([op]);
  }

  decide(question, choice, rationale, options = {}) {
    const op = { op: "add_decision", question, choice, rationale };
    if (options.supersedes) op.supersedes = options.supersedes;
    if (options.dependsOn) op.dependsOn = options.dependsOn;
    return this._apply([op]);
  }

  artifact(name, uri, contentHash) {
    return this._apply([{ op: "add_artifact", name, uri, contentHash }]);
  }

  retractFact(subject, predicate) {
    return this._apply([{ op: "retract_fact", subject, predicate }]);
  }

  retractObservation(observationId) {
    return this._apply([{ op: "retract_observation", observationId }]);
  }

  retractArtifact(artifactId) {
    return this._apply([{ op: "retract_artifact", artifactId }]);
  }

  retractDecision(decisionId) {
    return this._apply([{ op: "retract_decision", decisionId }]);
  }

  clearField(field) {
    return this._apply([{ op: "clear_task_field", field }]);
  }

  policy(key, value, options = {}) {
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

  permission(agent, access) {
    return this._apply([{ op: "set_permission", agent, access }]);
  }

  sensitive(field, sensitive = true) {
    return this._apply([{ op: "set_sensitive", field, sensitive: !!sensitive }]);
  }

  visibility(field, agent, visible = true) {
    return this._apply([
      { op: "set_field_visibility", field, agent, visible: !!visible },
    ]);
  }

  context(options = {}) {
    const payload = {
      op: "context",
      taskId: this.task,
      agentId: options.agent || this.agent,
      data: this._data(),
    };
    if (options.view) payload.view = options.view;
    if (options.asOf) payload.asOf = options.asOf;
    if (options.sort) payload.sort = options.sort;
    return this.bridge.call(payload).context;
  }

  why(field) {
    return this.bridge.call({
      op: "why",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      field,
    }).why;
  }

  next(options = {}) {
    return this.bridge.call({
      op: "next",
      taskId: this.task,
      agentId: options.agent || this.agent,
      data: this._data(),
    }).actions;
  }

  health() {
    return this.bridge.call({
      op: "health",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    }).health;
  }

  check() {
    return this.health();
  }

  timeline() {
    return this.bridge.call({
      op: "timeline",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    }).timeline;
  }

  causal() {
    return this.bridge.call({
      op: "causal",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    }).edges;
  }

  audit() {
    return this.bridge.call({
      op: "audit",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
    }).audit;
  }

  snapshot(clock) {
    const payload = {
      op: "snapshot",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      reload: true,
    };
    if (clock !== undefined && clock !== null) payload.clock = clock;
    const result = this.bridge.call(payload);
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

  restoreFromCheckpoint() {
    if (!this.store.hasCheckpoint(this.task)) {
      throw new LoomError("E_NO_CHECKPOINT", this.task);
    }
    const checkpointEvents = readFileSync(
      this.store.checkpointEventsPath(this.task),
      "utf8",
    );
    const delta = this.store.deltaEvents(this.task);
    const result = this.bridge.call({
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

  merge(other) {
    const result = this.bridge.call({
      op: "merge",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      otherData: other._data(),
      otherTaskId: other.task,
    });
    this.store.saveEvents(this.task, result.events);
    this.store.saveSnapshot(this.task, result.snapshot);
    return result;
  }

  fork(newTaskId) {
    if (!newTaskId || newTaskId === this.task) {
      throw new LoomError(
        "E_INVALID_ARGUMENT",
        `newTaskId must differ from ${this.task}`,
      );
    }
    const result = this.bridge.call({
      op: "fork",
      taskId: this.task,
      agentId: this.agent,
      data: this._data(),
      newTaskId,
    });
    const dir = this.store.taskDir(newTaskId);
    mkdirSync(dir, { recursive: true });
    writeFileSync(
      join(dir, "box.json"),
      `${JSON.stringify({ task: newTaskId, agent: this.agent }, null, 2)}\n`,
      "utf8",
    );
    this.store.saveEvents(newTaskId, result.events);
    this.store.saveSnapshot(newTaskId, result.snapshot);
    return new LoomBox(this.store, newTaskId, this.agent, this.bridge);
  }
}

export default LoomBox;