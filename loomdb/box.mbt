///|
struct FactState {
  object : String
  event_id : String
  retracted : Bool
  valid_from : String?
  valid_to : String?
  source : String?
  confidence : Double?
}

///|
struct FieldState {
  value : String
  event_id : String
}

///|
struct DecisionState {
  id : String
  question : String
  choice : String
  rationale : String
  supersedes : String?
  mut superseded_by : String?
  depends_on : Array[String]
}

///|
struct ObservationState {
  id : String
  tool : String
  status : String
  summary : String
  task_id : String
  output_ref : String?
}

///|
struct ArtifactState {
  id : String
  name : String
  uri : String
  content_hash : String
}

///|
struct PolicyState {
  scope : String
  key : String
  value : String
  enabled : Bool
}

///|
struct ActionState {
  id : String
  key : String
  description : String
  priority : String
  depends_on : Array[String]
  requires_approval : Bool
  retry_delay : Int32
  retry_max : Int32
  attempts : Int32
  status : String
  observation_id : String
  plan_id : String
}

///|
struct DependencyState {
  event_id : String
}

///|
struct BoxBase {
  events_dropped : Int32
  last_event_id : String
  clock : Int32
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
  // P2-13：compact 后的向量归约态（VectorSet 事件归约进 base，否则 compact 丢向量）
  vectors : Map[String, Array[Double]]
}

///|
pub struct Box {
  task_id : String
  agent_id : String
  mut template : String?
  mut slots : Array[BoxSlot]
  mut clock : Int32
  mut events : Array[Event]
  mut base : BoxBase?
  mut now : String
  facts : Map[String, FactState]
  tasks : Map[String, Map[String, FieldState]]
  decisions : Map[String, DecisionState]
  decision_ids : Array[String]
  observations : Map[String, ObservationState]
  observation_ids : Array[String]
  artifacts : Map[String, ArtifactState]
  artifact_ids : Array[String]
  policies : Map[String, PolicyState]
  actions : Map[String, ActionState]
  action_ids : Array[String]
  merge_strategies : Map[String, String]
  permissions : Map[String, String]
  field_visibility : Map[String, Bool]
  sensitive_fields : Map[String, Bool]
  // G7 脱敏策略旁路表：field → 模式（full/partial/hash）。**不进 canonical、
  // 不进 stateHash**——纯展示层归约态（从 SecuritySet("smode",...) 事件派生），
  // 与 sensitive_fields 同生命周期但不污染 stateHash 契约。缺省即 full（=原 ***）。
  sensitive_modes : Map[String, String]
  // G5 权限模型扩展旁路表：**不进 canonical、不进 stateHash**（纯本地策略）。
  // - agent_roles：agent → 角色名（如 admin/viewer），角色映射在权限解析时
  //   归约为默认 access。
  // - group_members：组名 → 成员列表（从 SecuritySet("group_member",...) 派生）。
  // - group_perms：组名 → access（read/write/none），成员继承组权限。
  agent_roles : Map[String, String]
  group_members : Map[String, String]
  group_perms : Map[String, String]
  /// I2 命名引用旁路表：ref_name → event_id。**不进 canonical、不进 stateHash**
  ///——纯本地命名指针（从 SecuritySet("ref", name, "", event_id) 事件派生），
  /// 与 fork（独立 box 副本）语义区分：named_ref 是同盒内的轻量时间点标签。
  named_refs : Map[String, String]
  /// I5 行动增强旁路表（均不进 canonical/stateHash）：
  /// - action_completions：action_id → 完成度 ratio（"0.0"-"1.0" 字符串）。
  /// - action_milestones：action_id → 里程碑名。
  /// - action_due_dates：action_id → 截止时间 ISO 8601。
  /// 三者均从 SecuritySet("action_completion"/"action_milestone"/"action_due",
  /// action_id, "", value) 事件派生，与 named_refs 同模式。
  action_completions : Map[String, String]
  action_milestones : Map[String, String]
  action_due_dates : Map[String, String]
  mut integrity_ledger : String?
  dependencies : Map[String, DependencyState]
  // P2-13：盒内持久向量（id → 浮点分量）——VectorSet 事件归约态，落盘
  // 走 events.jsonl（事件行）+快照（base 段），bundle 跨端同步走既有通道
  vectors : Map[String, Array[Double]]
  mut search_index_cache : Array[SearchHit]?
  mut search_index_id_index : Map[String, Int32]
  /// P1-a 倒排索引（3-gram 文本 + kind/field 精确匹配），与 search_index 同生命周期
  mut inverted_index_cache : InvertedIndex?
  // P2-11 字段级范围索引（valid_from 升序条目，query_facts 用）——invalidate
  // 后惰性重建（同 inverted_index 缓存模式）
  mut fact_range_index_cache : Array[FactRangeEntry]?
  /// P1-c 版本向量增量缓存：author → max clock（None=未初始化）
  mut agent_clocks_cache : Map[String, Int32]?
  /// C5 IVF 向量索引缓存（近似检索 opt-in）——VectorSet 写时精确失效、
  /// invalidate 惰性重建（同 inverted_index 缓存模式）
  mut ivf_index_cache : IvfIndex?
  mut event_index_cache : (Array[Event], Map[String, Int32], Int32)?
  mut cache_version : Int32
  /// H4 只读副本标志：true 时所有用户写路径（can_write 检查点）被拒绝，
  /// 但内部再同步路径（apply_events_incremental / merge_events / apply_one_event）
  /// 不受影响——副本可被运维者从源端重放同步。旁路归约态，**不进 canonical、
  /// 不进 stateHash**（纯本地策略，与 permissions 同生命周期）。
  mut read_only : Bool
  mut state_hash_cache : String?
  /// 已 replay 到的最大 clock（rebuild 增量 apply 优化）
  mut replayed_clock : Int32
  /// 最后一次 rebuild 时 replay 的 events 数量（快速路径检测 events 集合变化）
  mut replayed_count : Int32
  /// 进入批量增量 apply（apply_delta_events）前的 replayed_clock 快照（= 前缀
  /// 最大 clock）。-1 = 无 pending 批量；rebuild 纯追加快速路径据此判定
  /// 「尾段事件全部晚于前缀」——O(增量) 收尾的前提。rebuild 收尾统一重置 -1。
  mut append_base_clock : Int32
  /// B6 asOf 重放游标：上次 snapshot_at 的 (前缀事件数, 前缀盒)。顺序/递增
  /// 时点查询 O(增量) 续放、同时点重复查询零重放，倒退时点全量重建。
  /// 纯缓存（可随时重建）：写路径经 invalidate_caches（rebuild 系）与
  /// incremental_update_caches（append 系）清空；前缀盒独立于主盒，续放
  /// 不触碰主盒状态（B6 wbtest 逐字节对照锁死等价性）。
  mut asof_cursor : (Int32, Box)?
  /// E3 冲突日志增量缓存（ConflictLogState：entries + 两键域 last 追踪）。
  /// 增量推进在 append 尾 / merge_events 增量路径收尾（merge_strategies
  /// 终态下 conflict_log_track）；事件集替换/重排（rebuild 系）由
  /// invalidate_caches 清空 → 惰性全扫重建。
  mut conflict_log_cache : ConflictLogState?
  /// canonical() 输出缓存（5000 facts → ~400KB 大字符串生成 + join 省掉）
  mut canonical_cache : String?
  /// B3 增量 canonical 行级缓存（锚定自愈）。key = 类型前缀 + 状态键
  /// （f/d/t），value = (锚 event_id, 行串)。行内容由锚唯一确定——状态
  /// 最后写事件的 event_id（同 id 必同状态：事件重放确定性 + id 唯一）。
  /// 写路径零埋设：写后锚不匹配 → 行自动重生成；rebuild 重放后锚匹配 →
  /// 行复用（invalidate 不清此缓存）。锚不匹配只造成缓存 miss 回退，
  /// 不会产生脏行。
  canonical_line_cache : Map[String, (String, String)]
  /// 引用索引缓存：dependencies()/dependency_views()/dangling 复用，状态变更时清空。
  mut reference_index_cache : ReferenceIndex?
  /// 碰撞消解辅助索引：origin/display → 存储键集合，避免 apply/查询线性扫描。
  decision_origin_index : Map[String, Array[String]]
  decision_display_index : Map[String, Array[String]]
  observation_origin_index : Map[String, Array[String]]
  observation_display_index : Map[String, Array[String]]
  artifact_origin_index : Map[String, Array[String]]
  artifact_display_index : Map[String, Array[String]]
  artifact_hash_index : Map[String, Array[String]]
  action_origin_index : Map[String, Array[String]]
  action_display_index : Map[String, Array[String]]
}

///|
fn template_slots(name : String) -> Array[BoxSlot]? {
  if name == "bugfix" {
    Some([
      {
        kind: "field",
        name: "status",
        // I7：status 限定枚举值集
        value_type: Some("enum:open,in_progress,blocked,done"),
      },
      {
        kind: "field",
        name: "owner",
        // I7：owner 须为合法 agent_id
        value_type: Some("agent"),
      },
      { kind: "decision", name: "current", value_type: None, },
      { kind: "observation", name: "tool-result", value_type: None, },
    ])
  } else {
    None
  }
}

///|
/// Agent 标识合法性：非空、无空白/控制字符、不含事件 id 分隔符 '#'。
fn valid_agent_id(agent : String) -> Bool {
  if agent.is_blank() {
    return false
  }
  for ch in agent {
    let code = ch.to_int()
    if code <= 0x20 || code == 0x7F || code == 0x23 {
      return false
    }
  }
  true
}

///|
/// 是否含内部保留分隔符 U+001F（用于 subject/predicate/field/scope/key 复合键拼接）。
/// 含该字符会导致复合键碰撞或导出分片错位，写入时应拒绝。
fn contains_unit_separator(value : String) -> Bool {
  for ch in value {
    if ch.to_int() == 0x1F {
      return true
    }
  }
  false
}

///|
fn new_box(task_id : String, agent_id : String) -> Box {
  {
    task_id,
    agent_id,
    template: None,
    slots: [],
    clock: 0,
    events: [],
    base: None,
    now: "9999-12-31",
    facts: Map([]),
    tasks: Map([]),
    decisions: Map([]),
    decision_ids: [],
    observations: Map([]),
    observation_ids: [],
    artifacts: Map([]),
    artifact_ids: [],
    policies: Map([]),
    actions: Map([]),
    action_ids: [],
    merge_strategies: Map([]),
    permissions: Map([]),
    field_visibility: Map([]),
    sensitive_fields: Map([]),
    sensitive_modes: Map([]),
    agent_roles: Map([]),
    group_members: Map([]),
    group_perms: Map([]),
    named_refs: Map([]),
    action_completions: Map([]),
    action_milestones: Map([]),
    action_due_dates: Map([]),
    integrity_ledger: None,
    dependencies: Map([]),
    vectors: Map([]),
    search_index_cache: None,
    search_index_id_index: Map([]),
    inverted_index_cache: None,
    fact_range_index_cache: None,
    agent_clocks_cache: None,
    ivf_index_cache: None,
    event_index_cache: None,
    cache_version: 0,
    read_only: false,
    state_hash_cache: None,
    replayed_clock: 0,
    replayed_count: 0,
    append_base_clock: -1,
    asof_cursor: None,
    conflict_log_cache: None,
    canonical_cache: None,
    canonical_line_cache: Map([]),
    reference_index_cache: None,
    decision_origin_index: Map([]),
    decision_display_index: Map([]),
    observation_origin_index: Map([]),
    observation_display_index: Map([]),
    artifact_origin_index: Map([]),
    artifact_display_index: Map([]),
    artifact_hash_index: Map([]),
    action_origin_index: Map([]),
    action_display_index: Map([]),
  }
}

