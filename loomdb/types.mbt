///|
pub(all) enum EventKind {
  FactSet(String, String, String, String?, String?, String?, Double?)
  FactRetracted(String, String)
  DependencyAdded(String, String)
  DependencyRemoved(String, String)
  TaskFieldSet(String, String, String)
  DecisionAdded(String, String, String, String, String?)
  DecisionDepends(String, String)
  ObservationAdded(String, String, String, String, String, String?)
  ArtifactAdded(String, String, String, String)
  PolicySet(String, String, String, Bool)
  ActionStateSet(
    String,
    String,
    String,
    String,
    String,
    Bool,
    Int32,
    Int32,
    Int32,
    String,
    String,
    String,
  )
  MergeStrategySet(String, String)
  SecuritySet(String, String, String, String)
  DecisionRetracted(String)
  ObservationRetracted(String)
  ArtifactRetracted(String)
  TaskFieldCleared(String, String)
  // P2-13：向量持久化事件（id 命名向量、Array[Double] 浮点分量）——
  // 事件溯源使向量落盘/重放/跨端 bundle 同步全走既有通道；含向量的事件集
  // 会使 stateHash 值演进（部署级约束：向量能力需全端升级）。
  VectorSet(String, Array[Double])
}

///|
/// I1：事件 schema 版本字段。**不进 canonical、不进 stateHash**（encode_event
/// 不含此字段）——纯事件元数据，仅用于 JSONL 导出/导入的版本协商。旧事件
///（无 schemaVersion 字段导入）缺省 = 1。
pub(all) struct Event {
  id : String
  author : String
  clock : Int32
  kind : EventKind
  /// I1：事件 schema 版本。当前恒为 1；未来加字段时旧事件按 v1 处理。
  schema_version : Int32
}

///|
pub(all) enum LoomError {
  EmptyTaskId
  EmptyAgentId
  EmptySubject
  EmptyPredicate
  EmptyObject
  EmptyField
  EmptyValue
  EmptyQuestion
  EmptyChoice
  EmptyTool
  EmptyStatus
  EmptySummary
  TaskMismatch
  TaskNotFound
  FieldNotFound
  UnknownEvent
  InvalidEvent
  ImportFailed
  BoxExists
  UnknownTemplate
  TemplateMismatch
  CompactedSource
  InvalidDate
  FactNotFound
  InvalidConfidence
  InvalidSort
  EmptyDependency
  DecisionNotFound
  DecisionCycle
  EmptyArtifactName
  EmptyArtifactUri
  EmptyContentHash
  EmptyPolicyKey
  EmptyPolicyValue
  EmptyPolicyScope
  InvalidView
  InvalidBudget
  InvalidRange
  EmptyActionKey
  EmptyActionDescription
  EmptyActionPriority
  ActionNotFound
  InvalidActionState
  InvalidRetryPolicy
  EmptyGoal
  InvalidMergeStrategy
  InvalidIncrement
  InvalidQuery
  InvalidVector
  PermissionDenied
  InvalidAccess
  InvalidKey
  IntegrityFailed
  BridgeRestarted
  InvalidAgentId
  CryptoFailed
  KeyRequired
  VersionConflict
  ReadOnlyReplica
  // I5：行动增强校验错误
  InvalidCompletion
  EmptyMilestone
  EmptyDueDate
  // I7：模板 slot 校验错误（未声明 field / 值类型不匹配）
  SlotViolation
}

