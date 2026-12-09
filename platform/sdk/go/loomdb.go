// Package loomdb 是 LoomDB 的 Go SDK（P3 平台功能）——bridge JSON RPC 的
// one-shot 协议 v2 封装，对齐 Shell SDK（platform/sdk/shell/loombox.sh）。
//
// 形态：轻量集成。data=events.jsonl 全量（权威视图，无落后检测需求——
// events 全量重放永远正确），appendedEvents 追加写盘 O(增量)。
// 大盒高频写建议用 Python/JS SDK（v4 组合段/节流）。
//
// bridge 定位：LOOMBOX_BRIDGE env 优先，缺省 dist/loombox-bridge
// （cwd=仓库根）→ _build 产物 → PATH 中的 loombox-bridge。
package loomdb

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

// Bridge 是 one-shot bridge 调用器。
type Bridge struct {
	Path string
}

// NewBridge 按定位链解析 bridge 可执行路径。
func NewBridge() (*Bridge, error) {
	if p := os.Getenv("LOOMBOX_BRIDGE"); p != "" {
		if isExec(p) {
			return &Bridge{Path: p}, nil
		}
		return nil, fmt.Errorf("LOOMBOX_BRIDGE=%s 不可执行", p)
	}
	candidates := []string{
		"dist/loombox-bridge",
		"_build/native/release/build/cmd/bridge/bridge.exe",
	}
	for _, c := range candidates {
		if isExec(c) {
			return &Bridge{Path: c}, nil
		}
	}
	if p, err := exec.LookPath("loombox-bridge"); err == nil {
		return &Bridge{Path: p}, nil
	}
	return nil, errors.New("loomdb: bridge 可执行未找到（设 LOOMBOX_BRIDGE 或在仓库根运行）")
}

func isExec(p string) bool {
	info, err := os.Stat(p)
	return err == nil && !info.IsDir() && info.Mode()&0o111 != 0
}

// call 发起 one-shot 调用。data 非空时走 stdin 段协议：
// argv 请求行（data:"@@stdin"）+ stdin「data + __END__」（对齐 bridge LineBuf）。
func (b *Bridge) call(payload map[string]any, data string) (map[string]any, error) {
	if data != "" {
		payload["data"] = "@@stdin"
	}
	req, err := json.Marshal(payload)
	if err != nil {
		return nil, fmt.Errorf("loomdb: payload 序列化失败: %w", err)
	}

	var stdout, stderr bytes.Buffer
	if os.Getenv("LOOMBOX_DEBUG") != "" {
		fmt.Fprintf(os.Stderr, "loomdb debug: argv_req=%s data_len=%d\n", req, len(data))
	}
	if data != "" {
		// one-shot argv 模式：argv=request 行、stdin=data 段（对齐
		// Python _call_one_shot 的 subprocess.run([bridge, request])）——
		// 无 argv 时 bridge 走 stdin 主循环，会把 data 首行当 request。
		cmd := exec.Command(b.Path, string(req))
		cmd.Stdin = strings.NewReader(data + "\n__END__\n")
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
		err = cmd.Run()
	} else {
		cmd := exec.Command(b.Path, string(req))
		cmd.Stdout = &stdout
		cmd.Stderr = &stderr
		err = cmd.Run()
	}
	if err != nil {
		return nil, fmt.Errorf("loomdb: bridge 调用失败: %w stderr=%s", err, strings.TrimSpace(stderr.String()))
	}

	// 历史教训：取最后一行 JSON（防 stdout 残留行）
	lines := strings.Split(strings.TrimRight(stdout.String(), "\n"), "\n")
	last := lines[len(lines)-1]
	var result map[string]any
	if err := json.Unmarshal([]byte(last), &result); err != nil {
		return nil, fmt.Errorf("loomdb: bridge 响应解析失败: %w 行=%s", err, last)
	}
	if ok, _ := result["ok"].(bool); !ok {
		code, _ := result["code"].(string)
		return nil, fmt.Errorf("loomdb: bridge 返回错误 %s", code)
	}
	return result, nil
}

// LoomBox 是本地任务记忆盒的句柄。
type LoomBox struct {
	Root   string  // 盒根目录（.loombox）
	Task   string
	Agent  string
	Bridge *Bridge // 盒级 bridge（Create/Open 时定位，失败留 nil 到调用时报错）
}

// Create 建盒（box.json：task/agent）。
func Create(root, task, agent string) (*LoomBox, error) {
	if agent == "" {
		agent = "agent:planner"
	}
	dir := filepath.Join(root, task)
	if _, err := os.Stat(dir); err == nil {
		return nil, fmt.Errorf("loomdb: box exists: %s", task)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return nil, err
	}
	boxJSON := fmt.Sprintf(`{"task":%q,"agent":%q}`+"\n", task, agent)
	if err := os.WriteFile(filepath.Join(dir, "box.json"), []byte(boxJSON), 0o644); err != nil {
		return nil, err
	}
	return Open(root, task), nil
}