///|
fn copy_facts(source : Map[String, FactState]) -> Map[String, FactState] {
  let result : Map[String, FactState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, {
          object: value.object,
          event_id: value.event_id,
          retracted: value.retracted,
          valid_from: value.valid_from,
          valid_to: value.valid_to,
          source: value.source,
          confidence: value.confidence,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_fields(source : Map[String, FieldState]) -> Map[String, FieldState] {
  let result : Map[String, FieldState] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) =>
        result.set(key, { value: value.value, event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_tasks(
  source : Map[String, Map[String, FieldState]],
) -> Map[String, Map[String, FieldState]] {
  let result : Map[String, Map[String, FieldState]] = Map([])
  for task_id in source.keys() {
    match source.get(task_id) {
      Some(fields) => result.set(task_id, copy_fields(fields))
      None => ()
    }
  }
  result
}

///|
fn copy_dependencies(
  source : Map[String, DependencyState],
) -> Map[String, DependencyState] {
  let result : Map[String, DependencyState] = Map([])
  for dependency in source.keys() {
    match source.get(dependency) {
      Some(value) => result.set(dependency, { event_id: value.event_id, })
      None => ()
    }
  }
  result
}

///|
fn copy_decisions(
  source : Map[String, DecisionState],
) -> Map[String, DecisionState] {
  let result : Map[String, DecisionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          question: value.question,
          choice: value.choice,
          rationale: value.rationale,
          supersedes: value.supersedes,
          superseded_by: value.superseded_by,
          depends_on: value.depends_on.copy(),
        })
      None => ()
    }
  }
  result
}

///|
fn copy_observations(
  source : Map[String, ObservationState],
) -> Map[String, ObservationState] {
  let result : Map[String, ObservationState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: value.task_id,
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_artifacts(
  source : Map[String, ArtifactState],
) -> Map[String, ArtifactState] {
  let result : Map[String, ArtifactState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          name: value.name,
          uri: value.uri,
          content_hash: value.content_hash,
        })
      None => ()
    }
  }
  result
}

///|
fn policy_storage_key(scope : String, key : String) -> String {
  scope + "\u{1f}" + key
}

///|
fn copy_policies(source : Map[String, PolicyState]) -> Map[String, PolicyState] {
  let result : Map[String, PolicyState] = Map([])
  for storage_key in source.keys() {
    match source.get(storage_key) {
      Some(value) =>
        result.set(storage_key, {
          scope: value.scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_actions(source : Map[String, ActionState]) -> Map[String, ActionState] {
  let result : Map[String, ActionState] = Map([])
  for id in source.keys() {
    match source.get(id) {
      Some(value) =>
        result.set(id, {
          id: value.id,
          key: value.key,
          description: value.description,
          priority: value.priority,
          depends_on: value.depends_on.copy(),
          requires_approval: value.requires_approval,
          retry_delay: value.retry_delay,
          retry_max: value.retry_max,
          attempts: value.attempts,
          status: value.status,
          observation_id: value.observation_id,
          plan_id: value.plan_id,
        })
      None => ()
    }
  }
  result
}

///|
fn copy_strategies(source : Map[String, String]) -> Map[String, String] {
  let result : Map[String, String] = Map([])
  for field in source.keys() {
    match source.get(field) {
      Some(value) => result.set(field, value)
      None => ()
    }
  }
  result
}

///|
fn copy_bool_map(source : Map[String, Bool]) -> Map[String, Bool] {
  let result : Map[String, Bool] = Map([])
  for key in source.keys() {
    match source.get(key) {
      Some(value) => result.set(key, value)
      None => ()
    }
  }
  result
}

///|
fn copy_vectors(
  vectors : Map[String, Array[Double]],
) -> Map[String, Array[Double]] {
  let out : Map[String, Array[Double]] = Map([])
  for kv in vectors {
    out.set(kv.0, kv.1.copy())
  }
  out
}

///|
fn BoxBase::copy(self : BoxBase) -> BoxBase {
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    vectors: copy_vectors(self.vectors),
    facts: copy_facts(self.facts),
    tasks: copy_tasks(self.tasks),
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations: copy_observations(self.observations),
    observation_ids: self.observation_ids.copy(),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies: copy_policies(self.policies),
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn BoxBase::fork(
  self : BoxBase,
  old_task_id : String,
  new_task_id : String,
) -> BoxBase {
  let tasks : Map[String, Map[String, FieldState]] = Map([])
  for task_id in self.tasks.keys() {
    let key = if task_id == old_task_id { new_task_id } else { task_id }
    match self.tasks.get(task_id) {
      Some(fields) => tasks.set(key, copy_fields(fields))
      None => ()
    }
  }
  let policies : Map[String, PolicyState] = Map([])
  for storage_key in self.policies.keys() {
    match self.policies.get(storage_key) {
      Some(value) => {
        let scope = if value.scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          value.scope
        }
        policies.set(policy_storage_key(scope, value.key), {
          scope,
          key: value.key,
          value: value.value,
          enabled: value.enabled,
        })
      }
      None => ()
    }
  }
  let observations : Map[String, ObservationState] = Map([])
  for id in self.observations.keys() {
    match self.observations.get(id) {
      Some(value) =>
        observations.set(id, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: if value.task_id == old_task_id {
            new_task_id
          } else {
            value.task_id
          },
          output_ref: value.output_ref,
        })
      None => ()
    }
  }
  {
    events_dropped: self.events_dropped,
    last_event_id: self.last_event_id,
    clock: self.clock,
    facts: copy_facts(self.facts),
    tasks,
    decisions: copy_decisions(self.decisions),
    decision_ids: self.decision_ids.copy(),
    observations,
    observation_ids: self.observation_ids.copy(),
    vectors: copy_vectors(self.vectors),
    artifacts: copy_artifacts(self.artifacts),
    artifact_ids: self.artifact_ids.copy(),
    policies,
    actions: copy_actions(self.actions),
    action_ids: self.action_ids.copy(),
    merge_strategies: copy_strategies(self.merge_strategies),
    permissions: copy_strategies(self.permissions),
    field_visibility: copy_bool_map(self.field_visibility),
    sensitive_fields: copy_bool_map(self.sensitive_fields),
    integrity_ledger: self.integrity_ledger,
    dependencies: copy_dependencies(self.dependencies),
  }
}

///|
fn action_depends(csv : String) -> Array[String] {
  let result : Array[String] = []
  for part in csv.split(",") {
    if !part.is_blank() {
      let value = part
        .to_owned()
        .replace_all(old="%2C", new=",")
        .replace_all(old="%25", new="%")
      result.push(value)
    }
  }
  result
}

///|
fn index_add_key(
  index : Map[String, Array[String]],
  name : String,
  key : String,
) -> Unit {
  let keys = index.get_or_init(name, fn() {
    let empty : Array[String] = []
    empty
  })
  if !keys.contains(key) {
    keys.push(key)
  }
}

///|
fn index_remove_key(
  index : Map[String, Array[String]],
  name : String,
  key : String,
) -> Unit {
  match index.get(name) {
    Some(keys) => {
      remove_id_from(keys, key)
      if keys.is_empty() {
        let _ = index.remove(name)
      }
    }
    None => ()
  }
}

///|
fn index_gather(
  index : Map[String, Array[String]],
  name : String,
  into : Map[String, Bool],
) -> Unit {
  match index.get(name) {
    Some(keys) =>
      for key in keys {
        into.set(key, true)
      }
    None => ()
  }
}

///|
/// 在候选存储键中按原语义选键：先按作者匹配，找不到再全局取最小键。
fn best_storage_key(candidates : Map[String, Bool], author : String) -> String {
  let mut best = ""
  for pass in 0..<2 {
    for key in candidates.keys() {
      if pass == 1 || storage_key_author(key) == author {
        if best == "" || compare_storage_key(key, best) < 0 {
          best = key
        }
      }
    }
    if best != "" {
      return best
    }
  }
  best
}

///|
/// 从索引重建：清空后按现有实体逐一注册（用于全量 rebuild / 观测编号规范化）。
fn Box::rebuild_entity_indexes(self : Box) -> Unit {
  self.decision_origin_index.clear()
  self.decision_display_index.clear()
  self.observation_origin_index.clear()
  self.observation_display_index.clear()
  self.artifact_origin_index.clear()
  self.artifact_display_index.clear()
  for key in self.decision_ids {
    match self.decisions.get(key) {
      Some(value) => {
        index_add_key(self.decision_origin_index, decision_origin(key), key)
        index_add_key(self.decision_display_index, value.id, key)
      }
      None => ()
    }
  }
  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(value) => {
        index_add_key(
          self.observation_origin_index,
          observation_origin(key),
          key,
        )
        index_add_key(self.observation_display_index, value.id, key)
      }
      None => ()
    }
  }
  for key in self.artifact_ids {
    match self.artifacts.get(key) {
      Some(value) => {
        index_add_key(self.artifact_origin_index, artifact_origin(key), key)
        index_add_key(self.artifact_display_index, value.id, key)
        index_add_key(self.artifact_hash_index, value.content_hash, key)
      }
      None => ()
    }
  }
  for key in self.action_ids {
    match self.actions.get(key) {
      Some(value) => {
        index_add_key(self.action_origin_index, action_origin(key), key)
        index_add_key(self.action_display_index, value.id, key)
      }
      None => ()
    }
  }
}

// ──────────────────────────────────────────────────────────────
// F6：并行 replay / 索引构建框架
//
// MoonBit/wasm 当前单线程，事件 apply 有依赖（decision→fact）不能真
// 并行。但**索引构建**（倒排/实体/向量）每个事件独立提取，可按类型
// 分片后独立构建局部索引，最后确定性归并。本函数为未来多线程
// （wasm-threads / native parallel）预留扩展点——当前顺序执行分片，
// 但接口已分片化。
// ──────────────────────────────────────────────────────────────

///|
/// F6：并行索引构建——按实体类型分片 → 独立构建 → 确定性归并。
/// 当前顺序执行（wasm 单线程），但分片接口为未来并行预留。
pub fn Box::parallel_build_indexes(self : Box) -> Unit {
  // 分片 1：decisions
  self.build_decision_indexes()
  // 分片 2：observations
  self.build_observation_indexes()
  // 分片 3：artifacts
  self.build_artifact_indexes()
  // 分片 4：actions
  self.build_action_indexes()
}

///|
/// F6 分片：仅重建 decision 索引。
fn Box::build_decision_indexes(self : Box) -> Unit {
  self.decision_origin_index.clear()
  self.decision_display_index.clear()
  for key in self.decision_ids {
    match self.decisions.get(key) {
      Some(value) => {
        index_add_key(self.decision_origin_index, decision_origin(key), key)
        index_add_key(self.decision_display_index, value.id, key)
      }
      None => ()
    }
  }
}

///|
/// F6 分片：仅重建 observation 索引。
fn Box::build_observation_indexes(self : Box) -> Unit {
  self.observation_origin_index.clear()
  self.observation_display_index.clear()
  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(value) => {
        index_add_key(
          self.observation_origin_index,
          observation_origin(key),
          key,
        )
        index_add_key(self.observation_display_index, value.id, key)
      }
      None => ()
    }
  }
}

///|
/// F6 分片：仅重建 artifact 索引。
fn Box::build_artifact_indexes(self : Box) -> Unit {
  self.artifact_origin_index.clear()
  self.artifact_display_index.clear()
  self.artifact_hash_index.clear()
  for key in self.artifact_ids {
    match self.artifacts.get(key) {
      Some(value) => {
        index_add_key(self.artifact_origin_index, artifact_origin(key), key)
        index_add_key(self.artifact_display_index, value.id, key)
        index_add_key(self.artifact_hash_index, value.content_hash, key)
      }
      None => ()
    }
  }
}

///|
/// F6 分片：仅重建 action 索引。
fn Box::build_action_indexes(self : Box) -> Unit {
  self.action_origin_index.clear()
  self.action_display_index.clear()
  for key in self.action_ids {
    match self.actions.get(key) {
      Some(value) => {
        index_add_key(self.action_origin_index, action_origin(key), key)
        index_add_key(self.action_display_index, value.id, key)
      }
      None => ()
    }
  }
}

///|

///|
/// E6 counter 增量解析：parse_int 不支持负号（moonc 0.1.20261218 实测
/// 返回 None）——手动负号前缀解析，支撑 PN-Counter 减量（E6 decrement）。
/// 非法值（空/非数字）回退 0，与原 unwrap_or(0) 语义一致。
fn counter_value(text : String) -> Int32 {
  match parse_int(text) {
    Some(value) => value
    None =>
      // parse_int 不支持负号 → 手动负号前缀解析（PN-Counter 减量）
      if text.get_char(0) is Some('-') {
        -parse_int(text[1:].to_owned()).unwrap_or(0)
      } else {
        0
      }
  }
}

///|
/// E6 max 策略比较：双方均可解析为整数时比数值，否则回退字典序。
fn numeric_or_lexical_greater(candidate : String, current : String) -> Bool {
  match (parse_int(candidate), parse_int(current)) {
    (Some(a), Some(b)) => a > b
    _ => candidate > current
  }
}

///|
/// E6 单调策略判定：counter（累加）与 max（极值）均为合并序无关收敛的
/// CRDT 形态——同 key 多值写入不构成冲突（conflict_log 豁免）。
fn is_monotonic_strategy(strategy : String?) -> Bool {
  match strategy {
    Some(value) => value == "counter" || value == "max"
    None => false
  }
}

///|
fn Box::apply_one_event(self : Box, event : Event) -> Unit {
  match event.kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) => {
      let key = subject + "\u{1f}" + predicate
      self.facts.set(key, {
        object,
        event_id: event.id,
        retracted: false,
        valid_from,
        valid_to,
        source,
        confidence,
      })
      // P2-11：fact 字段变化使范围索引失效（query_facts 惰性重建）
      self.fact_range_index_cache = None
    }
    DependencyAdded(_, dependency) =>
      self.dependencies.set(dependency, { event_id: event.id, })
    DependencyRemoved(_, dependency) => self.dependencies.remove(dependency)
    FactRetracted(subject, predicate) => {
      let key = subject + "\u{1f}" + predicate
      let previous = self.facts.get(key)
      self.facts.set(key, {
        object: "",
        event_id: event.id,
        retracted: true,
        valid_from: None,
        valid_to: None,
        source: match previous {
          Some(state) => state.source
          None => None
        },
        confidence: match previous {
          Some(state) => state.confidence
          None => None
        },
      })
      // P2-11：retract 使范围索引失效（query_facts 惰性重建时排除）
      self.fact_range_index_cache = None
    }
    TaskFieldSet(task_id, field, value) => {
      let fields = self.tasks.get_or_init(task_id, fn() {
        let inner : Map[String, FieldState] = Map([])
        inner
      })
      let strategy = self.merge_strategies.get(field)
      let is_counter = match strategy {
        Some(value) => value == "counter"
        None => false
      }
      let is_max = match strategy {
        Some(value) => value == "max"
        None => false
      }
      if is_counter {
        let previous = match fields.get(field) {
          Some(state) => counter_value(state.value)
          None => 0
        }
        let increment = counter_value(value)
        fields.set(field, {
          value: (previous + increment).to_string(),
          event_id: event.id,
        })
      } else if is_max {
        // E6 max 单调极值寄存器：数值优先比较（任一方不可解析则回退字典序）。
        // 交换/幂等/结合——合并序无关收敛（e_sync 测试锁死）。不取新值时
        // 保留旧态与旧 event_id（canonical 基于保留态，确定性不变）。
        let take_new = match fields.get(field) {
          Some(state) => numeric_or_lexical_greater(value, state.value)
          None => true
        }
        if take_new {
          fields.set(field, { value, event_id: event.id, })
        }
      } else {
        fields.set(field, { value, event_id: event.id, })
      }
    }
    DecisionAdded(id, question, choice, rationale, supersedes) => {
      // 决策内部以事件坐标 event.id 存储；同一原始编号（不同 Agent 各自的
      // decision:d{clock}）冲突时，全部改用 author#d{clock}，避免后到者覆盖。
      let key = event.id
      if !self.decisions.contains(key) {
        self.decision_ids.push(key)
      }
      let origin = decision_origin(key)
      let mut collision = false
      match self.decision_origin_index.get(origin) {
        Some(keys) =>
          for other in keys {
            if other != key {
              collision = true
            }
          }
        None => ()
      }
      let display = if collision { decision_fallback(key) } else { id }
      match self.decisions.get(key) {
        Some(previous) =>
          index_remove_key(self.decision_display_index, previous.id, key)
        None => ()
      }
      self.decisions.set(key, {
        id: display,
        question,
        choice,
        rationale,
        supersedes,
        superseded_by: None,
        depends_on: [],
      })
      index_add_key(self.decision_origin_index, origin, key)
      index_add_key(self.decision_display_index, display, key)
      if collision {
        match self.decision_origin_index.get(origin) {
          Some(keys) =>
            for other in keys {
              if other != key {
                match self.decisions.get(other) {
                  Some(value) => {
                    let fallback = decision_fallback(other)
                    if value.id != fallback {
                      index_remove_key(
                        self.decision_display_index,
                        value.id,
                        other,
                      )
                      self.decisions.set(other, {
                        id: fallback,
                        question: value.question,
                        choice: value.choice,
                        rationale: value.rationale,
                        supersedes: value.supersedes,
                        superseded_by: value.superseded_by,
                        depends_on: value.depends_on.copy(),
                      })
                      index_add_key(
                        self.decision_display_index,
                        fallback,
                        other,
                      )
                    }
                  }
                  None => ()
                }
              }
            }
          None => ()
        }
      }
      match supersedes {
        Some(previous) => {
          let previous_key = self.decision_storage_key_for(
            previous,
            event.author,
          )
          if previous_key != "" {
            match self.decisions.get(previous_key) {
              Some(old) => old.superseded_by = Some(display)
              None => ()
            }
          }
        }
        None => ()
      }
    }
    DecisionDepends(decision_id, dependency) => {
      let key = self.decision_storage_key_for(decision_id, event.author)
      if key != "" {
        match self.decisions.get(key) {
          Some(decision) =>
            if !decision.depends_on.contains(dependency) {
              decision.depends_on.push(dependency)
            }
          None => ()
        }
      }
    }
    ObservationAdded(id, tool, status, summary, task_id, output_ref) => {
      // 多 Agent 分叉后各自从同一 Lamport 时钟起步，观测逻辑编号 "o{clock}"
      // 可能在不同 author 间重复。内部以事件坐标 event.id 作为唯一存储键；
      // 逻辑编号重复时按 author#o{clock} 消解，避免后到的观测覆盖先到的观测
      // （例如成功观测遮掉失败观测）。
      //
      // 兼容旧 compact base：旧数据以逻辑 id 为键，若该键已存在则复用，
      // 不新增，避免重放保留事件时产生重复观测。
      let fallback_key = observation_id(event.author, event.clock)
      let storage_key = if self.observations.contains(fallback_key) {
        fallback_key
      } else if self.observations.contains(id) {
        id
      } else {
        event.id
      }
      let mut used_by_other = false
      match self.observation_display_index.get(id) {
        Some(keys) =>
          for other in keys {
            if other != storage_key {
              used_by_other = true
            }
          }
        None => ()
      }
      let logical_id = if used_by_other { fallback_key } else { id }
      if !self.observations.contains(storage_key) {
        self.observation_ids.push(storage_key)
      }
      match self.observations.get(storage_key) {
        Some(previous) => {
          index_remove_key(
            self.observation_display_index,
            previous.id,
            storage_key,
          )
          index_remove_key(
            self.observation_origin_index,
            observation_origin(storage_key),
            storage_key,
          )
        }
        None => ()
      }
      self.observations.set(storage_key, {
        id: logical_id,
        tool,
        status,
        summary,
        task_id,
        output_ref,
      })
      index_add_key(
        self.observation_origin_index,
        observation_origin(storage_key),
        storage_key,
      )
      index_add_key(self.observation_display_index, logical_id, storage_key)
    }
    ArtifactAdded(id, name, uri, content_hash) =>
      if self.artifact_by_hash(content_hash) is None {
        // 产物同样以事件坐标存储；同号冲突时全部改为 author#art{clock}。
        let key = event.id
        if !self.artifacts.contains(key) {
          self.artifact_ids.push(key)
        }
        let origin = artifact_origin(key)
        let mut collision = false
        match self.artifact_origin_index.get(origin) {
          Some(keys) =>
            for other in keys {
              if other != key {
                collision = true
              }
            }
          None => ()
        }
        let display = if collision { artifact_fallback(key) } else { id }
        match self.artifacts.get(key) {
          Some(previous) => {
            index_remove_key(self.artifact_display_index, previous.id, key)
            index_remove_key(
              self.artifact_hash_index,
              previous.content_hash,
              key,
            )
          }
          None => ()
        }
        self.artifacts.set(key, { id: display, name, uri, content_hash, })
        index_add_key(self.artifact_origin_index, origin, key)
        index_add_key(self.artifact_display_index, display, key)
        index_add_key(self.artifact_hash_index, content_hash, key)
        if collision {
          match self.artifact_origin_index.get(origin) {
            Some(keys) =>
              for other in keys {
                if other != key {
                  match self.artifacts.get(other) {
                    Some(value) => {
                      let fallback = artifact_fallback(other)
                      if value.id != fallback {
                        index_remove_key(
                          self.artifact_display_index,
                          value.id,
                          other,
                        )
                        self.artifacts.set(other, {
                          id: fallback,
                          name: value.name,
                          uri: value.uri,
                          content_hash: value.content_hash,
                        })
                        index_add_key(
                          self.artifact_display_index,
                          fallback,
                          other,
                        )
                      }
                    }
                    None => ()
                  }
                }
              }
            None => ()
          }
        }
      }
    PolicySet(scope, key, value, enabled) =>
      self.policies.set(policy_storage_key(scope, key), {
        scope,
        key,
        value,
        enabled,
      })
    ActionStateSet(
      id,
      key,
      description,
      priority,
      depends_display,
      requires_approval,
      retry_delay,
      retry_max,
      attempts,
      status,
      observation_id,
      plan_id,
    ) => {
      // 创建事件：payload id 恰好由本事件 clock 派生；更新事件复用旧 id。
      // 创建时以 event.id 为唯一存储键，更新时解析回创建键，避免碰撞覆盖。
      let creation = id == action_origin(event.id)
      let storage_key = if creation {
        event.id
      } else {
        let resolved = self.action_storage_key_for(id, event.author)
        if resolved == "" {
          event.id
        } else {
          resolved
        }
      }
      if !self.actions.contains(storage_key) {
        self.action_ids.push(storage_key)
      }
      let candidates : Map[String, Bool] = Map([])
      index_gather(self.action_origin_index, id, candidates)
      index_gather(self.action_display_index, id, candidates)
      let mut collision = false
      for other in candidates.keys() {
        if other != storage_key {
          collision = true
        }
      }
      let display = if collision { action_fallback(storage_key) } else { id }
      match self.actions.get(storage_key) {
        Some(previous) => {
          index_remove_key(self.action_display_index, previous.id, storage_key)
          index_remove_key(
            self.action_origin_index,
            action_origin(storage_key),
            storage_key,
          )
        }
        None => ()
      }
      self.actions.set(storage_key, {
        id: display,
        key,
        description,
        priority,
        depends_on: action_depends(depends_display),
        requires_approval,
        retry_delay,
        retry_max,
        attempts,
        status,
        observation_id,
        plan_id,
      })
      index_add_key(
        self.action_origin_index,
        action_origin(storage_key),
        storage_key,
      )
      index_add_key(self.action_display_index, display, storage_key)
      if collision {
        for other in candidates.keys() {
          if other != storage_key {
            match self.actions.get(other) {
              Some(value) => {
                let fallback = action_fallback(other)
                if value.id != fallback {
                  index_remove_key(self.action_display_index, value.id, other)
                  self.actions.set(other, {
                    id: fallback,
                    key: value.key,
                    description: value.description,
                    priority: value.priority,
                    depends_on: value.depends_on.copy(),
                    requires_approval: value.requires_approval,
                    retry_delay: value.retry_delay,
                    retry_max: value.retry_max,
                    attempts: value.attempts,
                    status: value.status,
                    observation_id: value.observation_id,
                    plan_id: value.plan_id,
                  })
                  index_add_key(self.action_display_index, fallback, other)
                }
              }
              None => ()
            }
          }
        }
      }
    }
    MergeStrategySet(field, strategy) =>
      self.merge_strategies.set(field, strategy)
    SecuritySet(category, target, detail, value) =>
      if category == "permission" {
        self.permissions.set(target, value)
      } else if category == "visibility" {
        self.field_visibility.set(target + "\u{1f}" + detail, value == "1")
      } else if category == "sensitive" {
        self.sensitive_fields.set(target, value == "1")
      } else if category == "smode" {
        // G7：脱敏策略（full/partial/hash）归约进旁路表，不进 canonical。
        self.sensitive_modes.set(target, value)
      } else if category == "role" {
        // G5：角色（agent → 角色名）归约进旁路表，不进 canonical。
        self.agent_roles.set(target, value)
      } else if category == "group_member" {
        // G5：组成员（key=group\u{1f}agent，value="1"）归约进旁路表。
        self.group_members.set(target + "\u{1f}" + detail, value)
      } else if category == "group_perm" {
        // G5：组权限（group → access）归约进旁路表。
        self.group_perms.set(target, value)
      } else if category == "seal" {
        self.integrity_ledger = Some(value)
      } else if category == "ref" {
        // I2：命名引用（ref_name → event_id）归约进旁路表，不进 canonical。
        self.named_refs.set(target, value)
      } else if category == "action_completion" {
        // I5：行动完成度（action_id → ratio 字符串）归约进旁路表，不进 canonical。
        self.action_completions.set(target, value)
      } else if category == "action_milestone" {
        // I5：行动里程碑名（action_id → 里程碑名）归约进旁路表，不进 canonical。
        self.action_milestones.set(target, value)
      } else if category == "action_due" {
        // I5：行动截止时间（action_id → ISO 8601）归约进旁路表，不进 canonical。
        self.action_due_dates.set(target, value)
      }
    DecisionRetracted(decision_id) => {
      let key = self.decision_storage_key_for(decision_id, event.author)
      if key != "" {
        match self.decisions.get(key) {
          Some(value) => {
            index_remove_key(
              self.decision_origin_index,
              decision_origin(key),
              key,
            )
            index_remove_key(self.decision_display_index, value.id, key)
          }
          None => ()
        }
        let _ = self.decisions.remove(key)
        remove_id_from(self.decision_ids, key)
      }
    }
    ObservationRetracted(observation_id) => {
      let key = self.observation_storage_key_for(observation_id, event.author)
      if key != "" {
        match self.observations.get(key) {
          Some(value) => {
            index_remove_key(
              self.observation_origin_index,
              observation_origin(key),
              key,
            )
            index_remove_key(self.observation_display_index, value.id, key)
          }
          None => ()
        }
        let _ = self.observations.remove(key)
        remove_id_from(self.observation_ids, key)
      }
    }
    ArtifactRetracted(artifact_id) => {
      let key = self.artifact_storage_key_for(artifact_id, event.author)
      if key != "" {
        match self.artifacts.get(key) {
          Some(value) => {
            index_remove_key(
              self.artifact_origin_index,
              artifact_origin(key),
              key,
            )
            index_remove_key(self.artifact_display_index, value.id, key)
            index_remove_key(self.artifact_hash_index, value.content_hash, key)
          }
          None => ()
        }
        let _ = self.artifacts.remove(key)
        remove_id_from(self.artifact_ids, key)
      }
    }
    TaskFieldCleared(task_id, field) =>
      match self.tasks.get(task_id) {
        Some(fields) => {
          let _ = fields.remove(field)
          if fields.is_empty() {
            let _ = self.tasks.remove(task_id)
          }
        }
        None => ()
      }
    VectorSet(vector_id, components) => {
      // P2-13：向量归约维护（id → 浮点分量）——replay/增量 apply 全路径
      self.vectors.set(vector_id, components)
      // C5：IVF 索引随向量集变化失效（写时精确失效，惰性重建——增量
      // 维护留给簇内归位优化，第一版正确性优先）
      self.ivf_index_cache = None
    }
  }
  // apply 完事件后自动维护 replayed_clock（append / incremental_apply / rebuild replay 全路径受益）
  if event.clock > self.replayed_clock {
    self.replayed_clock = event.clock
  }
  // P1-c 版本向量增量维护：author → max clock O(1)
  match self.agent_clocks_cache {
    Some(clocks) =>
      match clocks.get(event.author) {
        Some(current) =>
          if event.clock > current {
            clocks.set(event.author, event.clock)
          }
        None => clocks.set(event.author, event.clock)
      }
    None => ()
  }
}