///|
pub fn LoomError::code(self : LoomError) -> String {
  match self {
    EmptyTaskId => "E_EMPTY_TASK_ID"
    EmptyAgentId => "E_EMPTY_AGENT_ID"
    InvalidAgentId => "E_INVALID_AGENT_ID"
    EmptySubject => "E_EMPTY_SUBJECT"
    EmptyPredicate => "E_EMPTY_PREDICATE"
    EmptyObject => "E_EMPTY_OBJECT"
    EmptyField => "E_EMPTY_FIELD"
    EmptyValue => "E_EMPTY_VALUE"
    EmptyQuestion => "E_EMPTY_QUESTION"
    EmptyChoice => "E_EMPTY_CHOICE"
    EmptyTool => "E_EMPTY_TOOL"
    EmptyStatus => "E_EMPTY_STATUS"
    EmptySummary => "E_EMPTY_SUMMARY"
    TaskMismatch => "E_TASK_MISMATCH"
    TaskNotFound => "E_TASK_NOT_FOUND"
    FieldNotFound => "E_FIELD_NOT_FOUND"
    UnknownEvent => "E_UNKNOWN_EVENT"
    InvalidEvent => "E_INVALID_EVENT"
    ImportFailed => "E_IMPORT_FAILED"
    BoxExists => "E_BOX_EXISTS"
    UnknownTemplate => "E_UNKNOWN_TEMPLATE"
    TemplateMismatch => "E_TEMPLATE_MISMATCH"
    CompactedSource => "E_COMPACTED_SOURCE"
    InvalidDate => "E_INVALID_DATE"
    FactNotFound => "E_FACT_NOT_FOUND"
    InvalidConfidence => "E_INVALID_CONFIDENCE"
    InvalidSort => "E_INVALID_SORT"
    EmptyDependency => "E_EMPTY_DEPENDENCY"
    DecisionNotFound => "E_DECISION_NOT_FOUND"
    DecisionCycle => "E_DECISION_CYCLE"
    EmptyArtifactName => "E_EMPTY_ARTIFACT_NAME"
    EmptyArtifactUri => "E_EMPTY_ARTIFACT_URI"
    EmptyContentHash => "E_EMPTY_CONTENT_HASH"
    EmptyPolicyKey => "E_EMPTY_POLICY_KEY"
    EmptyPolicyValue => "E_EMPTY_POLICY_VALUE"
    EmptyPolicyScope => "E_EMPTY_POLICY_SCOPE"
    InvalidView => "E_INVALID_VIEW"
    InvalidBudget => "E_INVALID_BUDGET"
    InvalidRange => "E_INVALID_RANGE"
    EmptyActionKey => "E_EMPTY_ACTION_KEY"
    EmptyActionDescription => "E_EMPTY_ACTION_DESCRIPTION"
    EmptyActionPriority => "E_EMPTY_ACTION_PRIORITY"
    ActionNotFound => "E_ACTION_NOT_FOUND"
    InvalidActionState => "E_INVALID_ACTION_STATE"
    InvalidRetryPolicy => "E_INVALID_RETRY_POLICY"
    EmptyGoal => "E_EMPTY_GOAL"
    InvalidMergeStrategy => "E_INVALID_MERGE_STRATEGY"
    InvalidIncrement => "E_INVALID_INCREMENT"
    InvalidQuery => "E_INVALID_QUERY"
    InvalidVector => "E_INVALID_VECTOR"
    PermissionDenied => "E_PERMISSION_DENIED"
    InvalidAccess => "E_INVALID_ACCESS"
    InvalidKey => "E_INVALID_KEY"
    IntegrityFailed => "E_INTEGRITY_FAILED"
    BridgeRestarted => "E_BRIDGE_RESTARTED"
    CryptoFailed => "E_CRYPTO_FAILED"
    KeyRequired => "E_KEY_REQUIRED"
    VersionConflict => "E_VERSION_CONFLICT"
    ReadOnlyReplica => "E_READ_ONLY_REPLICA"
    InvalidCompletion => "E_INVALID_COMPLETION"
    EmptyMilestone => "E_EMPTY_MILESTONE"
    EmptyDueDate => "E_EMPTY_DUE_DATE"
    SlotViolation => "E_SLOT_VIOLATION"
  }
}

///|
pub(all) struct FactView {
  subject : String
  predicate : String
  object : String
  event_id : String
  clock : Int32
  valid_from : String?
  valid_to : String?
  source : String?
  confidence : Double?
  confidence_display : String?
}

