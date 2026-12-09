package loomdb

// Go SDK 端到端探针（对齐 Shell SDK 探针 scripts/shell_sdk_probe.sh 的
// 断言集）：create/list/set 写盘/fact appended 追加/context/timeline/
// health + Python SDK 跨 SDK 互读。运行：go test ./...（cwd=本包目录，
// bridge 经三级上溯定位 repo/dist 产物）。

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// repoRoot 从包目录（platform/sdk/go）上溯到仓库根，用于定位 dist 产物
// 与 Python SDK（跨 SDK 互读探针）。
func repoRoot(t *testing.T) string {
	t.Helper()
	wd, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	root := filepath.Dir(filepath.Dir(filepath.Dir(wd))) // go → sdk → platform → repo
	if _, err := os.Stat(filepath.Join(root, "dist", "loombox-bridge")); err != nil {
		t.Skipf("dist/loombox-bridge 缺失（须先构建 bridge）：root=%s", root)
	}
	return root
}

func TestGoSDKEndToEnd(t *testing.T) {
	root := t.TempDir()
	os.Setenv("LOOMBOX_BRIDGE", filepath.Join(repoRoot(t), "dist", "loombox-bridge"))

	// 1. create
	box, err := Create(root, "demo-task", "agent:ci")
	if err != nil {
		t.Fatalf("create 失败: %v", err)
	}
	if box.Agent != "agent:ci" {
		t.Errorf("create agent=%s 期望 agent:ci", box.Agent)
	}
	if _, err := os.Stat(filepath.Join(root, "demo-task", "box.json")); err != nil {
		t.Errorf("box.json 未落盘: %v", err)
	}

	// 2. list
	tasks := List(root)
	if len(tasks) != 1 || tasks[0] != "demo-task" {
		t.Errorf("list=%v 期望 [demo-task]", tasks)
	}

	// 3. set（写路径：data=events 全量 + appendedEvents 追加）
	r1, err := box.Set("status", "in-progress")
	if err != nil {
		t.Fatalf("set 失败: %v", err)
	}
	if ok, _ := r1["ok"].(bool); !ok {
		t.Errorf("set 响应 ok!=true: %v", r1)
	}
	ev1, _ := os.ReadFile(box.eventsPath())
	if strings.Count(string(ev1), "\n") != 1 {
		t.Errorf("set 后盘面应为 1 行，实为 %d", strings.Count(string(ev1), "\n"))
	}

	// 4. fact（appended 追加 → 盘面 2 行）
	if _, err := box.Fact("deploy", "service", "api-gateway"); err != nil {
		t.Fatalf("fact 失败: %v", err)
	}
	ev2, _ := os.ReadFile(box.eventsPath())
	if strings.Count(string(ev2), "\n") != 2 {
		t.Errorf("fact 后盘面应为 2 行，实为 %d", strings.Count(string(ev2), "\n"))
	}

	// 5. context（读回 status 与 fact）
	ctx, err := box.Context()
	if err != nil {
		t.Fatalf("context 失败: %v", err)
	}
	if ctx["status"] != "in-progress" {
		t.Errorf("context status=%v 期望 in-progress", ctx["status"])
	}
	factsJSON, _ := json.Marshal(ctx["facts"])
	if !strings.Contains(string(factsJSON), "api-gateway") {
		t.Errorf("context facts 缺 api-gateway: %s", factsJSON)
	}

	// 6. timeline
	tl, err := box.Timeline()
	if err != nil {
		t.Fatalf("timeline 失败: %v", err)
	}
	if len(tl) < 2 {
		t.Errorf("timeline 长度 %d 应 >=2", len(tl))
	}

	// 7. health
	h, err := box.Health()
	if err != nil {
		t.Fatalf("health 失败: %v", err)
	}
	if _, ok := h["contradictions"]; !ok {
		t.Errorf("health 缺 contradictions 字段: %v", h)
	}

	// 8. 重开（agent 从 box.json 恢复）+ StateHash 稳定
	reopened := Open(root, "demo-task")
	h1, err := box.StateHash()
	if err != nil {
		t.Fatalf("state_hash 失败: %v", err)
	}
	h2, err := reopened.StateHash()
	if err != nil {
		t.Fatalf("重开 state_hash 失败: %v", err)
	}
	if h1 != h2 {
		t.Errorf("重开 hash 漂移: %s vs %s", h1, h2)
	}
}

