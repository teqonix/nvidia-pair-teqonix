<!--
SPDX-FileCopyrightText: Copyright (c) 2026 NVIDIA CORPORATION & AFFILIATES. All rights reserved.
SPDX-License-Identifier: Apache-2.0
-->

# Technical Design Document: Engine-Scoped Node Prioritization, Warm-Model Affinity, and Fast-Failover Load Balancing

## 1. Executive Summary & Problem Statement

An architectural audit of the NVIDIA Personal AI Router (PAIR) codebase confirmed two critical routing limitations when the same model and engine are available across multiple nodes in a cluster:

1. **Lack of Node Prioritization & Warm-Model Affinity:**
   - **No Configurable Priority Tiers:** [`nvpair-job-scheduler`](file:///workspace/nvidia-pair-teqonix/services/nvpair-job-scheduler/schedule.go#L80-L128) and [`nvpair-proxy`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L1944-L2165) have no mechanism to prioritize preferred hardware tiers (e.g., preferring core nodes `mbp-ai-core`, `amd-ai-core-one`, `amd-ai-core-two` over worker nodes `turnstone-worker-one`, `turnstone-worker-two`). When nodes have equal load, ties are broken strictly by **alphabetical `hostUuid`** ([`schedule.go` L120](file:///workspace/nvidia-pair-teqonix/services/nvpair-job-scheduler/schedule.go#L120)).
   - **Dropped Warm-Model State (`LoadedByEngine`):** Even though [`nvpair-engine-manager`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/models.go#L42-L46) already polls resident VRAM models (`loadedByEngine`) and [`nvpair-node-scanner`](file:///workspace/nvidia-pair-teqonix/services/nvpair-node-scanner/directory.go#L244-L263) distributes `DirectoryNode.LoadedByEngine` to every node, [`subscribedToNode`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L2522-L2551) in `nvpair-proxy` discards `LoadedByEngine`. Consequently, PAIR routinely routes requests to a node that must cold-load a model from disk while another idle node already holds the model warm in VRAM.

2. **Requests Waiting on Busy Nodes While Capable Idle Nodes Sit Unused:**
   - **The `Pending + GPUPressure` Tie-Break Bug (Especially on Linux AMD Nodes):** In [`Manager.rankAt`](file:///workspace/nvidia-pair-teqonix/services/nvpair-job-scheduler/schedule.go#L111-L121) and [`Proxy.reserveCandidate`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L2141-L2148), PAIR sums `Pending + GPUPressure` and breaks ties by lower `GPUPressure`. Because [`stats_linux.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-node-info/stats_linux.go#L157-L174) only queries `nvidia-smi`, Linux AMD nodes (`amd-ai-core-*`) always report `telemetryValid = false` and receive a permanent penalty of `unknownGPUPressure = 1` ([`telemetry.go` L17](file:///workspace/nvidia-pair-teqonix/services/nvpair-job-scheduler/telemetry.go#L17)). Thus, a busy node actively running 1 job with `<40%` smoothed utilization (`Pending = 1, GPUPressure = 0`, sum = `1`) ties with a **100% idle AMD node** (`Pending = 0, GPUPressure = 1`, sum = `1`) and **wins the tie-breaker** (`GPUPressure 0 < 1`), steering a second request to wait in the busy node's queue while the idle node sits unused.
   - **Silent Engine Queuing & 120s Wait (`awaitFirstBody`):** When two nodes dispatch concurrently (cross-node race) or a snapshot wipe race occurs in [`SetPrioritySnapshot`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L2509-L2514), the target inference engine (`llama-server`, `ollama`, `lmstudio`) accepts the TCP connection and silently queues the second request internally rather than returning `HTTP 429`. The calling proxy then blocks in [`awaitFirstBody`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L699-L724) for up to **`120s` (`firstBodyTimeout`)** before failing over to an idle peer.

---

## 2. Design Goals & Non-Goals

### Goals
- **Lightweight, Minimal-Diff Footprint (~100 LOC across 4 Go packages):** Require zero UI changes, zero new background processes, and zero new JSON-RPC methods.
- **Engine-Scoped Priority Configuration via `NVPAIR_PRIORITY`:** Allow operators to set `NVPAIR_PRIORITY=<int>` directly in an engine's Launch Settings (`launchText` environment variables, editable locally or remotely from the existing PAIR UI/TUI). Lower numbers represent higher priority tiers (e.g., `1` = Core Tier 1, `2` = Worker Tier 2, default = `10`).
- **Lexicographical Candidate Ranking:** Strictly order eligible model owners by:
  1. **Active Load (`Pending + LocalReservations`)** — idle (`0`) always beats busy (`> 0`).
  2. **Model Warm in VRAM (`LoadedByEngine`)** — warm (`true`) beats cold (`false`).
  3. **Engine Priority Tier (`NVPAIR_PRIORITY`)** — lower integer tier wins (default `10`).
  4. **GPU Pressure (`0..3`)** — lower smoothed utilization band wins.
  5. **Local Node Preference & Deterministic `HostUUID` Tie-Break.**
- **Sub-2ms Fast-Busy Failover (`X-NVPAIR-If-Idle`):** Prevent requests from waiting in an engine's internal queue when another eligible node is idle.

### Non-Goals
- Modifying the Electron React UI or TUI schemas (existing **Engine settings -> Launch command** already supports editing environment variables per engine on local and paired nodes).
- Parsing engine-specific `/slots` endpoints (handled engine-agnostically at the proxy ingress boundary).

---

## 3. Architecture & Data Flow

```mermaid
flowchart LR
    subgraph NodeA["Originating Node (nvpair-proxy)"]
        Client["Client Request<br/>POST /v1/chat/completions"]
        Resolve["resolveCandidates & reserveCandidate<br/>1. ActiveLoad (Pending + Res)<br/>2. Warm in VRAM (LoadedModels)<br/>3. Engine Tier (NVPAIR_PRIORITY)<br/>4. GPUPressure<br/>5. Self / HostUUID"]
    end

    subgraph NodeB["Candidate 1: Busy Peer (nvpair-proxy)"]
        IngressB["handleClusterIngress<br/>localInFlight == 1<br/>Sees X-NVPAIR-If-Idle: 1"]
        EngineB["Local Engine (Busy)"]
    end

    subgraph NodeC["Candidate 2: Idle Peer (nvpair-proxy)"]
        IngressC["handleClusterIngress<br/>localInFlight == 0"]
        EngineC["Local Engine (Idle)"]
    end

    Client --> Resolve
    Resolve -->|"1. Try Candidate 1 (X-NVPAIR-If-Idle: 1)"| IngressB
    IngressB -.->|"Immediate HTTP 429 (<2ms)"| Resolve
    Resolve -->|"2. Failover to Candidate 2"| IngressC
    IngressC --> EngineC
```

### 3.1 Per-Engine Priority via `NVPAIR_PRIORITY`

PAIR's existing engine settings editor ([`services/nvpair-ui-broker/ENGINE_SETTINGS.md`](file:///workspace/nvidia-pair-teqonix/services/nvpair-ui-broker/ENGINE_SETTINGS.md)) accepts leading `KEY=VALUE` environment assignments in `launchText` and persists them in `Runtime.LaunchEnv` per engine (`ollama`, `lmstudio`, `llamacpp`).

- **Configuration Syntax:** In **Engine settings**, prepend `NVPAIR_PRIORITY=<tier>` to the launch arguments:
  ```text
  NVPAIR_PRIORITY=1 --sleep-idle-seconds 300
  ```
- **Semantics:**
  - Parsed as an integer tier.
  - Lower values have higher priority (`NVPAIR_PRIORITY=1` beats `NVPAIR_PRIORITY=2`).
  - If omitted, invalid, or $\le 0$, defaults to `DefaultEnginePriority = 10`.
  - Because `LaunchEnv` is per-engine, a single node can prioritize `llamacpp` (`NVPAIR_PRIORITY=1`) differently from `ollama` (`NVPAIR_PRIORITY=3`).
- **Propagation via `/v1/models`:**
  - [`nvpair-engine-manager`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/models.go) already serves `ModelsResult` on `GET /v1/models` (`:14322`) to [`nvpair-node-scanner`](file:///workspace/nvidia-pair-teqonix/services/nvpair-node-scanner/daemon.go).
  - We add `PriorityByEngine map[string]int` (`json:"priorityByEngine,omitempty"`) to `ModelsResult` and `noderec.DirectoryNode`.
  - Whenever an engine's settings are applied in [`Executor.ConfigureLaunch`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/settings.go#L387-L444), calling `e.pokeLoaded()` triggers `engine:models-changed` so the local node and peers immediately pick up the new priority without waiting for the 15s background sweep.

---

## 4. Detailed Component Changes

### 4.1 `services/nvpair-engine-manager` — Extract & Publish `PriorityByEngine`

In [`services/nvpair-engine-manager/models.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/models.go#L42-L46):

1. Extend `ModelsResult`:
   ```go
   const DefaultEnginePriority = 10

   type ModelsResult struct {
       Models           []string            `json:"models"`
       ByEngine         map[string][]string `json:"modelsByEngine,omitempty"`
       LoadedByEngine   map[string][]string `json:"loadedByEngine,omitempty"`
       PriorityByEngine map[string]int      `json:"priorityByEngine,omitempty"`
   }
   ```
2. Add a helper `enginePriority(st *engineState) int` that reads `NVPAIR_PRIORITY` from `st.plat.Runtime.LaunchEnv` (falling back to `st.plat.Runtime.Env["NVPAIR_PRIORITY"]` and `DefaultEnginePriority = 10`).
3. Populate `res.PriorityByEngine[engineNames[i]] = prio` inside `ModelsResult(ctx)` for every running engine.
4. In [`services/nvpair-engine-manager/loadedwatch.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/loadedwatch.go#L87-L98) and [`settings.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-engine-manager/settings.go#L442), call `e.pokeLoaded()` at the end of `ConfigureLaunch` and include `PriorityByEngine` in `sweepLoaded` change detection so priority edits push immediately.

### 4.2 `services/shared/noderec` & `services/nvpair-node-scanner` — Relay `PriorityByEngine`

1. In [`services/shared/noderec/noderec.go`](file:///workspace/nvidia-pair-teqonix/services/shared/noderec/noderec.go#L483-L519), add `PriorityByEngine` and helper methods to `DirectoryNode`:
   ```go
   PriorityByEngine map[string]int `json:"priorityByEngine,omitempty"`
   ```
   ```go
   // EngineLoadedModels returns the models currently loaded in memory for engine.
   func (n DirectoryNode) EngineLoadedModels(engine string) []string {
       if n.LoadedByEngine != nil {
           return n.LoadedByEngine[engine]
       }
       return nil
   }

   // EnginePriority returns the configured priority tier for engine (default 10).
   func (n DirectoryNode) EnginePriority(engine string) int {
       if n.PriorityByEngine != nil {
           if p, ok := n.PriorityByEngine[engine]; ok && p > 0 {
               return p
           }
       }
       return 10
   }
   ```
2. In [`services/nvpair-node-scanner/directory.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-node-scanner/directory.go#L244-L263) and [`daemon.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-node-scanner/daemon.go#L107-L112), carry `priorityByEngine` alongside `modelsByEngine` and `loadedByEngine` in `applyModels` and `lastPriorityByEngine`.

### 4.3 `services/nvpair-job-scheduler` — Fix `Pending` vs. `GPUPressure` Sort Order

In [`services/nvpair-job-scheduler/schedule.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-job-scheduler/schedule.go#L111-L121), fix the sort comparator so active queue depth (`Pending`) is always the primary key and `GPUPressure` is only a tie-breaker among equally loaded nodes:

```go
	sort.Slice(ranks, func(i, j int) bool {
		if ranks[i].Pending != ranks[j].Pending {
			return ranks[i].Pending < ranks[j].Pending
		}
		if ranks[i].GPUPressure != ranks[j].GPUPressure {
			return ranks[i].GPUPressure < ranks[j].GPUPressure
		}
		return ranks[i].ID < ranks[j].ID
	})
```

This single change eliminates the bug where an idle Linux AMD node (`Pending = 0, GPUPressure = 1`) loses to a busy NVIDIA/macOS node (`Pending = 1, GPUPressure = 0`).

### 4.4 `services/nvpair-proxy` — Lexicographical Ranking & Fast-Busy Failover (`HTTP 429`)

#### A. Wire `LoadedModels` and `Priority` into `proxy.Node` and `candidate`
In [`services/nvpair-proxy/discovery.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/discovery.go) and [`services/nvpair-proxy/proxy.go`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L2522-L2551):
- Add `LoadedModels []string` and `Priority int` to `Node`.
- In `subscribedToNode`:
  ```go
  LoadedModels: append([]string(nil), n.EngineLoadedModels(p.Name)...),
  Priority:     n.EnginePriority(p.Name),
  ```
- Carry `warm bool`, `priority int`, and `isSelf bool` on `candidate` in `resolveCandidates`.

#### B. Lexicographical Ordering in `reserveCandidate`
Update [`Proxy.reserveCandidate`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L2107-L2165) to sort all eligible candidates (not just the single top candidate, so the entire failover slice is in optimal order) using the agreed 5-step lexicographical comparator:

```go
// candidateBetter reports whether candidate a should be tried before candidate b.
func candidateBetter(a, b candidate, loadA, loadB int, gpuA, gpuB int) bool {
	// 1. Lowest Active Load (Pending + LocalReservations): idle (0) always beats busy (>0)
	if loadA != loadB {
		return loadA < loadB
	}
	// 2. Warm Model Affinity: model already resident in VRAM beats cold disk load
	if a.warm != b.warm {
		return a.warm
	}
	// 3. Engine Priority Tier (NVPAIR_PRIORITY, lower number = higher priority)
	if a.priority != b.priority {
		return a.priority < b.priority
	}
	// 4. GPU Pressure band (0..3)
	if gpuA != gpuB {
		return gpuA < gpuB
	}
	// 5. Local loopback engine preferred over remote LAN hop, then stable UUID
	if a.isSelf != b.isSelf {
		return a.isSelf
	}
	return a.id < b.id
}
```

#### C. Fast-Busy Reject (`X-NVPAIR-If-Idle: 1`) on Proxy Ingress & Local Forward
To prevent a request from waiting up to 120 seconds behind a busy engine when another node is idle (e.g., during a cross-node dispatch race or an unobservably long generation):

1. Add `localInFlight atomic.Int32` to `facade` (or `Proxy` per-node/per-facade).
2. Increment `localInFlight` whenever an inference request is forwarded to `localBackendTarget()` (both via [`handleClusterIngress`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/ingress.go#L104-L125) for remote peers and via [`handleHTTP`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L1689) when `cand.isSelf` is true), and decrement via `defer` when the request completes.
3. Define header `const tryIdleHeader = "X-NVPAIR-If-Idle"`.
4. In `handleHTTP`, when dispatching an inference request to `cand` while there are still untried candidates remaining in `round` (`next < len(round)`), set `attemptReq.Header.Set(tryIdleHeader, "1")` (and strip `tryIdleHeader` before forwarding to the actual engine).
5. In `handleClusterIngress` (and local `cand.isSelf` dispatch), if `r.Header.Get(tryIdleHeader) == "1"` and `f.localInFlight.Load() > 0`:
   - Immediately return `HTTP 429 Too Many Requests` (`{"error":"local engine busy","code":"engine-busy"}`) without touching the engine.
   - The caller's existing [`shouldRetry`](file:///workspace/nvidia-pair-teqonix/services/nvpair-proxy/proxy.go#L1258-L1270) treats `429` as retryable and immediately advances to the next candidate in `<2ms`!
   - Do **not** count a fast `429` idle-probe bounce against `maxDispatchAttempts` (or allow one full pass across `len(round)` plus `maxDispatchAttempts`), and when `next == len(round)` (the last candidate in the round), omit `X-NVPAIR-If-Idle` so that if **all** capable nodes in the cluster are busy, the request queues normally on the best candidate instead of failing.

---

## 5. Concrete Behavior Walkthrough (Your Cluster Topology)

Suppose `qwen4:12b` is available on `llamacpp` across four nodes:
- `amd-ai-core-one` (`NVPAIR_PRIORITY=1`)
- `amd-ai-core-two` (`NVPAIR_PRIORITY=1`)
- `turnstone-worker-one` (`NVPAIR_PRIORITY=2`)
- `turnstone-worker-two` (`NVPAIR_PRIORITY=2`)

| Scenario | Previous PAIR Behavior | New Behavior with This Design |
| --- | --- | --- |
| **1. Cluster idle, model cold everywhere** | Picks whichever node has the alphabetically smallest `HostUUID` (could be `turnstone-worker-two`). | Routes to `amd-ai-core-one` or `amd-ai-core-two` (`NVPAIR_PRIORITY=1` beats `2`). |
| **2. Request 1 loaded model onto `amd-ai-core-one` and finished** | Next idle request still goes to lowest `HostUUID` (even if cold), potentially triggering a second cold load. | Routes to `amd-ai-core-one` because it is **Idle (`load=0`) AND Warm (`warm=true`)**. |
| **3. `amd-ai-core-one` is busy (`load=1`), `amd-ai-core-two` is idle (`load=0`)** | On Linux AMD (`gpuPressure=1`), if another node had `gpuPressure=0` and `pending=1`, it tied at `1` and routed to the busy node. | Routes immediately to idle `amd-ai-core-two` (`load=0` beats `load=1` unconditionally). |
| **4. Two nodes fire requests at the exact same millisecond to `amd-ai-core-one`** | Both requests enter `amd-ai-core-one`'s `llama-server`; the loser waits in the engine queue for up to 120s while `amd-ai-core-two` sits idle. | Winner increments `localInFlight=1` on `amd-ai-core-one`. Loser (carrying `X-NVPAIR-If-Idle: 1`) gets `HTTP 429` in `<2ms` and immediately fails over to idle `amd-ai-core-two`. |
| **5. Both Core nodes (`Priority=1`) are busy (`load=1`), `turnstone-worker-one` (`Priority=2`) is idle (`load=0`)** | Could queue behind busy node if telemetry or snapshot lagged. | Routes to idle `turnstone-worker-one` (`load=0` beats `load=1`), ensuring no request waits while any capable node is idle. |

---

## 6. Verification & Testing Plan

1. **Unit Tests (`services/nvpair-engine-manager`):**
   - Verify `NVPAIR_PRIORITY=1` in `LaunchEnv` populates `ModelsResult.PriorityByEngine["llamacpp"] = 1` and defaults to `10` when unset.
2. **Unit Tests (`services/nvpair-job-scheduler`):**
   - Verify `rankAt` orders `(Pending=0, GPUPressure=1)` ahead of `(Pending=1, GPUPressure=0)`.
3. **Unit Tests (`services/nvpair-proxy`):**
   - Verify `reserveCandidate` orders candidates by `ActiveLoad -> Warm -> Priority -> GPUPressure -> Self -> ID`.
   - Verify `handleClusterIngress` returns `HTTP 429` when `X-NVPAIR-If-Idle: 1` is set and `localInFlight > 0`, and that `handleHTTP` immediately fails over to the next idle candidate without waiting for `firstBodyTimeout`.
   - Verify that when all candidates are busy, the last candidate in the round omits `X-NVPAIR-If-Idle` and queues normally.