///|
/// P2-11 字段级范围索引的查询参数：四字段（valid_from/valid_to 为 ISO
/// 字典序时间窗、clock 为分配时钟数值、confidence 为 0.0-1.0 置信度）的
/// 双端闭区间；None 端=该端无约束。None 字段值的语义对齐 valid_at
/// （valid_from None=无起点恒匹配 valid_from 范围；confidence None=-1.0
/// 对齐 compare_fact_confidence 先例——即 confidence_min>0 时 None 不命中）。
pub(all) struct FactRange {
  valid_from_from : String?
  valid_from_to : String?
  valid_to_from : String?
  valid_to_to : String?
  clock_from : Int32?
  clock_to : Int32?
  confidence_min : Double?
  confidence_max : Double?
}

///|
pub(all) struct StateChange {
  value : String
  event_id : String
  clock : Int32
  author : String
}

///|
pub(all) struct Blocker {
  observation_id : String
  tool : String
  status : String
  summary : String
  output_ref : String?
  reason : String
}

///|
pub(all) struct DependencyView {
  dependency : String
  event_id : String
}

///|
/// 无法解析到现存实体的引用（悬空引用）。category 取值：decision/action/
/// observation/dependency；owner 为所属实体的展示编号或 task_id。
pub(all) struct DanglingReference {
  category : String
  owner : String
  reference : String
}

///|
pub(all) struct FactContradiction {
  subject : String
  predicate : String
  event_ids : Array[String]
  values : Array[String]
  sources : Array[String?]
  authors : Array[String]
}

///|
pub(all) struct FactExplanation {
  subject : String
  predicate : String
  object : String
  source : String?
  event_id : String
  valid_from : String?
  valid_to : String?
  confidence : Double?
  retracted : Bool
}

///|
pub(all) struct FieldView {
  field : String
  value : String
  event_id : String
}

///|
pub(all) struct DecisionView {
  id : String
  question : String
  choice : String
  rationale : String
  supersedes : String?
  superseded_by : String?
  depends_on : Array[String]
}

///|
pub(all) struct StaleDecision {
  id : String
  superseded_by : String
  referenced_by : Array[String]
}

///|
pub(all) struct ObservationView {
  id : String
  tool : String
  status : String
  summary : String
  task_id : String
  output_ref : String?
}

///|
pub(all) struct ObservationInput {
  tool : String
  status : String
  summary : String
  task_ref : String?
  output_ref : String?
}

///|
pub(all) struct ArtifactView {
  id : String
  name : String
  uri : String
  content_hash : String
}

///|
pub(all) struct PolicyView {
  scope : String
  key : String
  value : String
  enabled : Bool
}

///|
pub(all) struct ContextBudget {
  max_items : Int32?
  max_chars : Int32?
}

///|
pub(all) struct TimelineEntry {
  position : Int32
  event_id : String
  clock : Int32
  author : String
  kind : String
  summary : String
}

///|
pub(all) struct CausalEdge {
  from : String
  to : String
  relation : String
}

///|
/// I10 图节点：决策/观测/状态等因果图顶点。
pub(all) struct GraphNode {
  id : String
  kind : String
  label : String
}

///|
/// I10 决策依赖图：可直接渲染的节点+边结构，含环检测结果。
pub(all) struct DecisionGraph {
  nodes : Array[GraphNode]
  edges : Array[CausalEdge]
  // 环检测结果：每个环是节点 id 序列（含首尾节点）。无环时为空。
  cycles : Array[Array[String]]
}

///|
pub(all) struct DiffReport {
  from : String
  to : String
  facts_added : Array[String]
  facts_removed : Array[String]
  facts_changed : Array[String]
  decisions_added : Array[String]
  decisions_removed : Array[String]
  observations_added : Array[String]
  artifacts_added : Array[String]
  status_before : String
  status_after : String
}

///|
pub(all) struct RuleHit {
  rule : String
  matched : Bool
  description : String
}