///|
/// rebuild 外沿：profiler 计时（嵌套口径——内部的 state_hash→canonical/
/// sha256 会双重计入本层 dt，报告按含嵌套解读）。全部路径统一从本入口进。
fn Box::rebuild(self : Box) -> Unit {
  profile_stage("rebuild", fn() { self.rebuild_inner() })
}

///|
/// C10 快照直载支撑：把 box.base 归约段复制回当前盒的派生状态。
/// rebuild 全量路径与 import_box 直载路径共用——import_box 在 new_box
/// （派生状态为空）上先复制 base 再走 rebuild 快路径，免全量 replay
/// （10k 盒 cold 120-170ms → <40ms）。base 段 == replay(events) 归约态
/// （确定性），state_hash 契约不变。
fn Box::apply_base_state(self : Box) -> Unit {
  match self.base {
    Some(base) => {
      for key in base.facts.keys() {
        match base.facts.get(key) {
          Some(value) =>
            self.facts.set(key, {
              object: value.object,
              event_id: value.event_id,
              retracted: value.retracted,
              valid_from: value.valid_from,
              valid_to: value.valid_to,
              source: value.source,
              confidence: value.confidence,
            })
          None => ()
        }
      }
      for dep in base.dependencies.keys() {
        match base.dependencies.get(dep) {
          Some(value) =>
            self.dependencies.set(dep, { event_id: value.event_id, })
          None => ()
        }
      }
      for vid in base.vectors.keys() {
        match base.vectors.get(vid) {
          Some(value) => self.vectors.set(vid, value.copy())
          None => ()
        }
      }
      for task_id in base.tasks.keys() {
        match base.tasks.get(task_id) {
          Some(fields) => self.tasks.set(task_id, copy_fields(fields))
          None => ()
        }
      }
      for id in base.decision_ids {
        match base.decisions.get(id) {
          Some(value) =>
            self.decisions.set(id, {
              id: value.id,
              question: value.question,
              choice: value.choice,
              rationale: value.rationale,
              supersedes: value.supersedes,
              superseded_by: value.superseded_by,
              depends_on: value.depends_on.copy(),
            })
          None => ()
        }
        self.decision_ids.push(id)
      }
      for id in base.observation_ids {
        match base.observations.get(id) {
          Some(value) =>
            self.observations.set(id, {
              id: value.id,
              tool: value.tool,
              status: value.status,
              summary: value.summary,
              task_id: value.task_id,
              output_ref: value.output_ref,
            })
          None => ()
        }
        self.observation_ids.push(id)
      }
      for id in base.artifact_ids {
        match base.artifacts.get(id) {
          Some(value) =>
            self.artifacts.set(id, {
              id: value.id,
              name: value.name,
              uri: value.uri,
              content_hash: value.content_hash,
            })
          None => ()
        }
        self.artifact_ids.push(id)
      }
      for sk in base.policies.keys() {
        match base.policies.get(sk) {
          Some(v) =>
            self.policies.set(sk, {
              scope: v.scope,
              key: v.key,
              value: v.value,
              enabled: v.enabled,
            })
          None => ()
        }
      }
      for f in base.merge_strategies.keys() {
        match base.merge_strategies.get(f) {
          Some(v) => self.merge_strategies.set(f, v)
          None => ()
        }
      }
      for a in base.permissions.keys() {
        match base.permissions.get(a) {
          Some(v) => self.permissions.set(a, v)
          None => ()
        }
      }
      for k in base.field_visibility.keys() {
        match base.field_visibility.get(k) {
          Some(v) => self.field_visibility.set(k, v)
          None => ()
        }
      }
      for f in base.sensitive_fields.keys() {
        match base.sensitive_fields.get(f) {
          Some(v) => self.sensitive_fields.set(f, v)
          None => ()
        }
      }
      match base.integrity_ledger {
        Some(v) => self.integrity_ledger = Some(v)
        None => ()
      }
      for id in base.action_ids {
        match base.actions.get(id) {
          Some(value) =>
            self.actions.set(id, {
              id: value.id,
              key: value.key,
              description: value.description,
              priority: value.priority,
              depends_on: value.depends_on.copy(),
              requires_approval: value.requires_approval,
              retry_delay: value.retry_delay,
              retry_max: value.retry_max,
              attempts: value.attempts,
              status: value.status,
              observation_id: value.observation_id,
              plan_id: value.plan_id,
            })
          None => ()
        }
        self.action_ids.push(id)
      }
    }
    None => ()
  }
}