// Open 打开已有盒（agent 从 box.json 读，缺省 agent:planner）。
func Open(root, task string) *LoomBox {
	agent := "agent:planner"
	if raw, err := os.ReadFile(filepath.Join(root, task, "box.json")); err == nil {
		var boxJSON struct {
			Agent string `json:"agent"`
		}
		if json.Unmarshal(raw, &boxJSON) == nil && boxJSON.Agent != "" {
			agent = boxJSON.Agent
		}
	}
	return &LoomBox{Root: root, Task: task, Agent: agent, Bridge: mustBridge()}
}

// mustBridge 定位 bridge（失败返回 nil，调用时以错误形式报出——
// 允许 Open 在 bridge 未就绪时仍可读盘元数据）。
func mustBridge() *Bridge {
	b, err := NewBridge()
	if err != nil {
		return nil
	}
	return b
}

// List 列出根目录下的全部任务盒。
func List(root string) []string {
	entries, err := os.ReadDir(root)
	if err != nil {
		return nil
	}
	var tasks []string
	for _, e := range entries {
		if e.IsDir() && fileExists(filepath.Join(root, e.Name(), "box.json")) {
			tasks = append(tasks, e.Name())
		}
	}
	return tasks
}

func (b *LoomBox) eventsPath() string {
	return filepath.Join(b.Root, b.Task, "events.jsonl")
}

// eventsAll 读事件流全量（权威视图）。
func (b *LoomBox) eventsAll() string {
	raw, err := os.ReadFile(b.eventsPath())
	if err != nil {
		return ""
	}
	return string(raw)
}

// appendEvents 把 bridge 回传的 appendedEvents 追加写盘（encoding/json
// Unmarshal 已完成 \n/\" 反转义，对齐 Python json.loads 路径）。
func (b *LoomBox) appendEvents(appended string) error {
	if appended == "" {
		return nil
	}
	if !strings.HasSuffix(appended, "\n") {
		appended += "\n"
	}
	f, err := os.OpenFile(b.eventsPath(), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.WriteString(appended)
	return err
}

// apply 走 v2 协议 one-shot（data=events 全量），appendedEvents 追加写盘。
func (b *LoomBox) apply(ops []map[string]any) (map[string]any, error) {
	bridge := b.Bridge
	if bridge == nil {
		return nil, errors.New("loomdb: bridge 未定位（设 LOOMBOX_BRIDGE 或在仓库根运行）")
	}
	events := b.eventsAll()
	payload := map[string]any{
		"op":              "apply",
		"taskId":          b.Task,
		"agentId":         b.Agent,
		"protocolVersion": 2,
		"ops":             ops,
	}
	result, err := bridge.call(payload, events)
	if err != nil {
		return nil, err
	}
	appended, _ := result["appendedEvents"].(string)
	if err := b.appendEvents(appended); err != nil {
		return nil, err
	}
	return result, nil
}

// Set 写任务字段（set_task）。
func (b *LoomBox) Set(field, value string) (map[string]any, error) {
	return b.apply([]map[string]any{
		{"op": "set_task", "field": field, "value": value},
	})
}

// Fact 写事实（put_fact）。
func (b *LoomBox) Fact(subject, predicate, object string) (map[string]any, error) {
	return b.apply([]map[string]any{
		{"op": "put_fact", "subject": subject, "predicate": predicate, "object": object},
	})
}

// Observe 记观测（add_observation）。
func (b *LoomBox) Observe(tool, status, summary string) (map[string]any, error) {
	return b.apply([]map[string]any{
		{"op": "add_observation", "tool": tool, "status": status, "summary": summary},
	})
}

// 读路径便捷方法：data=events 全量 → bridge op。
func (b *LoomBox) readCall(op string, extra map[string]any) (map[string]any, error) {
	bridge := b.Bridge
	if bridge == nil {
		return nil, errors.New("loomdb: bridge 未定位（设 LOOMBOX_BRIDGE 或在仓库根运行）")
	}
	payload := map[string]any{
		"op":              op,
		"taskId":          b.Task,
		"agentId":         b.Agent,
		"protocolVersion": 2,
	}
	for k, v := range extra {
		payload[k] = v
	}
	result, err := bridge.call(payload, b.eventsAll())
	if err != nil {
		return nil, err
	}
	// 各读 op 的业务结果在响应的顶层具名字段（context/timeline/health）
	return result, nil
}

// Context 返回 ContextPack（result["context"]）。
func (b *LoomBox) Context() (map[string]any, error) {
	result, err := b.readCall("context", nil)
	if err != nil {
		return nil, err
	}
	ctx, _ := result["context"].(map[string]any)
	return ctx, nil
}

// Timeline 返回时间线（result["timeline"]）。
func (b *LoomBox) Timeline() ([]any, error) {
	result, err := b.readCall("timeline", nil)
	if err != nil {
		return nil, err
	}
	tl, _ := result["timeline"].([]any)
	return tl, nil
}

// Health 返回健康检查（result["health"]）。
func (b *LoomBox) Health() (map[string]any, error) {
	result, err := b.readCall("health", nil)
	if err != nil {
		return nil, err
	}
	h, _ := result["health"].(map[string]any)
	return h, nil
}

// StateHash 返回当前状态指纹（result["stateHash"]）。
func (b *LoomBox) StateHash() (string, error) {
	result, err := b.readCall("state_hash", nil)
	if err != nil {
		return "", err
	}
	h, _ := result["stateHash"].(string)
	return h, nil
}

func fileExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}
