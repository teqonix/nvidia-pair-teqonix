# Vision Fix Implementation Plan — Qwen 3.8 Flash Next on `amd-ai-core-two.lan`

Bookmark: `vision-shim-fix` · Authored: 2026-11-12 · Status: **ready for coordinator deployment**

> [!IMPORTANT]
> **This fix must be applied by an agent/actor that is NOT running through the
> shim itself.** The Turnstone worker on this node routes through the affected
> stack (PAIR facade :8080 → shim :8081 → GUFO :18080); restarting
> `gufo-cockpit-server.service` tears down the model the acting agent may be
> serving. The scripts here are designed to run from any other host (e.g.
> worker-one, or a plain SSH session) against `amd-ai-core-two.lan`.

## 1. Symptom

`Error code: 400 - {'error': {'message': 'model does not support image input',
'type': 'invalid_request_error', 'code': 'invalid_messages'}}` on the shim
endpoint (`:8081`) — identical from the PAIR facade (`:8080`) and from GUFO
directly (`:18080`).

## 2. Diagnosis (per task list)

### 2.1 Capability comparison — shim is NOT the bottleneck

| Surface | `/props` `modalities` | Image request |
|---|---|---|
| GUFO backend `127.0.0.1:18080` | `{"vision": false, ...}` | 400 `invalid_messages`, **0.01 s** |
| Shim `127.0.0.1:8081` | `{"vision": false, ...}` (byte-identical + `role`/`masquerade`) | 400, relayed |

The task premise — "backend says `vision: true`" — does not hold: the backend
itself reports `vision: false`. The 400 originates inside GUFO (proven by
direct `:18080` call in ~10 ms; see also `misc_tasks/vision_debug` 2026-11-11).

### 2.2 Shim code audit — no modality logic, no capability cache

`/usr/local/lib/gufo-masquerade/gufo_masquerade_shim.py`:

* `GET /props` (gap G1) fetches GUFO `/props` **live** (2 s TTL cache) and is
  strictly additive — only `role: "router"` and `masquerade: {...}` are added;
  `modalities` passes through untouched.
* No request-body filtering anywhere: `/v1/*` is a byte-transparent streaming
  relay (`_relay`); there is no image/vision branch (grep: zero hits for
  `vision|image|mmproj|modalit*` outside docstrings).
* `SHIM_STATE_PATH=/var/lib/gufo-masquerade/state.json` persists **only**
  `{"deleted": [...], "saved_at": ...}` — PAIR-deleted model ids. It never
  caches `/props` or capabilities. (The dir is currently empty: nothing has
  ever been deleted.)
* Therefore **no shim refresh** can change vision behaviour. Restarting the
  shim alone is a no-op for this bug.

### 2.3 Actual root cause — live GUFO unit never got the vision fix

`gufo serve llm --help` on the box confirms support:
`--mmproj <PATH>  Qwen BF16 vision sidecar (auto-discovered beside model)`.

The projector exists on the host
(`/home/turnstone/models/Qwen3.8-Flash-Next-GGUF-Gufo/vision/mmproj-BF16.gguf`)
but the **live** GUFO is launched by the systemd *user* unit
`gufo-cockpit-server.service` (podman run with four per-file shard mounts +
`MTP → /models/speculation`). That cmdline has **no `--mmproj`**, and the
container's `/models` contains only `target/` + `speculation/`, so
auto-discovery "beside model" cannot find the sidecar either.