///|
fn Box::rebuild_inner(self : Box) -> Unit {
  self.invalidate_caches()

  // ── 1. 计算最大 clock，快速路径检测 ────────────────────────
  let mut max_clock : Int32 = 0
  for e in self.events {
    if e.clock > max_clock {
      max_clock = e.clock
    }
  }
  let current_count = self.events.length()
  // 快速路径：events 集合完全没变（max_clock + count 都没变）
  // 注意：merge push 同 clock 的 back-dated 事件 → count 变大 → 不触发（正确）
  //       compact 切分 → max_clock 变小 + count 变小 → 不触发（正确）
  if self.replayed_clock == max_clock &&
    self.replayed_count == current_count &&
    max_clock > 0 {
    let _hash = self.state_hash()
    return
  }

  // C10 快照直载：完整归约快照（events_dropped==0）——import_box 已设
  // replayed_clock = base.clock = max_clock、replayed_count 保持 0，
  // apply_base_state 已把归约态复制到派生状态。全部事件 clock <=
  // replayed_clock → has_backdated 检测会判为全量重放（10k 盒
  // 120-170ms）。此处在 has_backdated 检测之前拦截：无需 replay 任何
  // 事件（base 归约态 == replay(events)），仅需重建碰撞索引（快照不
  // 导出）+ 收尾（normalize/sort/rewrite，对已规范快照幂等）+
  // state_hash。replayed_count 置 current_count → 后续 apply_delta_events
  // 的 rebuild 命中 pure_append 快速路径（O(k log k) 仅排尾段）。
  // 触发条件：replayed_clock == max_clock && replayed_count == 0 &&
  // max_clock > 0——唯一对应 import_box 完整归约快照直载（new_box
  // 默认 replayed_count=0/replayed_clock=0，max_clock=0 不触发；
  // compact 前缀 base 不设 replayed_clock → replayed_clock=0 != max_clock
  // 不触发；旧快照无 base 段不设 replayed_clock → 不触发）。
  if self.replayed_clock == max_clock &&
    self.replayed_count == 0 &&
    max_clock > 0 {
    profile_hit("rebuild.snapshot_direct")
    self.rebuild_entity_indexes()
    self.normalize_observation_ids()
    self.decision_ids.sort_by(compare_storage_key)
    self.artifact_ids.sort_by(compare_storage_key)
    self.action_ids.sort_by(compare_storage_key)
    self.rewrite_references()
    self.events = sorted_events(self.events)
    self.replayed_clock = max_clock
    self.replayed_count = current_count
    self.append_base_clock = -1
    let _hash = self.state_hash()
    return
  }

  // ── 2. 检测：是否存在 back-dated 事件 ────────────────────────
  // 如果 events 里有 clock <= replayed_clock 的事件，说明 events 集合被改过
  // （比如 merge 加了 back-dated、fork rewrite、compact 改了 events）
  // 这种情况下必须 clear + base copy + 全量 replay。
  // B1：存在性判断与顺序无关，线性扫描即可——原先在此先做 O(N) 排序再扫
  // 前缀，纯追加场景白白付出 copy+check 成本；排序延迟到真正需要序的分支内。
  let mut has_backdated : Bool = self.replayed_clock <= 0
  if !has_backdated {
    for e in self.events {
      if e.clock <= self.replayed_clock {
        has_backdated = true
        break
      }
    }
  }

  // ── 2.5 纯追加快速路径（B1，apply_delta_events 批量场景 O(k log k)）──
  // 契约与「集合未变快速路径」同一信任基座：进入批量 apply 时
  // (events, replayed_clock, replayed_count) 自洽（append / 增量 apply /
  // 上轮 rebuild 维护），期间 events 只被尾部 push（apply_delta_events
  // 结构保证）。尾部 k 个事件已逐个 apply_one_event——replayed_clock 已
  // 推至 max（replayed_clock == max_clock 为硬守卫，未 apply 的整体替换
  // 场景必不成立）——replayed_count 尚未更新。append_base_clock 是进入
  // 批量前的基线（= 前缀最大 clock，-1 = 无 pending）：尾段全部严格 > 基线
  // ⇒ compare_event（clock 主键）全序下尾段整体位于前缀之后 ⇒ 前缀无需
  // 重排，仅排尾段 O(k log k)。同 clock 并发事件（clock == 基线）可能插入
  // 前缀同 clock 段中间，不满足「前缀不动」前提 → 拒绝快速路径退回全量
  // 重放（保守正确，与 P1「delta 契约 clock>基线不成立」修正呼应）。
  let new_count = self.events.length()
  let mut pure_append : Bool = new_count > self.replayed_count &&
    self.append_base_clock >= 0 &&
    self.replayed_clock == max_clock
  if pure_append {
    let base = self.append_base_clock
    let start = self.replayed_count
    let mut i = start
    while i < new_count {
      if self.events[i].clock <= base {
        pure_append = false
        break
      }
      i = i + 1
    }
  }
  if pure_append {
    // 尾段收集 → 排序 → 原地写回：O(k log k)，前缀零拷贝零移动。
    // （此处不做 sorted_events 全量调用——它必须 copy 整数组。）
    profile_hit("rebuild.fast_tail")
    let start = self.replayed_count
    let tail : Array[Event] = []
    let mut i = start
    while i < new_count {
      tail.push(self.events[i])
      i = i + 1
    }
    tail.sort_by(compare_event)
    let mut j : Int32 = 0
    let mut w = start
    while w < new_count {
      self.events[w] = tail[j]
      j = j + 1
      w = w + 1
    }
    self.normalize_observation_ids()
    self.decision_ids.sort_by(compare_storage_key)
    self.artifact_ids.sort_by(compare_storage_key)
    self.action_ids.sort_by(compare_storage_key)
    self.rewrite_references()
    self.replayed_clock = max_clock
    self.replayed_count = new_count
    self.append_base_clock = -1
    return
  }

  let mut ordered : Array[Event] = []
  if has_backdated {
    // ═══ 全量重建路径 ═══ clear 所有派生状态 + base copy + replay 所有事件
    profile_hit("rebuild.full")
    self.facts.clear()
    self.tasks.clear()
    self.decisions.clear()
    self.decision_ids.clear()
    self.observations.clear()
    self.observation_ids.clear()
    self.artifacts.clear()
    self.artifact_ids.clear()
    self.policies.clear()
    self.actions.clear()
    self.action_ids.clear()
    self.merge_strategies.clear()
    self.permissions.clear()
    self.field_visibility.clear()
    self.sensitive_fields.clear()
    self.sensitive_modes.clear()
    self.agent_roles.clear()
    self.group_members.clear()
    self.group_perms.clear()
    self.integrity_ledger = None
    self.dependencies.clear()
    self.vectors.clear()
    // base 段归约态由 apply_base_state 复制（C10 快照直载）——clear 后
    // 重建派生状态，再 replay 全部事件（前缀事件在 base 之上重放，与
    // 改动前全量路径语义一致）。
    self.apply_base_state()
    // 重建碰撞消解辅助索引（decision/observation/artifact origin/display）
    // ——与改动前全量路径一致，否则 collision 判定错误 → display id 不同
    // → canonical 不同 → stateHash 漂移。
    self.rebuild_entity_indexes()
    // B1：排序延迟到分支内（原先函数头部无条件排序，纯追加快速路径不经过此处）
    ordered = sorted_events(self.events)
    for event in ordered {
      self.apply_one_event(event)
    }
  } else {
    // ═══ 增量重建路径 ═══ events 全是 clock > replayed_clock 的新增事件
    profile_hit("rebuild.incremental")
    ordered = sorted_events(self.events)
    for event in ordered {
      if event.clock > self.replayed_clock {
        self.apply_one_event(event)
      }
    }
  }

  // 将按 compare_event 排好序的事件写回 self.events：后续 export / sorted_events
  // 直接走 O(n) 已排序快速路径，避免对同一批事件再次全量排序。
  self.events = ordered
  self.normalize_observation_ids()
  self.decision_ids.sort_by(compare_storage_key)
  self.artifact_ids.sort_by(compare_storage_key)
  self.action_ids.sort_by(compare_storage_key)
  self.rewrite_references()
  self.replayed_clock = max_clock
  self.replayed_count = current_count
  self.append_base_clock = -1
  // 不在此预计算 state_hash：rebuild 开头已 invalidate_caches 清空 state_hash_cache，
  // 首次查询时惰性计算并缓存即可。多数读路径（context/why/timeline/health）不读 hash，
  // 预计算会白白构建 canonical 大字符串 + sha256，拖慢冷启动。
}

///|
fn Box::invalidate_caches(self : Box) -> Unit {
  self.search_index_cache = None
  self.search_index_id_index = Map([])
  self.inverted_index_cache = None
  self.fact_range_index_cache = None
  self.ivf_index_cache = None
  self.event_index_cache = None
  self.agent_clocks_cache = None
  self.cache_version = self.cache_version + 1
  self.state_hash_cache = None
  self.canonical_cache = None
  self.reference_index_cache = None
  // B6 asOf 游标：事件集合被替换/重排（merge/compact/import/restore/delta）
  // 后旧游标不再对应新事件序，直接丢弃（下次 snapshot_at 惰性重建）。
  self.asof_cursor = None
  // E3 冲突日志缓存：事件集被替换后增量状态失效 → 下次 conflict_log()
  // 惰性全扫重建（权威路径）。
  self.conflict_log_cache = None
}

///|
fn Box::append(self : Box, kind : EventKind) -> Event {
  self.clock = self.clock + 1
  let event : Event = {
    id: self.agent_id + "#" + self.clock.to_string(),
    author: self.agent_id,
    clock: self.clock,
    kind,
    schema_version: 1,
  }
  self.events.push(event)
  self.apply_one_event(event)
  // append 是单事件增量应用（等价 replay），replayed_count 同步 +1，
  // 与 replayed_clock（apply_one_event 维护）共同保证后续 rebuild 命中
  // 快速路径——否则每次 append 后 rebuild 都退化为全量排序。
  self.replayed_count = self.replayed_count + 1
  self.incremental_update_caches(event)
  // E3：MergeStrategySet 策略回溯生效（全扫以终态 merge_strategies 判定
  // 全史）——增量缓存的既有判定（策略未设时累积）须整体失效重算。
  if event.kind is MergeStrategySet(_, _) {
    self.conflict_log_cache = None
  }
  // E3 冲突日志增量推进：单事件 append 时 merge_strategies 已达与全扫
  // 同源的终态（本事件不引入新策略对自身判定的影响），与全扫逐条等价。
  self.conflict_log_track(event)
  event
}

///|
fn Box::incremental_update_caches(self : Box, event : Event) -> Unit {
  // state_hash + canonical 增量更新失效
  self.state_hash_cache = None
  self.canonical_cache = None
  self.reference_index_cache = None
  // B6 asOf 游标：append 后事件序右移，旧游标前缀不再匹配（下方
  // event_index_cache 尚可 O(1) push，游标前缀盒语义不同须整只丢弃）。
  self.asof_cursor = None
  // event_index_cache: O(1) push 到有序数组（append 事件 Lamport 必然最大）
  match self.event_index_cache {
    Some((ordered, positions, dropped)) => {
      ordered.push(event)
      positions.set(event.id, dropped + ordered.length())
    }
    None => ()
  }
  // search_index_cache: 精确 patch（upsert / 删除），而非全量 invalidate
  match self.search_index_cache {
    Some(_) => self.patch_search_index(event)
    None => ()
  }
}

