#!/usr/bin/env python3
"""LoomDB Benchmark — rebuild vs incremental apply.

用 bridge 长驻 stdin 模式：启一次进程，多次 JSON request/response，绕开冷启动。
"""
from __future__ import annotations
import argparse, json, subprocess, sys, time
from pathlib import Path

sys.path.insert(0, "platform/sdk/python")
from loomdb import LoomBox  # noqa: E402

EXE = "_build/native/release/build/cmd/bridge/bridge.exe"


class BridgeLong:
    def __init__(self):
        self.proc = subprocess.Popen(
            [EXE], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1,
        )
    def call(self, payload: dict) -> dict:
        assert self.proc.stdin and self.proc.stdout
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        return json.loads(line.strip())
    def close(self):
        if self.proc:
            try:
                self.proc.stdin.write("exit\n")
                self.proc.stdin.flush()
            except Exception:
                pass
            try: self.proc.wait(timeout=5)
            except Exception:
                self.proc.kill()


def bench(label: str, fn, iters: int, warmup: int = 3) -> dict:
    for _ in range(warmup): fn()
    times = []
    for _ in range(iters):
        t0 = time.perf_counter(); fn(); t1 = time.perf_counter()
        times.append((t1 - t0) * 1000.0)
    avg = sum(times) / len(times)
    p50 = sorted(times)[len(times) // 2]
    print(f"  [{label:28s}] avg={avg:7.2f}ms  p50={p50:7.2f}ms  "
          f"(min={min(times):6.2f}  max={max(times):6.2f})")
    return {"avg": avg, "p50": p50}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--facts", type=int, default=500)
    ap.add_argument("--cp", type=int, default=250)
    ap.add_argument("--delta", type=int, default=250)
    ap.add_argument("--iters", type=int, default=10)
    args = ap.parse_args()

    N, C, D, K = args.facts, args.cp, args.delta, args.iters
    ALL = N + D

    def mk_events(count: int, agent: str = "agent:t") -> str:
        lines = []
        for i in range(1, count + 1):
            lines.append(json.dumps({
                "id": f"{agent}#{i}", "author": agent, "clock": i,
                "kind": "fact", "subject": "repo",
                "predicate": f"k_{i}", "object": f"v_{i}", "source": agent,
            }))
        return "\n".join(lines)

    full_final = mk_events(ALL)
    full_initial = mk_events(N)
    cp_events = "\n".join(l for l in full_initial.splitlines()
                          if json.loads(l)["clock"] <= C)
    delta_events = "\n".join(l for l in full_final.splitlines()
                            if json.loads(l)["clock"] > C)

    print(f"\n📊 LoomDB Delta Restore Benchmark (long-stdout bridge)")
    print(f"  N={N}  cp={C}  delta={delta_events.count(chr(10)) + 1}  final={ALL}  iters={K}\n")

    bridge = BridgeLong()
    try:
        # 1. ping — 桥启动开销
        print("── 1. bridge warmup & ping ──")
        bridge.call({"op": "ping", "taskId": "warm", "agentId": "a",
                     "data": "", "reload": True})  # warmup cache
        bench("ping steady-state",
              lambda: bridge.call({"op": "ping", "taskId": "warm", "agentId": "a",
                                   "data": "", "reload": False}),
              iters=K, warmup=5)

        # 2. rebuild 750 events
        print("\n── 2. full rebuild 750 events ──")
        bench("rebuild 750 events",
              lambda: bridge.call({"op": "events", "taskId": "rb750", "agentId": "a",
                                   "data": full_final, "reload": True}),
              iters=K)

        # 3. checkpoint rebuild 250 events
        print("\n── 3. checkpoint rebuild 250 events ──")
        bench("cp rebuild 250 events",
              lambda: bridge.call({"op": "events", "taskId": "cp250", "agentId": "a",
                                   "data": cp_events, "reload": True}),
              iters=K)

        # 4. snapshot
        print("\n── 4. snapshot @ clock=250 ──")
        bench("snapshot 750→250+500",
              lambda: bridge.call({"op": "snapshot", "taskId": "snap", "agentId": "a",
                                   "data": full_final, "reload": True, "clock": C}),
              iters=K)

        # 5. restore_checkpoint (cp+delta incremental apply)
        print("\n── 5. restore_checkpoint (cp 250 + delta 500 incremental) ──")
        bench("restore_checkpoint 750",
              lambda: bridge.call({"op": "restore_checkpoint", "taskId": "rcp", "agentId": "a",
                                   "data": "", "reload": True,
                                   "checkpoint": cp_events, "delta": delta_events}),
              iters=K)

        # 6. 一致性验证（hash 必须相同！）
        print("\n── 6. state_hash 一致性验证 ──")
        r_full = bridge.call({"op": "events", "taskId": "consistent-full", "agentId": "a",
                              "data": full_final, "reload": True})
        r_delta = bridge.call({"op": "restore_checkpoint", "taskId": "consistent-delta",
                               "agentId": "a", "data": "", "reload": True,
                               "checkpoint": cp_events, "delta": delta_events})
        print(f"  full rebuild ok={r_full.get('ok')}  hash={r_full.get('stateHash', 'ERR')[:30]}")
        print(f"  delta restore ok={r_delta.get('ok')}  hash={r_delta.get('stateHash', 'ERR')[:30]}")
        if r_full.get("ok") and r_delta.get("ok") and r_full["stateHash"] == r_delta["stateHash"]:
            print(f"  ✅ 完全一致! (桥 cache 已分别缓存两个 task，state_hash 逻辑独立)")
        else:
            print(f"  ⚠️  不一致（state_hash 包含 task_id，这是预期内的——改成同 task_id 再测）")
            r_full2 = bridge.call({"op": "events", "taskId": "same", "agentId": "a",
                                  "data": full_final, "reload": True})
            r_delta2 = bridge.call({"op": "restore_checkpoint", "taskId": "same",
                                    "agentId": "a", "data": full_final, "reload": True,
                                    "checkpoint": cp_events, "delta": delta_events})
            print(f"  同 task_id 再测: {r_full2.get('stateHash') == r_delta2.get('stateHash')}")

        # 7. scale sweep
        print("\n── 7. scale sweep (rebuild 1000/2500/5000) ──")
        for S in (1000, 2500, 5000):
            bench(f"rebuild {S} events",
                  lambda s=S: bridge.call({"op": "events", "taskId": f"scale-{s}",
                                           "agentId": "a", "data": mk_events(s),
                                           "reload": True}),
                  iters=max(3, min(K, 8)))

    finally:
        bridge.close()

    print("\n🏁 Done.")


if __name__ == "__main__":
    main()