Why it stayed broken: commit `ddfa3507` ("Enable vision for Qwen 3.8 Flash
Next: mount model dir and add --mmproj", bookmark `vision-fix-qwen`) patched
`container/compose.yaml` and `ops/deploy_stack.sh` — **neither of which is the
artifact that runs on this host** (see `SHIM_DOCS.md`: the cockpit unit is the
GUFO launch artefact of record). The compose-based fix is necessary for
compose deployments but was never translated to the unit.

## 3. The fix

Patch the *unit*, additively and reversibly, via a new drop-in
`~/.config/systemd/user/gufo-cockpit-server.service.d/20-vision-mmproj.conf`:

1. `-v …/vision/mmproj-BF16.gguf:/models/vision/mmproj-BF16.gguf:ro` injected
   before the image reference.
2. `--mmproj /models/vision/mmproj-BF16.gguf` injected after the `llm`
   subcommand.
3. `systemctl --user restart gufo-cockpit-server` (model reload; allow many
   minutes). Poll `/props` until `modalities.vision == true`.
4. `systemctl --user restart gufo-masquerade-shim` — optional hygiene; the
   shim re-probes `/props` with a 2 s TTL, so it picks the change up on its
   own.
5. Verify end-to-end with `verification/vision_probe.py` (backend + shim +
   PAIR facade).

`ops/apply_vision_fix.sh` does all of this: idempotent (`ALREADY-PATCHED`
short-circuit), non-destructive (original unit and existing `override.conf`
untouched — the new drop-in wins by lexical order and its removal is
rollback), guarded (refuses when `MemAvailable < 8 GiB`; mmproj costs
~0.9 GiB resident even for text traffic — GUFO `vision_prepared`).

> [!WARNING]
> The units are **user** units. The task's suggested
> `sudo systemctl restart gufo-masquerade-shim.service` will fail with
> "Unit … not found" — use `systemctl --user restart …` as `turnstone`
> (or `loginctl enable-linger` context). Do **not** add a system-level
> service duplicating them.

## 4. Runbook for the coordinator

From any host with SSH `turnstone@amd-ai-core-two.lan` (repo path is the
shared SMB mount, identical on the workers):

```bash
cd /workspace/nvidia-pair-teqonix/gufo_pair_adoption   # bookmark: vision-shim-fix

# 1. Inspect what would change (no writes):
bash ops/apply_vision_fix.sh --dry-run

# 2. Apply (expect: drop-in written, GUFO restart, vision=true, then
#    [PASS] lines from the probe on :18080 and :8081):
bash ops/apply_vision_fix.sh

# 3. Independent re-verification at any later time:
ssh turnstone@amd-ai-core-two.lan 'python3 /tmp/vision_probe.py' \
  || scp verification/vision_probe.py turnstone@amd-ai-core-two.lan:/tmp/ \
  && ssh turnstone@amd-ai-core-two.lan 'python3 /tmp/vision_probe.py'

# Rollback (text-only state, pre-fix behaviour):
bash ops/rollback_vision_fix.sh
```

Expected post-fix evidence:

```
[vision-fix] GUFO /props modalities.vision=true
[PASS] http://127.0.0.1:18080  HTTP 200 ... answer='red' (or description)
[PASS] http://127.0.0.1:8081   HTTP 200 ...
```

PAIR-side note: PAIR (`nvpair-proxy`) is modality pass-through and needs no
change; its clients will see `architecture.input_modalities` update from the
shim's live `/models` proxy on the next inventory poll.

## 5. Residual risks / follow-ups (not blocking)

* **Live shim is the monolith** (`/usr/local/lib/gufo-masquerade/
  gufo_masquerade_shim.py`, 979 lines) while the repo is now the
  `gufo_masquerade` package (bookmark `gufo-shim-update`). Deploying the
  package is an *independent* change — do not couple it to this fix.
* **Repo drift:** the compose-side vision fix (`ddfa3507`) lives on
  `vision-fix-qwen`, not `main`. Merge `vision-fix-qwen` + `vision-shim-fix`
  into `main` so compose and unit paths both carry vision.
* **Context width:** the unit runs `--context 165000`, well above the
  qualified capacity 133121 and the `deploy_stack.sh` guard of 32768, and
  `apply_vision_fix.sh` preserves it. If vision requests OOM at load, lower
  `--context` via the drop-in before raising memory expectations.
* **First image request latency:** projector warm-up lands on the first
  vision call through a 1-slot engine; the PAIR facade's 120 s first-content
  cap (see Gemma 502 findings) is likely sufficient but worth one timed test.

## 6. Files in this change

| File | Role |
|---|---|
| `ops/apply_vision_fix.sh` | Idempotent fix application + verification (new) |
| `ops/rollback_vision_fix.sh` | Drop-in removal + restart + health wait (new) |
| `verification/vision_probe.py` | Stdlib end-to-end image probe for all 3 surfaces (new) |
| `VISION_FIX_PLAN.md` | This document (new) |