///|
fn Box::patch_search_index(self : Box, event : Event) -> Unit {
  profile_hit("index.patch")
  match event.kind {
    FactSet(subj, pred, obj, _, _, _, _) => {
      // key 须与 build_search_index_inner 的 id_index 键公式一致
      //（hit.kind + ":" + hit.id = "fact:subj#pred"）——此前误用
      // "\u{1f}" 分隔与 build 不匹配，LWW 覆写走追加分支产生同 id
      // 重复 hit（P1-a 遗留，C9 盘点时实证修复）
      let key = "fact:" + subj + "#" + pred
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("subject", subj)
      fields.set("predicate", pred)
      fields.set("object", obj)
      let text = subj + "#" + pred + "=" + obj
      let hit : SearchHit = {
        kind: "fact",
        id: subj + "#" + pred,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    FactRetracted(subj, pred) => {
      let key = "fact:" + subj + "#" + pred
      self.remove_search_hit(key)
    }
    DecisionAdded(id, question, choice, rationale, _) => {
      let logical_id = match self.decisions.get(event.id) {
        Some(state) => state.id
        None => id
      }
      let key = "decision:" + logical_id
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("question", question)
      fields.set("choice", choice)
      fields.set("rationale", rationale)
      let mut text = logical_id + ": " + question + " -> " + choice
      if !rationale.is_blank() {
        text = text + " (" + rationale + ")"
      }
      let hit : SearchHit = {
        kind: "decision",
        id: logical_id,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    ObservationAdded(id, tool, status, summary, _, _) => {
      // 对外搜索 id 必须与全量索引一致：使用消解后的逻辑编号，
      // 而不是事件 payload 里可能碰撞的原始编号。
      let logical_id = match self.observations.get(event.id) {
        Some(state) => state.id
        None => id
      }
      let key = "observation:" + logical_id
      let position = self.current_position(event.id)
      let fields : Map[String, String] = Map([])
      fields.set("tool", tool)
      fields.set("status", status)
      fields.set("summary", summary)
      let text = logical_id + ": " + tool + " " + status + " " + summary
      let hit : SearchHit = {
        kind: "observation",
        id: logical_id,
        text,
        task_id: self.task_id,
        event_id: event.id,
        position,
        fields,
      }
      self.upsert_search_hit(key, hit)
    }
    ArtifactAdded(_, _, _, _) =>
      // 只有 content_hash 去重后 self.artifacts 里真的新增了才 upsert
      match self.artifacts.get(event.id) {
        Some(art) => {
          let key = "artifact:" + art.id
          let position = self.current_position(event.id)
          let fields : Map[String, String] = Map([])
          fields.set("name", art.name)
          fields.set("uri", art.uri)
          fields.set("contentHash", art.content_hash)
          let hit : SearchHit = {
            kind: "artifact",
            id: art.id,
            text: art.id + ": " + art.name + " -> " + art.uri,
            task_id: self.task_id,
            event_id: event.id,
            position,
            fields,
          }
          self.upsert_search_hit(key, hit)
        }
        None => () // 被 artifact_by_hash 去重了，不进 hits
      }
    DependencyAdded(_, dependency) => {
      let key = "dependency:" + dependency
      let position = self.current_position(event.id)
      // 只有首次添加的 DependencyAdded 事件有意义（LWW 不覆盖依赖）
      match self.search_index_id_index.get(key) {
        Some(_) => () // 已存在，不重复 push
        None => {
          let fields : Map[String, String] = Map([])
          fields.set("dependency", dependency)
          let hit : SearchHit = {
            kind: "dependency",
            id: dependency,
            text: dependency,
            task_id: self.task_id,
            event_id: event.id,
            position,
            fields,
          }
          self.upsert_search_hit(key, hit)
        }
      }
    }
    DependencyRemoved(_, dependency) => {
      let key = "dependency:" + dependency
      self.remove_search_hit(key)
    }
    _ => () // 其他 EventKind 不影响 search_index
  }
}

///|
fn Box::current_position(self : Box, event_id : String) -> Int32 {
  match self.event_index_cache {
    Some((_, positions, _)) =>
      match positions.get(event_id) {
        Some(pos) => pos
        None => 0
      }
    None => 0
  }
}

///|
fn Box::upsert_search_hit(
  self : Box,
  index_key : String,
  hit : SearchHit,
) -> Unit {
  profile_hit("index.upsert")
  // P2 修复：此处曾有遗留调试 println——search_index 缓存构建后（如
  // dump_search_index），每次 apply 的增量维护都会向 stdout 输出非 JSON
  // 行，污染 bridge 持久协议流（SDK readline 解析 bad json → 误判进程死
  // 亡 → 降级 one-shot 空盒毒化）。协议进程 stdout 只允许 JSON 响应行。
  match self.search_index_cache {
    Some(hits) =>
      match self.search_index_id_index.get(index_key) {
        Some(pos) => {
          let old_hit = hits[pos]
          hits[pos] = hit // LWW 覆盖同 id
          // C9：LWW 原地替换可能破坏 hits 的 position 单调（stream_search
          // 二分定位前提）——O(1) 失序检查置 false（线性兜底）
          match self.inverted_index_cache {
            Some(index) =>
              if index.position_monotonic &&
                (
                  (pos > 0 && hits[pos - 1].position > hit.position) ||
                  (
                    pos + 1 < hits.length() &&
                    hit.position > hits[pos + 1].position
                  )
                ) {
                index.position_monotonic = false
              }
            None => ()
          }
          // P1-a 倒排细粒度同步：旧 hit 的 gram/field 移除、新 hit 插入
          self.inverted_replace_hit(old_hit, hit, pos)
        }
        None => {
          self.search_index_id_index.set(index_key, hits.length())
          hits.push(hit)
          // C9：追加尾部——position 仍须大于前尾（事件 clock 递增前提），
          // 失序（如 delta merge 交错）置 false
          match self.inverted_index_cache {
            Some(index) =>
              if index.position_monotonic &&
                hits.length() > 1 &&
                hits[hits.length() - 2].position > hit.position {
                index.position_monotonic = false
              }
            None => ()
          }
          self.inverted_insert_hit(hit, hits.length() - 1)
        }
      }
    None => () // 无缓存时跳过，下次 search_index() 会全量构建
  }
}

///|
fn Box::remove_search_hit(self : Box, index_key : String) -> Unit {
  match self.search_index_cache {
    Some(hits) =>
      match self.search_index_id_index.get(index_key) {
        Some(pos) => {
          ignore(hits.remove(pos))
          // P1-a 倒排失效：删除后全量位置前移，惰性重建比逐条维护省
          self.inverted_index_cache = None
          self.search_index_id_index.remove(index_key)
          // 删除后 pos 之后的所有 index 前移
          for k in self.search_index_id_index.keys() {
            match self.search_index_id_index.get(k) {
              Some(idx) if idx > pos =>
                self.search_index_id_index.set(k, idx - 1)
              _ => ()
            }
          }
        }
        None => ()
      }
    None => ()
  }
}

///|
/// 合并专用拷贝：复制原始事件与元信息。deep=true 时同时复制派生状态
/// （B2：merge 复用增量路径的前提——apply_events_incremental 契约要求
/// 「已 rebuild 好的 Box」），使 merge_events 能对纯新增事件走增量 apply
/// 而免全量 rebuild。派生状态逐字段对照 rebuild 全量路径的 base copy 段，
/// 碰撞索引由 rebuild_entity_indexes 从状态重建（零遗漏）；5 个缓存与
/// agent_clocks_cache 不复制（惰性重建，new_box 默认即空）。
fn Box::copy_box_for_merge(self : Box, deep? : Bool) -> Box {
  let copy = new_box(self.task_id, self.agent_id)
  copy.template = self.template
  copy.slots = self.slots.copy()
  copy.events = self.events.copy()
  copy.base = match self.base {
    Some(base) => Some(base.copy())
    None => None
  }
  copy.now = self.now
  copy.clock = self.clock
  if deep.unwrap_or(false) {
    for key in self.facts.keys() {
      match self.facts.get(key) {
        Some(value) =>
          copy.facts.set(key, {
            object: value.object,
            event_id: value.event_id,
            retracted: value.retracted,
            valid_from: value.valid_from,
            valid_to: value.valid_to,
            source: value.source,
            confidence: value.confidence,
          })
        None => ()
      }
    }
    for dep in self.dependencies.keys() {
      match self.dependencies.get(dep) {
        Some(value) => copy.dependencies.set(dep, { event_id: value.event_id, })
        None => ()
      }
    }
    for vid in self.vectors.keys() {
      match self.vectors.get(vid) {
        Some(value) => copy.vectors.set(vid, value.copy())
        None => ()
      }
    }
    for task_id in self.tasks.keys() {
      match self.tasks.get(task_id) {
        Some(fields) => copy.tasks.set(task_id, copy_fields(fields))
        None => ()
      }
    }
    for id in self.decision_ids {
      match self.decisions.get(id) {
        Some(value) =>
          copy.decisions.set(id, {
            id: value.id,
            question: value.question,
            choice: value.choice,
            rationale: value.rationale,
            supersedes: value.supersedes,
            superseded_by: value.superseded_by,
            depends_on: value.depends_on.copy(),
          })
        None => ()
      }
      copy.decision_ids.push(id)
    }
    for id in self.observation_ids {
      match self.observations.get(id) {
        Some(value) =>
          copy.observations.set(id, {
            id: value.id,
            tool: value.tool,
            status: value.status,
            summary: value.summary,
            task_id: value.task_id,
            output_ref: value.output_ref,
          })
        None => ()
      }
      copy.observation_ids.push(id)
    }
    for id in self.artifact_ids {
      match self.artifacts.get(id) {
        Some(value) =>
          copy.artifacts.set(id, {
            id: value.id,
            name: value.name,
            uri: value.uri,
            content_hash: value.content_hash,
          })
        None => ()
      }
      copy.artifact_ids.push(id)
    }
    for sk in self.policies.keys() {
      match self.policies.get(sk) {
        Some(v) =>
          copy.policies.set(sk, {
            scope: v.scope,
            key: v.key,
            value: v.value,
            enabled: v.enabled,
          })
        None => ()
      }
    }
    for f in self.merge_strategies.keys() {
      match self.merge_strategies.get(f) {
        Some(v) => copy.merge_strategies.set(f, v)
        None => ()
      }
    }
    for a in self.permissions.keys() {
      match self.permissions.get(a) {
        Some(v) => copy.permissions.set(a, v)
        None => ()
      }
    }
    for k in self.field_visibility.keys() {
      match self.field_visibility.get(k) {
        Some(v) => copy.field_visibility.set(k, v)
        None => ()
      }
    }
    for f in self.sensitive_fields.keys() {
      match self.sensitive_fields.get(f) {
        Some(v) => copy.sensitive_fields.set(f, v)
        None => ()
      }
    }
    // G7：脱敏策略旁路表随深拷贝一并复制。
    for f in self.sensitive_modes.keys() {
      match self.sensitive_modes.get(f) {
        Some(v) => copy.sensitive_modes.set(f, v)
        None => ()
      }
    }
    // G5：角色/组旁路表随深拷贝一并复制。
    for f in self.agent_roles.keys() {
      match self.agent_roles.get(f) {
        Some(v) => copy.agent_roles.set(f, v)
        None => ()
      }
    }
    for f in self.group_members.keys() {
      match self.group_members.get(f) {
        Some(v) => copy.group_members.set(f, v)
        None => ()
      }
    }
    for f in self.group_perms.keys() {
      match self.group_perms.get(f) {
        Some(v) => copy.group_perms.set(f, v)
        None => ()
      }
    }
    // I2：命名引用旁路表随深拷贝一并复制。
    for f in self.named_refs.keys() {
      match self.named_refs.get(f) {
        Some(v) => copy.named_refs.set(f, v)
        None => ()
      }
    }
    match self.integrity_ledger {
      Some(v) => copy.integrity_ledger = Some(v)
      None => ()
    }
    for id in self.action_ids {
      match self.actions.get(id) {
        Some(value) =>
          copy.actions.set(id, {
            id: value.id,
            key: value.key,
            description: value.description,
            priority: value.priority,
            depends_on: value.depends_on.copy(),
            requires_approval: value.requires_approval,
            retry_delay: value.retry_delay,
            retry_max: value.retry_max,
            attempts: value.attempts,
            status: value.status,
            observation_id: value.observation_id,
            plan_id: value.plan_id,
          })
        None => ()
      }
      copy.action_ids.push(id)
    }
    // 三件套与源盒对齐（派生状态精确 = replay(events) 的产物）；碰撞索引
    // 从复制后的状态重建（与 rebuild 全量路径同一函数，零字段遗漏）。
    copy.replayed_clock = self.replayed_clock
    copy.replayed_count = self.replayed_count
    copy.rebuild_entity_indexes()
  }
  copy
}

///|
fn Box::apply_template(self : Box, name : String) -> Result[Unit, LoomError] {
  let slots = match template_slots(name) {
    Some(value) => value
    None => return Err(UnknownTemplate)
  }
  self.template = Some(name)
  self.slots = slots
  Ok(())
}

///|
pub fn Box::template(self : Box) -> String? {
  self.template
}

///|
pub fn Box::slots(self : Box) -> Array[BoxSlot] {
  self.slots.copy()
}

///|
pub fn Box::task_id(self : Box) -> String {
  self.task_id
}

///|
pub fn Box::agent_id(self : Box) -> String {
  self.agent_id
}

///|
pub fn Box::clock(self : Box) -> Int32 {
  self.clock
}

///|
pub fn Box::events(self : Box) -> Array[Event] {
  self.build_event_index().0.copy()
}

///|
pub fn Box::event_count(self : Box) -> Int32 {
  let dropped = match self.base {
    Some(base) => base.events_dropped
    None => 0
  }
  dropped + self.events.length()
}

///|
pub fn Box::stored_event_count(self : Box) -> Int32 {
  self.events.length()
}

///|
/// 增量 apply 一组事件到已 rebuild 好的 Box。用于 checkpoint + delta restore：
/// checkpoint.restore() 得到 prefix box.clock = N，然后 new_events 全 clock > N。
/// O(delta) 增量更新，不重新 rebuild 所有事件。
pub fn Box::apply_events_incremental(
  self : Box,
  new_events : Array[Event],
) -> Box {
  let baseline = self.clock
  let known : Map[String, Unit] = Map([])
  for event in self.events {
    known.set(event.id, ())
  }
  for event in new_events {
    // 只接受合法、未被应用过、且晚于当前基线的增量事件（delta 契约）。
    if valid_event(event) && !known.contains(event.id) && event.clock > baseline {
      known.set(event.id, ())
      if event.clock > self.clock {
        self.clock = event.clock
      }
      self.events.push(event)
      self.apply_one_event(event)
      self.incremental_update_caches(event)
    }
  }
  // 与全量 rebuild 末尾对齐：编号规范化、排序与引用重写，保证 state_hash 等价。
  self.normalize_observation_ids()
  self.decision_ids.sort_by(compare_storage_key)
  self.artifact_ids.sort_by(compare_storage_key)
  self.action_ids.sort_by(compare_storage_key)
  self.rewrite_references()
  // delta 契约保证 new_events 全部 clock > baseline 且无重复 id：增量应用后的
  // 集合状态与全量 replay 等价（p0_incremental_equiv_test 锁死）。replayed_clock
  // 已由 apply_one_event 维护（box.mbt:1163），这里补齐 replayed_count，使后续
  // rebuild 命中快速路径（免全量排序），restore_checkpoint 后的读路径受益。
  self.replayed_clock = self.clock
  self.replayed_count = self.events.length()
  self.invalidate_caches()
  self
}

///|
fn digit_at(value : String, index : Int32) -> Int32? {
  match value.get_char(index) {
    Some(char) =>
      if char.is_ascii_digit() {
        Some(char.to_int() - '0'.to_int())
      } else {
        None
      }
    None => None
  }
}

///|
fn valid_date(value : String) -> Bool {
  if value.length() != 10 {
    return false
  }
  if value.get_char(4) != Some('-') || value.get_char(7) != Some('-') {
    return false
  }
  let month_high = match digit_at(value, 5) {
    Some(digit) => digit
    None => return false
  }
  let month_low = match digit_at(value, 6) {
    Some(digit) => digit
    None => return false
  }
  let day_high = match digit_at(value, 8) {
    Some(digit) => digit
    None => return false
  }
  let day_low = match digit_at(value, 9) {
    Some(digit) => digit
    None => return false
  }
  let mut year = 0
  for index in [0, 1, 2, 3] {
    match digit_at(value, index) {
      Some(digit) => year = year * 10 + digit
      None => return false
    }
  }
  let month = month_high * 10 + month_low
  let day = day_high * 10 + day_low
  if month < 1 || month > 12 {
    return false
  }
  let leap = year % 400 == 0 || (year % 4 == 0 && year % 100 != 0)
  let days = match month {
    2 => if leap { 29 } else { 28 }
    4 | 6 | 9 | 11 => 30
    _ => 31
  }
  day >= 1 && day <= days
}

///|
fn valid_confidence(confidence : Double?) -> Bool {
  match confidence {
    Some(value) => value.is_finite() && value >= 0.0 && value <= 1.0
    None => true
  }
}

///|
fn valid_fact_range(valid_from : String?, valid_to : String?) -> Bool {
  let start = match valid_from {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  let end = match valid_to {
    Some(value) => if valid_date(value) { true } else { return false }
    None => true
  }
  if !start || !end {
    return false
  }
  match valid_from {
    Some(from) =>
      match valid_to {
        Some(to) => from <= to
        None => true
      }
    None => true
  }
}

///|
pub fn Box::put_fact(
  self : Box,
  subject : String,
  predicate : String,
  object : String,
  valid_from? : String,
  valid_to? : String,
  source? : String,
  confidence? : Double,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  if object.is_blank() {
    return Err(EmptyObject)
  }
  if contains_unit_separator(subject) || contains_unit_separator(predicate) {
    return Err(InvalidKey)
  }
  let from = match valid_from {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  let to = match valid_to {
    Some(value) =>
      if value.is_blank() {
        None
      } else if !valid_date(value) {
        return Err(InvalidDate)
      } else {
        Some(value)
      }
    None => None
  }
  match from {
    Some(start) =>
      match to {
        Some(end) => if start > end { return Err(InvalidDate) }
        None => ()
      }
    None => ()
  }
  let effective_source = match source {
    Some(value) => if value.is_blank() { self.agent_id } else { value }
    None => self.agent_id
  }
  let confidence_value = match confidence {
    Some(value) =>
      if !valid_confidence(Some(value)) {
        return Err(InvalidConfidence)
      } else {
        Some(value)
      }
    None => None
  }
  Ok(
    self.append(
      FactSet(
        subject,
        predicate,
        object,
        from,
        to,
        Some(effective_source),
        confidence_value,
      ),
    ),
  )
}

///|
pub fn Box::now(self : Box) -> String {
  self.now
}

///|
pub fn Box::set_now(self : Box, date : String) -> Result[Unit, LoomError] {
  if !valid_date(date) {
    return Err(InvalidDate)
  }
  self.now = date
  // now 改变会影响事实时效过滤/搜索索引 → 失效相关缓存，避免返回按旧 now 构建的结果。
  self.invalidate_caches()
  Ok(())
}

///|
pub fn Box::retract_fact(
  self : Box,
  subject : String,
  predicate : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if subject.is_blank() {
    return Err(EmptySubject)
  }
  if predicate.is_blank() {
    return Err(EmptyPredicate)
  }
  Ok(self.append(FactRetracted(subject, predicate)))
}

///|
pub fn Box::retract_decision(
  self : Box,
  decision_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if decision_id.is_blank() {
    return Err(EmptyValue)
  }
  Ok(self.append(DecisionRetracted(decision_id)))
}

///|
pub fn Box::retract_observation(
  self : Box,
  observation_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if observation_id.is_blank() {
    return Err(EmptyValue)
  }
  Ok(self.append(ObservationRetracted(observation_id)))
}

///|
pub fn Box::retract_artifact(
  self : Box,
  artifact_id : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if artifact_id.is_blank() {
    return Err(EmptyValue)
  }
  Ok(self.append(ArtifactRetracted(artifact_id)))
}

///|
pub fn Box::clear_task_field(
  self : Box,
  task_id : String,
  field : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  Ok(self.append(TaskFieldCleared(task_id, field)))
}

///|
pub fn Box::add_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyAdded(task_id, dependency)))
}

///|
pub fn Box::remove_dep(
  self : Box,
  task_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  Ok(self.append(DependencyRemoved(task_id, dependency)))
}

///|
pub fn Box::dependencies(self : Box) -> Array[String] {
  if self.dependencies.is_empty() {
    return []
  }
  let idx = self.build_reference_index()
  let seen : Map[String, Bool] = Map([])
  let result : Array[String] = []
  for key in self.dependencies.keys() {
    let author = match self.dependencies.get(key) {
      Some(state) => storage_key_author(state.event_id)
      None => ""
    }
    let display = resolve_typed_reference(
      idx.observation_candidates,
      idx.observation_display,
      idx.decision_candidates,
      idx.decision_display,
      idx.artifact_candidates,
      idx.artifact_display,
      idx.action_candidates,
      idx.action_display,
      key,
      author,
    )
    let value = if display == "" { key } else { display }
    if !seen.contains(value) {
      seen.set(value, true)
      result.push(value)
    }
  }
  result.sort_by(fn(a, b) { a.compare(b) })
  result
}

///|
pub fn Box::set_task(
  self : Box,
  task_id : String,
  field : String,
  value : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if task_id != self.task_id {
    return Err(TaskMismatch)
  }
  if field.is_blank() {
    return Err(EmptyField)
  }
  if contains_unit_separator(field) {
    return Err(InvalidKey)
  }
  if value.is_blank() {
    return Err(EmptyValue)
  }
  // I7：有 template 时校验 field 是否为已声明 field slot，且值匹配类型。
  // 无 template 或 slot 无 value_type → 不限制（向后兼容）。
  match self.template {
    Some(_) =>
      match self.find_field_slot(field) {
        Some(slot) =>
          match slot.value_type {
            Some(vt) =>
              if !value_matches_type(value, vt) {
                return Err(SlotViolation)
              }
            None => ()
          }
        None => return Err(SlotViolation)
      }
    None => ()
  }
  Ok(self.append(TaskFieldSet(task_id, field, value)))
}

///|
/// I7：按 field 名查找 kind=field 的 slot。
fn Box::find_field_slot(self : Box, field : String) -> BoxSlot? {
  for slot in self.slots {
    if slot.kind == "field" && slot.name == field {
      return Some(slot)
    }
  }
  None
}

///|
/// I7：值类型匹配判定。当前支持：
///   "enum:a,b,c" → value ∈ 逗号分隔枚举集
///   "agent" → value 符合 agent_id 语法
fn value_matches_type(value : String, value_type : String) -> Bool {
  if value_type.has_prefix("enum:") {
    let allowed = value_type[5:]
    for item in allowed.split(",") {
      if item == value {
        return true
      }
    }
    return false
  }
  if value_type == "agent" {
    return valid_agent_id(value)
  }
  // 未知类型声明不限制（向前兼容新类型）
  true
}

///|
pub fn Box::add_decision(
  self : Box,
  question : String,
  choice : String,
  rationale : String,
  supersedes? : String,
  depends_on? : Array[String],
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if question.is_blank() {
    return Err(EmptyQuestion)
  }
  if choice.is_blank() {
    return Err(EmptyChoice)
  }
  let dependencies : Array[String] = depends_on.unwrap_or([])
  for dependency in dependencies {
    if dependency.is_blank() {
      return Err(EmptyDependency)
    }
  }
  let next_clock = self.clock + 1
  let id = "decision:d" + next_clock.to_string()
  for dependency in dependencies {
    if decision_would_cycle(self, id, dependency) {
      return Err(DecisionCycle)
    }
  }
  let decision = self.append(
    DecisionAdded(id, question, choice, rationale, supersedes),
  )
  for dependency in dependencies {
    let _ = self.append(DecisionDepends(id, dependency))
  }
  Ok(decision)
}

///|
pub fn Box::link_decision(
  self : Box,
  decision_id : String,
  dependency : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if self.decision_by_id(decision_id) is None {
    return Err(DecisionNotFound)
  }
  if dependency.is_blank() {
    return Err(EmptyDependency)
  }
  if decision_would_cycle(self, decision_id, dependency) {
    return Err(DecisionCycle)
  }
  Ok(self.append(DecisionDepends(decision_id, dependency)))
}

///|
/// 观测编号碰撞时的消解标识：绑定事件坐标（author + clock），
/// 保证不同 Agent 的相同本地编号在合并后仍可区分。
fn observation_id(author : String, clock : Int32) -> String {
  author + "#o" + clock.to_string()
}

///|
fn storage_key_author(key : String) -> String {
  let parts = Array::from_iter(key.split("#"))
  let last = parts.length() - 1
  if last >= 1 {
    key[0:key.length() - parts[last].length() - 1].to_owned()
  } else {
    key
  }
}

///|
fn decision_origin(key : String) -> String {
  "decision:d" + observation_storage_clock(key).to_string()
}

///|
fn decision_fallback(key : String) -> String {
  storage_key_author(key) + "#d" + observation_storage_clock(key).to_string()
}

///|
fn Box::decision_storage_key_for(
  self : Box,
  decision_id : String,
  author : String,
) -> String {
  let candidates : Map[String, Bool] = Map([])
  if self.decisions.contains(decision_id) {
    candidates.set(decision_id, true)
  }
  index_gather(self.decision_origin_index, decision_id, candidates)
  index_gather(self.decision_display_index, decision_id, candidates)
  best_storage_key(candidates, author)
}

///|
fn Box::decision_storage_key(self : Box, decision_id : String) -> String {
  self.decision_storage_key_for(decision_id, "")
}

///|
fn Box::decision_by_id(self : Box, decision_id : String) -> DecisionState? {
  let key = self.decision_storage_key(decision_id)
  if key == "" {
    None
  } else {
    self.decisions.get(key)
  }
}

///|
fn artifact_origin(key : String) -> String {
  "artifact:a" + observation_storage_clock(key).to_string()
}

///|
fn artifact_fallback(key : String) -> String {
  storage_key_author(key) + "#art" + observation_storage_clock(key).to_string()
}

///|
fn Box::artifact_storage_key(self : Box, artifact_id : String) -> String {
  let candidates : Map[String, Bool] = Map([])
  if self.artifacts.contains(artifact_id) {
    candidates.set(artifact_id, true)
  }
  index_gather(self.artifact_origin_index, artifact_id, candidates)
  index_gather(self.artifact_display_index, artifact_id, candidates)
  best_storage_key(candidates, "")
}

///|
fn Box::artifact_storage_key_for(
  self : Box,
  artifact_id : String,
  author : String,
) -> String {
  let candidates : Map[String, Bool] = Map([])
  if self.artifacts.contains(artifact_id) {
    candidates.set(artifact_id, true)
  }
  index_gather(self.artifact_origin_index, artifact_id, candidates)
  index_gather(self.artifact_display_index, artifact_id, candidates)
  best_storage_key(candidates, author)
}

///|
fn Box::artifact_by_id(self : Box, artifact_id : String) -> ArtifactState? {
  let key = self.artifact_storage_key(artifact_id)
  if key == "" {
    None
  } else {
    self.artifacts.get(key)
  }
}

///|
fn action_origin(key : String) -> String {
  "a" + observation_storage_clock(key).to_string()
}

///|
fn action_fallback(key : String) -> String {
  storage_key_author(key) + "#act" + observation_storage_clock(key).to_string()
}

///|
fn Box::action_storage_key_for(
  self : Box,
  action_id : String,
  author : String,
) -> String {
  let candidates : Map[String, Bool] = Map([])
  index_gather(self.action_origin_index, action_id, candidates)
  index_gather(self.action_display_index, action_id, candidates)
  best_storage_key(candidates, author)
}

///|
fn Box::action_by_id(self : Box, action_id : String) -> ActionState? {
  let key = self.action_storage_key_for(action_id, "")
  if key == "" {
    None
  } else {
    self.actions.get(key)
  }
}

///|
fn is_resolved_observation_id(id : String) -> Bool {
  id.contains("#o")
}

///|
fn observation_storage_clock(key : String) -> Int32 {
  let parts = Array::from_iter(key.split("#"))
  let last = parts.length() - 1
  if last >= 0 {
    match parse_int(parts[last].to_owned()) {
      Some(value) => return value
      None => ()
    }
  }
  0
}

///|
fn compare_storage_key(a : String, b : String) -> Int32 {
  let by_clock = observation_storage_clock(a).compare(
    observation_storage_clock(b),
  )
  if by_clock != 0 {
    return by_clock
  }
  a.compare(b)
}

///|
/// 合并收敛的关键：观测展示编号与顺序必须只依赖事件集合，不能依赖
/// 合并方向或 apply 顺序。对同一原始编号（如两个 Agent 各自的 "o1"）
/// 的冲突组，按事件坐标确定性选出唯一保留者，其余改为 author#o{clock}。
fn Box::normalize_observation_ids(self : Box) -> Unit {
  if self.observation_ids.length() <= 1 {
    return
  }
  let keys_by_origin : Map[String, Array[String]] = Map([])
  for event in self.events {
    match event.kind {
      ObservationAdded(origin, _, _, _, _, _) => {
        let keys = keys_by_origin.get_or_init(origin, fn() {
          let empty : Array[String] = []
          empty
        })
        keys.push(event.id)
      }
      _ => ()
    }
  }
  // 旧 compact base 中已消解的项不再是原始编号，只把保留者纳入分组；
  // 败者保持 fallback，避免重复参与。
  match self.base {
    Some(base) =>
      for key in base.observation_ids {
        match base.observations.get(key) {
          Some(value) =>
            if !is_resolved_observation_id(value.id) {
              let keys = keys_by_origin.get_or_init(value.id, fn() {
                let empty : Array[String] = []
                empty
              })
              keys.push(key)
            }
          None => ()
        }
      }
    None => ()
  }
  for origin in keys_by_origin.keys() {
    match keys_by_origin.get(origin) {
      Some(keys) =>
        if keys.length() > 1 {
          keys.sort_by(compare_storage_key)
          let winner = keys[0]
          for key in keys {
            let target = if key == winner {
              origin
            } else {
              let parts = Array::from_iter(key.split("#"))
              let last = parts.length() - 1
              if last >= 1 {
                match parse_int(parts[last].to_owned()) {
                  Some(clock) =>
                    observation_id(
                      key[0:key.length() - parts[last].length() - 1].to_owned(),
                      clock,
                    )
                  None => key
                }
              } else {
                key
              }
            }
            match self.observations.get(key) {
              Some(value) =>
                if value.id != target {
                  self.observations.set(key, {
                    id: target,
                    tool: value.tool,
                    status: value.status,
                    summary: value.summary,
                    task_id: value.task_id,
                    output_ref: value.output_ref,
                  })
                }
              None => ()
            }
          }
        }
      None => ()
    }
  }
  self.observation_ids.sort_by(compare_storage_key)
  // 规范化会改写 display 编号，观测索引必须随之重建。
  self.observation_origin_index.clear()
  self.observation_display_index.clear()
  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(value) => {
        index_add_key(
          self.observation_origin_index,
          observation_origin(key),
          key,
        )
        index_add_key(self.observation_display_index, value.id, key)
      }
      None => ()
    }
  }
}

///|
fn observation_origin(key : String) -> String {
  "o" + observation_storage_clock(key).to_string()
}

///|
fn add_entity_candidate(
  candidates : Map[String, Array[String]],
  display_by_key : Map[String, String],
  key : String,
  display : String,
  origin : String,
) -> Unit {
  display_by_key.set(key, display)
  for id in [display, key, origin] {
    if !id.is_blank() {
      let keys = candidates.get_or_init(id, fn() {
        let empty : Array[String] = []
        empty
      })
      keys.push(key)
    }
  }
}

///|
/// 拆分引用中的 @author 限定：`core@author` -> (core, author)；
/// 无 @ 或 @ 后为空时返回 (reference, "")，保持原解析语义。
fn split_reference_author(reference : String) -> (String, String) {
  let parts = Array::from_iter(reference.split("@"))
  let last = parts.length() - 1
  if last >= 1 {
    let author = parts[last].to_owned()
    if !author.is_blank() {
      return (
        reference[0:reference.length() - author.length() - 1].to_owned(),
        author,
      )
    }
  }
  (reference, "")
}

///|
fn resolve_entity_candidate(
  candidates : Map[String, Array[String]],
  display_by_key : Map[String, String],
  id : String,
  author : String,
) -> String {
  if id.is_blank() {
    return ""
  }
  // 支持 `编号@author` 精确限定：只匹配指定作者的实体，命中不到则返回空
  // （不回退到其他作者），从而彻底消除跨 Agent 主动引用对方同号实体的歧义。
  let (core, override_author) = split_reference_author(id)
  let lookup = if override_author.is_blank() { id } else { core }
  match candidates.get(lookup) {
    Some(keys) => {
      let mut best = ""
      for pass in 0..<2 {
        for key in keys {
          let matches = if override_author.is_blank() {
            pass == 1 || storage_key_author(key) == author
          } else {
            pass == 0 && storage_key_author(key) == override_author
          }
          if matches {
            if best == "" || compare_storage_key(key, best) < 0 {
              best = key
            }
          }
        }
        if best != "" {
          match display_by_key.get(best) {
            Some(display) => return display
            None => return ""
          }
        }
        if !override_author.is_blank() {
          break
        }
      }
      ""
    }
    None => ""
  }
}

///|
fn resolve_typed_reference(
  observation_candidates : Map[String, Array[String]],
  observation_display : Map[String, String],
  decision_candidates : Map[String, Array[String]],
  decision_display : Map[String, String],
  artifact_candidates : Map[String, Array[String]],
  artifact_display : Map[String, String],
  action_candidates : Map[String, Array[String]],
  action_display : Map[String, String],
  reference : String,
  author : String,
) -> String {
  if reference.has_prefix("observation:") {
    let raw = reference[12:].to_owned()
    let display = resolve_entity_candidate(
      observation_candidates, observation_display, raw, author,
    )
    if display != "" {
      return "observation:" + display
    }
  } else if reference.has_prefix("decision:") {
    let raw = reference[9:].to_owned()
    let display = resolve_entity_candidate(
      decision_candidates, decision_display, raw, author,
    )
    if display != "" {
      return "decision:" + display
    }
  } else if reference.has_prefix("artifact:") {
    let raw = reference[9:].to_owned()
    let display = resolve_entity_candidate(
      artifact_candidates, artifact_display, raw, author,
    )
    if display != "" {
      return "artifact:" + display
    }
  } else if reference.has_prefix("action:") {
    let raw = reference[7:].to_owned()
    let display = resolve_entity_candidate(
      action_candidates, action_display, raw, author,
    )
    if display != "" {
      return "action:" + display
    }
  }
  let observation = resolve_entity_candidate(
    observation_candidates, observation_display, reference, author,
  )
  if observation != "" {
    return observation
  }
  let decision = resolve_entity_candidate(
    decision_candidates, decision_display, reference, author,
  )
  if decision != "" {
    return decision
  }
  let artifact = resolve_entity_candidate(
    artifact_candidates, artifact_display, reference, author,
  )
  if artifact != "" {
    return artifact
  }
  let action = resolve_entity_candidate(
    action_candidates, action_display, reference, author,
  )
  if action != "" {
    return action
  }
  reference
}

///|
/// 编号碰撞消解后，重写所有跨实体引用为当前存在的对外编号。
/// 源实体创建作者优先匹配，避免同一 Agent 内的引用被错误指向其他 Agent。
fn Box::rewrite_references(self : Box) -> Unit {
  let idx = self.build_reference_index()

  for key in self.decision_ids {
    match self.decisions.get(key) {
      Some(value) => {
        let author = storage_key_author(key)
        let depends : Array[String] = []
        for dependency in value.depends_on {
          depends.push(
            resolve_typed_reference(
              idx.observation_candidates,
              idx.observation_display,
              idx.decision_candidates,
              idx.decision_display,
              idx.artifact_candidates,
              idx.artifact_display,
              idx.action_candidates,
              idx.action_display,
              dependency,
              author,
            ),
          )
        }
        let supersedes = match value.supersedes {
          Some(raw) => {
            let display = resolve_entity_candidate(
              idx.decision_candidates,
              idx.decision_display,
              raw,
              author,
            )
            Some(if display == "" { raw } else { display })
          }
          None => None
        }
        let superseded_by = match value.superseded_by {
          Some(raw) => {
            let display = resolve_entity_candidate(
              idx.decision_candidates,
              idx.decision_display,
              raw,
              author,
            )
            Some(if display == "" { raw } else { display })
          }
          None => None
        }
        self.decisions.set(key, {
          id: value.id,
          question: value.question,
          choice: value.choice,
          rationale: value.rationale,
          supersedes,
          superseded_by,
          depends_on: depends,
        })
      }
      None => ()
    }
  }

  for key in self.action_ids {
    match self.actions.get(key) {
      Some(value) => {
        let author = storage_key_author(key)
        let depends : Array[String] = []
        for dependency in value.depends_on {
          let display = resolve_entity_candidate(
            idx.action_candidates,
            idx.action_display,
            dependency,
            author,
          )
          depends.push(if display == "" { dependency } else { display })
        }
        let observation_id = if value.observation_id.is_blank() {
          value.observation_id
        } else {
          let display = resolve_entity_candidate(
            idx.observation_candidates,
            idx.observation_display,
            value.observation_id,
            author,
          )
          if display == "" {
            value.observation_id
          } else {
            display
          }
        }
        self.actions.set(key, {
          id: value.id,
          key: value.key,
          description: value.description,
          priority: value.priority,
          depends_on: depends,
          requires_approval: value.requires_approval,
          retry_delay: value.retry_delay,
          retry_max: value.retry_max,
          attempts: value.attempts,
          status: value.status,
          observation_id,
          plan_id: value.plan_id,
        })
      }
      None => ()
    }
  }

  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(value) => {
        let output_ref = match value.output_ref {
          Some(reference) =>
            if reference.has_prefix("artifact:") {
              let raw = reference[9:].to_owned()
              let display = resolve_entity_candidate(
                idx.artifact_candidates,
                idx.artifact_display,
                raw,
                storage_key_author(key),
              )
              Some(
                if display == "" {
                  reference
                } else {
                  "artifact:" + display
                },
              )
            } else {
              Some(reference)
            }
          None => None
        }
        self.observations.set(key, {
          id: value.id,
          tool: value.tool,
          status: value.status,
          summary: value.summary,
          task_id: value.task_id,
          output_ref,
        })
      }
      None => ()
    }
  }
}