///|
pub(all) struct HealthReport {
  contradictions : Int32
  stale_decisions : Int32
  unlinked_observations : Int32
}

///|
pub(all) struct ContextPack {
  agent_id : String
  task_id : String
  as_of : String
  sort : String
  template : String?
  status : String
  owner : String?
  priority : String?
  slots : Array[BoxSlot]
  fields : Array[FieldView]
  facts : Array[FactView]
  dependencies : Array[DependencyView]
  current_decision : DecisionView?
  decisions : Array[DecisionView]
  observations : Array[ObservationView]
  artifacts : Array[ArtifactView]
  policies : Array[PolicyView]
  blocked_reasons : Array[String]
}

///|
pub(all) struct ExplanationStep {
  kind : String
  id : String
  text : String
  rationale : String?
}

///|
pub(all) struct Explanation {
  task_id : String
  field : String
  value : String?
  chain : Array[ExplanationStep]
}

///|
pub(all) struct DecisionExplanation {
  id : String
  question : String
  choice : String
  rationale : String
  supersedes : String?
  superseded_by : String?
  depends_on : Array[String]
  chain : Array[ExplanationStep]
}

///|
pub(all) struct Action {
  id : String
  description : String
  reason : String
  assignee : String?
  key : String
  priority : String
  status : String
  depends_on : Array[String]
  requires_approval : Bool
  retry_plan : Array[String]
  storage_key : String
  // I5：行动/计划增强——子任务完成度（0.0-1.0，None=未设置）、
  // 里程碑名（None=非里程碑）、截止时间（ISO 8601，None=无截止）。
  // 三者均为旁路归约态（SecuritySet 派生），不进 canonical/stateHash。
  completion : Double?
  milestone : String?
  due_at : String?
}

///|
pub(all) struct PlanNode {
  action_id : String
  description : String
  priority : String
  status : String
  depends_on : Array[String]
  storage_key : String
}

///|
pub(all) struct PlanView {
  id : String
  goal : String
  nodes : Array[PlanNode]
}

///|
pub(all) struct MergeReport {
  added : Int32
  duplicates : Int32
  state_hash : String
  // P0-d 新增事件本体（other 侧有而主盒无）：协议 v4 merge 增量响应
  // 用（O(m) encode 取代 O(N) 全量导出）。顺序为 other 侧输入序。
  new_events : Array[Event]
  // P1-c 冲突可观测：merge 后 conflict_log 派生视图（同字段/键相邻翻转）
  conflicts : Array[ConflictEntry]
}

///|
pub(all) struct VersionEntry {
  agent : String
  clock : Int32
}

///|
pub(all) struct ConflictEntry {
  kind : String
  key : String
  old_value : String
  new_value : String
  old_event_id : String
  new_event_id : String
}

///|
/// E5 合并冲突可观测：conflict_log 聚合统计 + 解决建议。建议文案确定性
/// （按 key 字典序），供 health/audit 透出与调用方决策。
pub(all) struct ConflictStats {
  total : Int32
  field_conflicts : Int32
  fact_conflicts : Int32
  suggestions : Array[String]
}

///|
/// E7 合并 dry-run 预览：预演将发生的事件合入与冲突，不落盘（副本上执行
/// 同一条合并代码路径，与实际合并结果一致——E7 测试锁死）。
pub(all) struct MergePreview {
  // 实际将合入的事件数（id 去重 + base 段过滤后）
  new_event_count : Int32
  // 将合入的事件 id（输入序）
  new_event_ids : Array[String]
  // 由本次合入新引发的冲突明细（new_event_id ∈ new_event_ids）
  new_conflicts : Array[ConflictEntry]
  // 合并后派生状态的 stateHash（副本上计算，与实际合并逐字节一致）
  state_hash_after : String
}

