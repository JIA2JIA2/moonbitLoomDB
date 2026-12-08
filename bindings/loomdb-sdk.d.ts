export interface LoomBoxOptions {
  agent?: string;
  root?: string;
  bridge?: string;
}

export interface ContextOptions {
  agent?: string;
  view?: string;
  asOf?: string;
  sort?: string;
}

export type JsonRecord = Record<string, unknown>;

export class LoomError extends Error {
  code: string;
}

/**
 * 0.3.0 起 JS SDK 常驻 bridge 化：实例方法全部 async（node 无阻塞 IPC），
 * 调用方须 await。`create` / `open` / `list` / `events` / `check` 仅操作
 * 本地元数据与文件，保持同步。SDK 为单进程独占假设：外部进程改写
 * events.jsonl 后须重开实例或置 LOOMBOX_BRIDGE_PERSISTENT=0。
 */
export class LoomBox {
  static create(task: string, options?: LoomBoxOptions): LoomBox;
  static open(task: string, options?: LoomBoxOptions): LoomBox;
  static list(options?: { root?: string }): JsonRecord[];
  readonly task: string;
  readonly agent: string;
  readonly eventsPath: string;
  events(): string;
  stateHash(): Promise<string>;
  set(field: string, value: string): Promise<JsonRecord>;
  fact(subject: string, predicate: string, object: string, source?: string): Promise<JsonRecord>;
  observe(tool: string, status: string, summary: string, outputRef?: string): Promise<JsonRecord>;
  decide(
    question: string,
    choice: string,
    rationale: string,
    options?: { supersedes?: string; dependsOn?: string[] },
  ): Promise<JsonRecord>;
  artifact(name: string, uri: string, contentHash: string): Promise<JsonRecord>;
  retractFact(subject: string, predicate: string): Promise<JsonRecord>;
  retractObservation(observationId: string): Promise<JsonRecord>;
  retractArtifact(artifactId: string): Promise<JsonRecord>;
  retractDecision(decisionId: string): Promise<JsonRecord>;
  clearField(field: string): Promise<JsonRecord>;
  policy(key: string, value: string, options?: { enabled?: boolean; scope?: string }): Promise<JsonRecord>;
  permission(agent: string, access: "read" | "write" | "none"): Promise<JsonRecord>;
  context(options?: ContextOptions): Promise<JsonRecord>;
  why(field: string): Promise<JsonRecord>;
  next(options?: { agent?: string }): Promise<JsonRecord[]>;
  health(): Promise<JsonRecord>;
  check(): JsonRecord;
  timeline(): Promise<JsonRecord[]>;
  causal(): Promise<JsonRecord[]>;
  audit(): Promise<string>;
  merge(other: LoomBox): Promise<JsonRecord>;
  fork(newTaskId: string): Promise<LoomBox>;
  snapshot(clock?: number): Promise<JsonRecord>;
  restoreFromCheckpoint(): Promise<JsonRecord>;
}

export default LoomBox;