///|
/// 各实体类型的编号候选索引：把外部引用编号解析为“当前存在的展示编号”。
/// rewrite_references 与对外 dependencies()/dependency_views 复用同一构建逻辑。
struct ReferenceIndex {
  observation_candidates : Map[String, Array[String]]
  observation_display : Map[String, String]
  decision_candidates : Map[String, Array[String]]
  decision_display : Map[String, String]
  artifact_candidates : Map[String, Array[String]]
  artifact_display : Map[String, String]
  action_candidates : Map[String, Array[String]]
  action_display : Map[String, String]
}

///|
/// 引用索引带缓存：命中返回已构建结果；状态变更（append/rebuild/invalidate）时清空。
fn Box::build_reference_index(self : Box) -> ReferenceIndex {
  match self.reference_index_cache {
    Some(idx) => idx
    None => {
      let idx = self.compute_reference_index()
      self.reference_index_cache = Some(idx)
      idx
    }
  }
}

///|
fn Box::compute_reference_index(self : Box) -> ReferenceIndex {
  let observation_candidates : Map[String, Array[String]] = Map([])
  let observation_display : Map[String, String] = Map([])
  let decision_candidates : Map[String, Array[String]] = Map([])
  let decision_display : Map[String, String] = Map([])
  let artifact_candidates : Map[String, Array[String]] = Map([])
  let artifact_display : Map[String, String] = Map([])
  let action_candidates : Map[String, Array[String]] = Map([])
  let action_display : Map[String, String] = Map([])

  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(value) =>
        add_entity_candidate(
          observation_candidates,
          observation_display,
          key,
          value.id,
          observation_origin(key),
        )
      None => ()
    }
  }
  for key in self.decision_ids {
    match self.decisions.get(key) {
      Some(value) =>
        add_entity_candidate(
          decision_candidates,
          decision_display,
          key,
          value.id,
          decision_origin(key),
        )
      None => ()
    }
  }
  for key in self.artifact_ids {
    match self.artifacts.get(key) {
      Some(value) =>
        add_entity_candidate(
          artifact_candidates,
          artifact_display,
          key,
          value.id,
          artifact_origin(key),
        )
      None => ()
    }
  }
  // 内容哈希去重可能丢弃后到产物；为被丢弃事件的原始编号建立到现存
  // 产物的别名，避免 output_ref / dependencies 等引用指向已不存在的产物编号。
  for event in self.events {
    match event.kind {
      ArtifactAdded(_, _, _, content_hash) =>
        match self.artifact_by_hash(content_hash) {
          Some(artifact) =>
            add_entity_candidate(
              artifact_candidates,
              artifact_display,
              event.id,
              artifact.id,
              "artifact:a" + observation_storage_clock(event.id).to_string(),
            )
          None => ()
        }
      _ => ()
    }
  }
  for key in self.action_ids {
    match self.actions.get(key) {
      Some(value) =>
        add_entity_candidate(
          action_candidates,
          action_display,
          key,
          value.id,
          action_origin(key),
        )
      None => ()
    }
  }
  {
    observation_candidates,
    observation_display,
    decision_candidates,
    decision_display,
    artifact_candidates,
    artifact_display,
    action_candidates,
    action_display,
  }
}