///|
/// E4 同步协议消息：版本向量 + delta 事件 + 内容哈希，跨进程/跨机器可传输
/// （encode/decode 文本行协议）。收敛语义：接收端 sync_apply 幂等去重，
/// 仅交换 delta 即收敛（双向收敛/幂等重放由 e_sync 测试锁死）。
pub(all) struct SyncMessage {
  // 发送端盒 task_id（接收端必须同 task——同步是同 task 收敛语义）
  task_id : String
  // 发送端版本向量（author → max clock，含 base 段）
  vector : Array[VersionEntry]
  // 相对请求向量的 delta 事件（delta_sync 过滤：clock > 请求基线）
  events : Array[Event]
  // 事件内容完整性哈希（"sha256:..."，encode_event join "\n"）
  hash : String
}

///|
pub(all) struct CandidateView {
  field : String
  value : String
  event_id : String
  author : String
  clock : Int32
}

///|
pub(all) struct EventPack {
  content : String
  hash : String
  original_size : Int32
  packed_size : Int32
}

///|
pub(all) struct SearchHit {
  kind : String
  id : String
  text : String
  task_id : String
  event_id : String
  position : Int32
  fields : Map[String, String]
}

///|
pub(all) struct QueryOptions {
  kind : String?
  field : String?
  value : String?
  limit : Int32?
  cursor : String?
  // C3 范围/比较算子（None = 无范围过滤）。子句间 AND 语义；命中维度
  // 缺失（如无 confidence 的事实配 confidence 子句）→ 不匹配。
  range : Array[RangeClause]?
  // C7 布尔表达式（None = 无布尔组合）。有值时 query 走 eval_bool 集合
  // 代数路径，kind/field/value/range 仍在布尔命中集上后过滤（AND 语义），
  // limit/cursor 同样生效——布尔组合可随 query_across 下推到各盒。
  bool_expr : BoolExpr?
}

///|
/// C3 范围/比较子句：op ∈ {>=, <=, >, <, ==}（非法 op 在 query 入口返回
/// InvalidQuery）。value 比较按「双方可解析为整数 → 整数；否则双方可解析
/// 为浮点 → 浮点；否则字典序」三级回退（confidence 等 0-1 浮点值域由
/// 浮点级覆盖）。field 支持内建维度（clock 解析自 event_id；fact hit 的
/// valid_from/valid_to/confidence 查归约态）与 fields map 任意字段。
pub(all) struct RangeClause {
  field : String
  op : String
  value : String
}

///|
pub(all) struct AggregateGroup {
  key : String
  count : Int32
}

///|
pub(all) struct DependencyHop {
  from : String
  to : String
  depth : Int32
}

///|
pub(all) struct VectorEntry {
  id : String
  vector : Array[Double]
}

///|
pub(all) struct VectorHit {
  id : String
  score : Double
}

///|
pub(all) struct IntegrityReport {
  ok : Bool
  tampered_position : Int32
  checked : Int32
  expected_hash : String?
  actual_hash : String?
}

///|
pub(all) struct BoxInfo {
  task_id : String
  status : String
}

///|
pub fn BoxInfo::display(self : BoxInfo) -> String {
  self.task_id + " " + self.status
}

///|
pub(all) struct BoxSlot {
  kind : String
  name : String
  // I7：可选值类型声明（None = 任意值，向后兼容）。当前支持：
  //   "enum:open,in_progress,blocked,done" → 枚举值集（冒号后逗号分隔）
  //   "agent" → 须符合 agent_id 语法（非空、无空白/控制字符、不含 '#'）
  // 写路径（set_task）在有 template 时校验 field 是否为已声明 slot，
  // 且值匹配类型——非法写入入口被拒。
  value_type : String?
}

///|
pub(all) struct BoxPack {
  file_name : String
  task_id : String
  state_hash : String
  content : String
}

///|
pub(all) struct BoxSnapshot {
  task_id : String
  at : String
  position : Int32
  event_count : Int32
  state_hash : String
  content : String
}

///|
pub(all) struct CompactReport {
  task_id : String
  at : String
  removed : Int32
  kept : Int32
  stored_event_count : Int32
  event_count : Int32
  state_hash : String
}