///|
/// 判断单个引用是否指向“不存在”的实体（悬空）：仅对可追踪的实体引用
/// （observation/decision/artifact/action）判定；task:/fact: 等外部引用不视为悬空。
fn reference_target_exists(idx : ReferenceIndex, reference : String) -> Bool {
  if reference.is_blank() {
    return true
  }
  if reference.has_prefix("task:") || reference.has_prefix("fact:") {
    return true
  }
  if reference.has_prefix("observation:") {
    return resolve_entity_candidate(
        idx.observation_candidates,
        idx.observation_display,
        reference[12:].to_owned(),
        "",
      ) !=
      ""
  } else if reference.has_prefix("decision:") {
    return resolve_entity_candidate(
        idx.decision_candidates,
        idx.decision_display,
        reference[9:].to_owned(),
        "",
      ) !=
      ""
  } else if reference.has_prefix("artifact:") {
    return resolve_entity_candidate(
        idx.artifact_candidates,
        idx.artifact_display,
        reference[9:].to_owned(),
        "",
      ) !=
      ""
  } else if reference.has_prefix("action:") {
    return resolve_entity_candidate(
        idx.action_candidates,
        idx.action_display,
        reference[7:].to_owned(),
        "",
      ) !=
      ""
  }
  let observation = resolve_entity_candidate(
    idx.observation_candidates,
    idx.observation_display,
    reference,
    "",
  )
  if observation != "" {
    return true
  }
  let decision = resolve_entity_candidate(
    idx.decision_candidates,
    idx.decision_display,
    reference,
    "",
  )
  if decision != "" {
    return true
  }
  let artifact = resolve_entity_candidate(
    idx.artifact_candidates,
    idx.artifact_display,
    reference,
    "",
  )
  if artifact != "" {
    return true
  }
  let action = resolve_entity_candidate(
    idx.action_candidates,
    idx.action_display,
    reference,
    "",
  )
  action != ""
}

///|
/// 列出当前无法解析到现存实体的引用（决策/动作依赖、观测 output_ref、任务依赖）。
/// 目标从未存在的引用无法凭空修复，但可通过该报告被感知与处理（②）。
pub fn Box::dangling_references(self : Box) -> Array[DanglingReference] {
  let idx = self.build_reference_index()
  let result : Array[DanglingReference] = []
  for key in self.decision_ids {
    match self.decisions.get(key) {
      Some(decision) =>
        for dependency in decision.depends_on {
          if !reference_target_exists(idx, dependency) {
            result.push({
              category: "decision",
              owner: decision.id,
              reference: dependency,
            })
          }
        }
      None => ()
    }
  }
  for key in self.action_ids {
    match self.actions.get(key) {
      Some(action) =>
        for dependency in action.depends_on {
          if !reference_target_exists(idx, dependency) {
            result.push({
              category: "action",
              owner: action.id,
              reference: dependency,
            })
          }
        }
      None => ()
    }
  }
  for key in self.observation_ids {
    match self.observations.get(key) {
      Some(observation) =>
        match observation.output_ref {
          Some(reference) =>
            if !reference_target_exists(idx, reference) {
              result.push({
                category: "observation",
                owner: observation.id,
                reference,
              })
            }
          None => ()
        }
      None => ()
    }
  }
  for dependency in self.dependencies.keys() {
    if !reference_target_exists(idx, dependency) {
      result.push({
        category: "dependency",
        owner: self.task_id,
        reference: dependency,
      })
    }
  }
  result.sort_by(fn(a, b) {
    let by_category = a.category.compare(b.category)
    if by_category != 0 {
      return by_category
    }
    let by_owner = a.owner.compare(b.owner)
    if by_owner != 0 {
      return by_owner
    }
    a.reference.compare(b.reference)
  })
  result
}

///|
fn remove_id_from(ids : Array[String], target : String) -> Unit {
  let mut index = 0
  while index < ids.length() {
    if ids[index] == target {
      let _ = ids.remove(index)
      return
    }
    index = index + 1
  }
}

///|
fn Box::observation_storage_key_for(
  self : Box,
  observation_id : String,
  author : String,
) -> String {
  let candidates : Map[String, Bool] = Map([])
  if self.observations.contains(observation_id) {
    candidates.set(observation_id, true)
  }
  index_gather(self.observation_origin_index, observation_id, candidates)
  index_gather(self.observation_display_index, observation_id, candidates)
  best_storage_key(candidates, author)
}

///|
/// 按对外逻辑编号查找观测。内部存储键是事件坐标，不能直接用逻辑编号索引；
/// 先经 display 索引定位存储键，再取实体，避免线性扫描全部观测。
fn Box::observation_by_id(
  self : Box,
  observation_id : String,
) -> ObservationState? {
  let candidates : Map[String, Bool] = Map([])
  index_gather(self.observation_display_index, observation_id, candidates)
  let key = best_storage_key(candidates, "")
  if key == "" {
    None
  } else {
    self.observations.get(key)
  }
}

///|
fn normalized_output_ref(output_ref : String?) -> String? {
  match output_ref {
    Some(value) => if value.is_blank() { None } else { Some(value) }
    None => None
  }
}

///|
pub fn Box::add_observation(
  self : Box,
  tool : String,
  status : String,
  summary : String,
  task_id? : String,
  output_ref? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let task = task_id.unwrap_or(self.task_id)
  if task != self.task_id {
    return Err(TaskMismatch)
  }
  if tool.is_blank() {
    return Err(EmptyTool)
  }
  if status.is_blank() {
    return Err(EmptyStatus)
  }
  if summary.is_blank() {
    return Err(EmptySummary)
  }
  let next_clock = self.clock + 1
  let id = "o" + next_clock.to_string()
  Ok(
    self.append(
      ObservationAdded(
        id,
        tool,
        status,
        summary,
        task,
        normalized_output_ref(output_ref),
      ),
    ),
  )
}

///|
pub fn Box::add_observations(
  self : Box,
  observations : Array[ObservationInput],
) -> Result[Array[Event], LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  for observation in observations {
    if observation.tool.is_blank() {
      return Err(EmptyTool)
    }
    if observation.status.is_blank() {
      return Err(EmptyStatus)
    }
    if observation.summary.is_blank() {
      return Err(EmptySummary)
    }
    let task = observation.task_ref.unwrap_or(self.task_id)
    if task != self.task_id {
      return Err(TaskMismatch)
    }
  }
  let events : Array[Event] = []
  for observation in observations {
    let task = observation.task_ref.unwrap_or(self.task_id)
    let next_clock = self.clock + 1
    let id = "o" + next_clock.to_string()
    events.push(
      self.append(
        ObservationAdded(
          id,
          observation.tool,
          observation.status,
          observation.summary,
          task,
          normalized_output_ref(observation.output_ref),
        ),
      ),
    )
  }
  Ok(events)
}

///|
fn Box::artifact_by_hash(self : Box, content_hash : String) -> ArtifactState? {
  let candidates : Map[String, Bool] = Map([])
  index_gather(self.artifact_hash_index, content_hash, candidates)
  let key = best_storage_key(candidates, "")
  if key == "" {
    None
  } else {
    self.artifacts.get(key)
  }
}

///|
pub fn Box::add_artifact(
  self : Box,
  name : String,
  uri : String,
  content_hash : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if name.is_blank() {
    return Err(EmptyArtifactName)
  }
  if uri.is_blank() {
    return Err(EmptyArtifactUri)
  }
  if content_hash.is_blank() {
    return Err(EmptyContentHash)
  }
  let next_clock = self.clock + 1
  let id = "artifact:a" + next_clock.to_string()
  Ok(self.append(ArtifactAdded(id, name, uri, content_hash)))
}

///|
/// I4：产物内容寻址存储（CAS）便捷入口。计算内容的 sha256 作为 content_hash，
/// uri 自动设为 `cas:<sha256>` 指针——事件流仅存指针，不存大文件本体。
/// 调用者负责将 content 写入 blob 存储（如 `<root>/blobs/<sha256>`），
/// 内核只记录指针。同一内容的 sha256 相同 → 天然去重。
/// 返回 (event, content_hash)——调用者可用 content_hash 做 blob 寻址。
pub fn Box::add_artifact_cas(
  self : Box,
  name : String,
  content : String,
) -> Result[(Event, String), LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  if name.is_blank() {
    return Err(EmptyArtifactName)
  }
  let content_hash = sha256_hex(content)
  let uri = "cas:" + content_hash
  let next_clock = self.clock + 1
  let id = "artifact:a" + next_clock.to_string()
  let event = self.append(ArtifactAdded(id, name, uri, content_hash))
  Ok((event, content_hash))
}

///|
pub fn Box::set_policy(
  self : Box,
  key : String,
  value : String,
  enabled : Bool,
  scope? : String,
) -> Result[Event, LoomError] {
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  let effective_scope = scope.unwrap_or("box")
  if effective_scope.is_blank() {
    return Err(EmptyPolicyScope)
  }
  if key.is_blank() {
    return Err(EmptyPolicyKey)
  }
  if value.is_blank() {
    return Err(EmptyPolicyValue)
  }
  if contains_unit_separator(key) || contains_unit_separator(effective_scope) {
    return Err(InvalidKey)
  }
  Ok(self.append(PolicySet(effective_scope, key, value, enabled)))
}

///|
pub fn Box::disable_policy(
  self : Box,
  key : String,
  value : String,
  scope? : String,
) -> Result[Event, LoomError] {
  let effective_scope = scope.unwrap_or("box")
  self.set_policy(key, value, false, scope=effective_scope)
}

///|
/// I9：TTL 自动归档。读盒内 `retention` policy（scope="box"、key="retention"、
/// enabled），其 value 为保留的事件数 N——自动把**最早的 (ordered.length - N)**
/// 个事件 compact 进 base 冷段（保留最近 N 个热事件）。
///
/// 返回 `Some(CompactReport)` 表示已触发归档；`None` 表示无需归档（未设
/// retention policy / value 非法 / 没有可归档的前缀）。复用既有 `compact`
/// 的 hash 不变契约——**stateHash 不因此改动**。
pub fn Box::apply_retention(self : Box) -> Result[CompactReport?, LoomError] {
  let ttl = self.retention_ttl()
  if ttl < 0 {
    // 未设 / disabled / value 非法 → 无需归档。
    return Ok(None)
  }
  let (ordered, _, _) = self.build_event_index()
  // 保留最近 ttl 个事件 → 需归档 ordered.length - ttl 个前缀。
  if ttl >= ordered.length() {
    return Ok(None)
  }
  let prefix_count = ordered.length() - ttl
  // compact(at) 的 at 是「切点事件 id」（parse_snapshot_at 要求 E 前缀），
  // 归档 ordered[0..prefix_count)，即切点 = ordered[prefix_count - 1].id。
  let cutoff_id = ordered[prefix_count - 1].id
  match self.compact(at=cutoff_id) {
    Ok(report) => Ok(Some(report))
    Err(error) => Err(error)
  }
}

///|
/// 读 retention policy 的保留事件数；未设/disabled/非法返回 -1。
fn Box::retention_ttl(self : Box) -> Int32 {
  let storage_key = policy_storage_key("box", "retention")
  let policy = match self.policies.get(storage_key) {
    Some(value) => value
    None => return -1
  }
  if !policy.enabled {
    return -1
  }
  let parsed : Int32? = Some(@string.parse_int(policy.value)) catch {
    _ => None
  }
  match parsed {
    Some(n) if n >= 0 => n
    _ => -1
  }
}

///|
fn valid_event(event : Event) -> Bool {
  let kind_valid = match event.kind {
    FactSet(
      subject,
      predicate,
      object,
      valid_from,
      valid_to,
      source,
      confidence,
    ) =>
      !subject.is_blank() &&
      !predicate.is_blank() &&
      !object.is_blank() &&
      valid_fact_range(valid_from, valid_to) &&
      (match source {
        Some(value) => !value.is_blank()
        None => true
      }) &&
      valid_confidence(confidence)
    FactRetracted(subject, predicate) =>
      !subject.is_blank() && !predicate.is_blank()
    DependencyAdded(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DependencyRemoved(task_id, dependency) =>
      !task_id.is_blank() && !dependency.is_blank()
    DecisionDepends(decision_id, dependency) =>
      !decision_id.is_blank() && !dependency.is_blank()
    ArtifactAdded(id, name, uri, content_hash) =>
      !id.is_blank() &&
      !name.is_blank() &&
      !uri.is_blank() &&
      !content_hash.is_blank()
    PolicySet(scope, key, value, _) =>
      !scope.is_blank() && !key.is_blank() && !value.is_blank()
    MergeStrategySet(field, strategy) =>
      !field.is_blank() && !strategy.is_blank()
    SecuritySet(category, target, _, value) =>
      (
        category == "permission" ||
        category == "visibility" ||
        category == "sensitive" ||
        category == "seal"
      ) &&
      (category == "seal" || (!target.is_blank() && !value.is_blank()))
    ActionStateSet(
      id,
      key,
      description,
      priority,
      _,
      _,
      delay,
      maximum,
      attempts,
      status,
      _,
      _,
    ) =>
      !id.is_blank() &&
      !key.is_blank() &&
      !description.is_blank() &&
      !priority.is_blank() &&
      delay >= 0 &&
      maximum >= 0 &&
      attempts >= 0 &&
      (
        status == "pending" ||
        status == "approved" ||
        status == "done" ||
        status == "failed"
      )
    _ => true
  }
  !event.author.is_blank() &&
  event.clock > 0 &&
  event.id == event.author + "#" + event.clock.to_string() &&
  kind_valid
}

///|
/// B2 后缀判定（去重口径）：新增事件 = incoming 中 id 不在 existing 的部分。
/// 新增事件按 compare_event 排序后整体位于既有事件之后（min(new) > last）
/// ⇒ 增量 apply 顺序与全量 replay 的 sorted 序一致，派生状态逐字节等价
/// ⇒ 免全量 rebuild。O(N) id 集与 merge_events 的 known 构建同款成本；
/// 调用方（deep 拷贝决策）与 merge_events 内部以同一 (existing, incoming)
/// 判定，结果必然一致。无新增（幂等）或既有为空均视为后缀。
fn merge_suffix_eligible(
  existing_events : Array[Event],
  incoming : Array[Event],
) -> Bool {
  if incoming.is_empty() {
    return true
  }
  let ids : Map[String, Unit] = Map([])
  for event in existing_events {
    ids.set(event.id, ())
  }
  let mut mn : Event? = None
  for event in incoming {
    if ids.contains(event.id) {
      continue
    }
    match mn {
      None => mn = Some(event)
      Some(cur) => if compare_event(event, cur) < 0 { mn = Some(event) }
    }
  }
  match mn {
    None => true
    Some(m) =>
      match existing_events.last() {
        None => true
        Some(last) => compare_event(m, last) > 0
      }
  }
}

///|
fn Box::merge_events(
  self : Box,
  incoming : Array[Event],
) -> Result[MergeReport, LoomError] {
  for event in incoming {
    if !valid_event(event) {
      return Err(InvalidEvent)
    }
  }
  // 以 event.id 去重；同 id 且内容一致视为重复（幂等），
  // 同 id 但内容不同视为冲突（否则会静默丢失不同来源的事件），返回错误。
  let known : Map[String, Event] = Map([])
  for event in self.events {
    known.set(event.id, event)
  }
  let mut added = 0
  let mut duplicates = 0
  let new_events : Array[Event] = []
  // B2 后缀资格判定必须在 push 之前对既有事件序求值：push 之后新事件 id
  // 已并入 self.events，merge_suffix_eligible 的去重跳过会把全部 incoming
  // 判为重复 → mn=None → 恒真，重叠时钟合并（fork 后双方各自写同号事件）
  // 误走增量路径，向有序缓存尾部乱序 push（timeline 失序根因）。
  let suffix_pre = merge_suffix_eligible(self.events, incoming)
  for event in incoming {
    match known.get(event.id) {
      Some(existing) =>
        if encode_event(existing) != encode_event(event) {
          return Err(InvalidEvent)
        } else {
          duplicates = duplicates + 1
        }
      None => {
        known.set(event.id, event)
        self.events.push(event)
        new_events.push(event)
        added = added + 1
      }
    }
  }
  for event in incoming {
    if event.clock > self.clock {
      self.clock = event.clock
    }
  }
  let events_len = self.events.length()
  // B2：新增事件整体位于既有事件之后（后缀形态，delta 同步 merge 的常态）
  // ⇒ 既有序 ++ sorted(新增) 即全量 replay 序，逐个增量 apply 与 rebuild
  // 全量重放逐字节等价 ⇒ 免全量 rebuild。资格判定 suffix_pre 在 push 前
  // 求值（见上）。派生状态就绪防御（deep 拷贝产物 replayed_count
  // == push 前事件数）：调用方漏传 deep 时性能回退而非正确性问题——回退
  // 现状全量路径。
  let suffix_ok = suffix_pre && self.replayed_count == events_len - added
  if suffix_ok {
    // ═══ B2 增量路径 ═══ 派生状态已就绪（= replay(既有事件)），新事件
    // 按 compare_event 序逐个增量 apply——顺序与全量 replay 一致；尾段
    // 写回排序结果维持 events 已排序契约。
    let sorted_new = sorted_events(new_events)
    for event in sorted_new {
      self.apply_one_event(event)
      self.incremental_update_caches(event)
    }
    let mut w = events_len - added
    for event in sorted_new {
      self.events[w] = event
      w = w + 1
    }
    self.normalize_observation_ids()
    self.decision_ids.sort_by(compare_storage_key)
    self.artifact_ids.sort_by(compare_storage_key)
    self.action_ids.sort_by(compare_storage_key)
    self.rewrite_references()
    // E3 冲突日志批量增量推进：全部 incoming apply 完成后（merge_strategies
    // 终态）按合入序 track——与全扫的终态策略判定逐条等价（含「策略设置
    // 晚于同 field 多值写入」场景，wbtest 锁死）。
    for event in sorted_new {
      self.conflict_log_track(event)
    }
    // 三件套同步：replayed_clock 已由 apply_one_event 推至全局 max
    // （compare_event clock 首键 ⇒ sorted_new 的 clock 非降）。
    self.replayed_count = events_len
    self.append_base_clock = -1
  } else {
    self.rebuild()
  }
  Ok({
    added,
    duplicates,
    state_hash: self.state_hash(),
    new_events,
    // P1-c 冲突可观测：merge 后派生 conflict_log（同字段/键相邻翻转统计）
    conflicts: self.conflict_log(),
  })
}

///|
/// B2 变异式合并：直接把 b 的事件合并进 a（a 原地变异，不产生副本）。
/// bridge merge op 的主盒驻留 cache 且已 replay（派生状态就绪）——后缀
/// 形态（delta 同步 merge 的常态）走 merge_events 增量路径，零拷贝零
/// rebuild；fork 交错形态回退全量 rebuild（语义刚性）。copy 语义的
/// merge_boxes / merge_to_box_*（a 不变异契约）不受影响。
pub fn merge_into_box(a : Box, b : Box) -> Result[MergeReport, LoomError] {
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  if !a.can_write(a.agent_id) {
    return Err(PermissionDenied)
  }
  if a.base is Some(_) {
    return Err(CompactedSource)
  }
  if b.base is Some(_) {
    return Err(CompactedSource)
  }
  let events_to_merge = if a.task_id != b.task_id {
    // 跨 taskId 合并：改写 b 事件里的 task kind 字段归 a
    b.events.map(fn(e) { rewrite_event_for_task(e, b.task_id, a.task_id) })
  } else {
    b.events
  }
  a.merge_events(events_to_merge)
}

///|
pub fn merge_boxes(a : Box, b : Box) -> Result[MergeReport, LoomError] {
  if a.template != b.template {
    return Err(TemplateMismatch)
  }
  if !a.can_write(a.agent_id) {
    return Err(PermissionDenied)
  }
  if a.base is Some(_) {
    return Err(CompactedSource)
  }
  if b.base is Some(_) {
    return Err(CompactedSource)
  }
  let events_to_merge = if a.task_id != b.task_id {
    // 跨 taskId 合并：改写 b 事件里的 task kind 字段归 a
    b.events.map(fn(e) { rewrite_event_for_task(e, b.task_id, a.task_id) })
  } else {
    b.events
  }
  // B2：后缀判定（与 merge_events 内部同输入同口径）——纯新增形态
  // （delta 同步 merge 的常态）deep 拷贝派生状态，使 merged 满足增量
  // apply 前提、免全量 rebuild；fork 交错形态回退现状全量路径。
  let deep = merge_suffix_eligible(a.events, events_to_merge)
  let merged = a.copy_box_for_merge(deep~)
  merged.merge_events(events_to_merge)
}

///|
fn Box::find_event(self : Box, event_id : String) -> Event? {
  for event in self.events {
    if event.id == event_id {
      return Some(event)
    }
  }
  None
}

///|
pub fn rewrite_event_for_task(
  event : Event,
  old_task_id : String,
  new_task_id : String,
) -> Event {
  let kind = match event.kind {
    TaskFieldSet(_, field, value) => TaskFieldSet(new_task_id, field, value)
    TaskFieldCleared(_, field) => TaskFieldCleared(new_task_id, field)
    ObservationAdded(id, tool, status, summary, _, output_ref) =>
      ObservationAdded(id, tool, status, summary, new_task_id, output_ref)
    DependencyAdded(_, dependency) => DependencyAdded(new_task_id, dependency)
    DependencyRemoved(_, dependency) =>
      DependencyRemoved(new_task_id, dependency)
    PolicySet(scope, key, value, enabled) =>
      PolicySet(
        if scope == "task:" + old_task_id {
          "task:" + new_task_id
        } else {
          scope
        },
        key,
        value,
        enabled,
      )
    _ => event.kind
  }
  // 注意：这里**不改 event.id / author / clock**。
  // fork 的 agent_id 加 task_id 后缀（sdk → sdk-{new_task_id}）天然隔离 counter，
  // 保持了 valid_event 的 id == author#clock 硬约束，import_events_jsonl / rebuild / replay 全兼容。
  {
    id: event.id,
    author: event.author,
    clock: event.clock,
    kind,
    schema_version: event.schema_version,
  }
}

///|
pub fn Box::fork(
  self : Box,
  new_task_id : String,
  agent_id? : String,
) -> Result[Box, LoomError] {
  if new_task_id.is_blank() {
    return Err(EmptyTaskId)
  }
  if new_task_id == self.task_id {
    return Err(TaskMismatch)
  }
  if !self.can_write(self.agent_id) {
    return Err(PermissionDenied)
  }
  // 默认 agent_id 加 task_id 后缀 —— 这是关键设计：
  // fork 出来的 box agent 不同，各自 edit 产生的 {agent}#{clock} 天然隔离，
  // merge 时不会被 event.id dedup 吞掉（不需要破坏 valid_event 的 id == author#clock 约束）
  let agent = agent_id.unwrap_or(self.agent_id + "-" + new_task_id)
  if agent.is_blank() {
    return Err(EmptyAgentId)
  }
  if !valid_agent_id(agent) {
    return Err(InvalidAgentId)
  }
  let forked = new_box(new_task_id, agent)
  // 继承源盒权限，并把新 agent 的权限对齐为源 agent 的当前权限，避免 fork 默认提权。
  for perm_agent in self.permissions.keys() {
    match self.permissions.get(perm_agent) {
      Some(value) => forked.permissions.set(perm_agent, value)
      None => ()
    }
  }
  forked.permissions.set(agent, self.permission(self.agent_id))
  forked.template = self.template
  forked.slots = self.slots.copy()
  forked.clock = self.clock
  forked.now = self.now
  forked.base = match self.base {
    Some(base) => Some(base.fork(self.task_id, new_task_id))
    None => None
  }
  let copied : Array[Event] = []
  for event in self.events {
    // 只改 kind 里的 task 字段，event.id 不动（保持 {agent}#{clock} 格式，valid_event 不变）
    copied.push(rewrite_event_for_task(event, self.task_id, new_task_id))
  }
  forked.events = copied
  forked.rebuild()
  Ok(forked)
}
