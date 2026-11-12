#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 teqonix
# SPDX-License-Identifier: Apache-2.0
#
# apply_vision_fix.sh — enable image input for Qwen 3.8 Flash Next on
# amd-ai-core-two.lan by mounting mmproj-BF16.gguf into the live GUFO
# container and passing --mmproj to `gufo serve llm`.
#
# WHY THIS SCRIPT EXISTS
#   The live GUFO on that host is NOT started by container/compose.yaml — it
#   is the systemd *user* unit `gufo-cockpit-server.service` (podman run with
#   per-file shard mounts). The vision fix that landed on bookmark
#   `vision-fix-qwen` (ddfa3507) only touched compose.yaml + deploy_stack.sh,
#   so the live unit still launches without a vision projector:
#     - /props  -> modalities.vision=false
#     - image requests -> HTTP 400 "model does not support image input"
#       (originates in GUFO itself; shim :8081 and PAIR facade :8080 relay
#       it verbatim — the shim has NO modality logic and NO capability cache;
#       SHIM_STATE_PATH only holds deleted-model overlay ids, never props).
#
# WHAT IT DOES (idempotent)
#   1. Asserts mmproj-BF16.gguf exists on the host at $MMHOST_PATH.
#   2. Reads the *effective* ExecStart of the unit, injects
#         -v $MMHOST_PATH:$MMCTR_PATH:ro   (before the image reference)
#         --mmproj $MMCTR_PATH             (after the `llm` subcommand)
#      and writes it as a NEW drop-in `zz-vision-mmproj.conf` (ExecStart=
#      reset + full line). The original unit file and any existing drop-ins
#      are never modified — removal is rollback.
#
#      DROP-IN NAME / ORDERING (learned the hard way on 2026-11-12): the live
#      unit already carries a `override.conf` drop-in that does its own
#      `ExecStart=` reset + full redefinition (it is what actually launched
#      the engine). systemd loads drop-ins in byte-wise filename order, and
#      `override.conf` sorts AFTER a `20-`-prefixed name (digits < letters),
#      so a `20-vision-mmproj.conf` gets clobbered — the vision flags vanish
#      and /props stays vision=false even after a clean restart. The name
#      must sort LAST; `zz-` guarantees that over `override.conf` and any
#      `NN-`/`99-` numeric drop-ins.
#   3. daemon-reload + restarts the unit, waits for /health 200, then polls
#      /props until modalities.vision=true (or times out).
#   4. Restarts the masquerade shim (user unit!) for cleanliness. It is NOT
#      required — the shim proxies /props live with a 2s cache — but matches
#      the documented restart procedure. NOTE: the shim/GUFO units are
#      `systemctl --user` units; `sudo systemctl restart ...` will not find
#      them.
#   5. Runs verification/vision_probe.py against backend + shim (skipped with
#      --no-probe).
#
# MEMORY: mmproj adds ~0.9 GiB resident inside GUFO even for text-only
# requests (vision_prepared). Check `free -g` first if other big models
# share the box (halogen is inactive on this host; ~18 GiB avail at audit).
#
# usage: apply_vision_fix.sh [--host HOST] [--dry-run] [--no-probe] [--wait SECS]
# Exit: 0 ok | 1 failure | 2 usage

set -uo pipefail

HOST="${HOST:-amd-ai-core-two.lan}"
SSH_USER="${SSH_USER:-turnstone}"
UNIT="gufo-cockpit-server.service"
SHIM_UNIT="gufo-masquerade-shim.service"
DROPIN_NAME="zz-vision-mmproj.conf"
MMHOST_PATH="${MMHOST_PATH:-/home/turnstone/models/Qwen3.8-Flash-Next-GGUF-Gufo/vision/mmproj-BF16.gguf}"
MMCTR_PATH="${MMCTR_PATH:-/models/vision/mmproj-BF16.gguf}"
MODEL="${SERVED_MODEL_NAME:-Qwen3.8-Flash-Next-UD-Q4_K_XL}"
WAIT_SECS=900
DRY=0
PROBE=1
RSSH() { ssh -o ConnectTimeout=15 -o BatchMode=yes "$SSH_USER@$HOST" "$1"; }

log()  { printf '[vision-fix] %s\n' "$*"; }
err()  { printf '\033[31m[vision-fix] ERROR: %s\033[0m\n' "$*" >&2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --host)     HOST="$2"; shift 2 ;;
    --dry-run)  DRY=1; shift ;;
    --no-probe) PROBE=0; shift ;;
    --wait)     WAIT_SECS="$2"; shift 2 ;;
    -h|--help)  sed -n '2,12p' "$0"; exit 0 ;;
    *) err "unknown arg: $1"; exit 2 ;;
  esac
done

log "host=$HOST unit=$UNIT dropin=$DROPIN_NAME dry_run=$DRY"

# --- 1. preconditions -------------------------------------------------------
RSSH "test -f '$MMHOST_PATH' && stat -c '%s' '$MMHOST_PATH'" >/dev/null 2>&1 \
  || { err "mmproj missing on $HOST: $MMHOST_PATH"; exit 1; }
AVAIL=$(RSSH "free -g | awk 'NR==2{print \$7}'")
log "host MemAvailable: ${AVAIL} GiB (mmproj needs ~0.9 GiB resident + load headroom)"
[ "${AVAIL:-0}" -ge 8 ] || { err "only ${AVAIL} GiB available — refusing to restart GUFO"; exit 1; }

# --- 2. build the patched ExecStart as a new drop-in ------------------------
# The generator reads the effective unit text (`systemctl --user cat`),
# folds systemd backslash continuations, takes the LAST active ExecStart
# line, and injects the mount + flag with a tiny token parser.
GEN_DROPIN_PY=$(cat <<'PYEOF'
import re, sys

text = sys.stdin.read()
# Fold systemd line continuations first: the base unit is multi-line with
# trailing backslashes; only the drop-in form is flattened. Without this,
# re-applying after a rollback would capture a truncated ExecStart.
text = text.replace("\\\n", " ")
# All ExecStart lines in load order; the effective one is the last, and a
# bare "ExecStart=" (reset) before it means drop-ins replaced the base.
# NOTE: value class must NOT be \s — \s matches newlines, and with a bare
# reset line ("ExecStart=") above a blank-separated next line, findall can
# capture the line break and swallow the following "ExecStart=" as content.
starts = re.findall(r"(?m)^[ \t]*ExecStart[ \t]*=[ \t]*(.*)$", text)
starts = [s for s in starts if s.strip()]
if not starts:
    sys.exit("no ExecStart found in unit text")
eff = starts[-1].strip()

MMHOST, MMCTR = sys.argv[1], sys.argv[2]
tokens = eff.split()

if MMCTR in eff and "--mmproj" in eff:
    print("ALREADY-PATCHED")
    sys.exit(0)
if "gufo" not in " ".join(tokens):
    sys.exit("ExecStart does not look like the gufo podman launcher")

# Inject the bind mount before the image reference (the token that ends with
# the gufo toolbox image tag); everything before it is podman args.
img_idx = next((i for i, t in enumerate(tokens) if not t.startswith("-") and "gufo" in t and ":" in t), None)
if img_idx is None:
    sys.exit("could not locate container image token in ExecStart")
tokens.insert(img_idx, f"-v{MMHOST}:{MMCTR}:ro")

# Inject --mmproj right after the `llm` subcommand token (gufo serve [global] llm ...).
llm_idx = next((i for i, t in enumerate(tokens) if t == "llm"), None)
if llm_idx is None:
    sys.exit("no `llm` subcommand token in ExecStart")
tokens[llm_idx + 1 : llm_idx + 1] = ["--mmproj", MMCTR]

print(" ".join(tokens))
PYEOF
)

CUR_UNIT=$(RSSH "systemctl --user cat '$UNIT' --no-pager") || { err "cannot read unit on $HOST"; exit 1; }
RSSH "cat > /tmp/gen_vision_dropin.py" <<< "$GEN_DROPIN_PY"
NEW_EXEC=$(printf '%s' "$CUR_UNIT" | ssh -o BatchMode=yes "$SSH_USER@$HOST" "python3 /tmp/gen_vision_dropin.py '$MMHOST_PATH' '$MMCTR_PATH'") \
  || { err "ExecStart transform failed"; exit 1; }

if [ "$NEW_EXEC" = "ALREADY-PATCHED" ]; then
  log "ExecStart already has $MMCTR_PATH via --mmproj; skipping unit patch + restart"
  PATCHED=0
else
  PATCHED=1
  log "patched ExecStart:"
  printf '%s\n' "$NEW_EXEC" | fold -s -w 110 | sed 's/^/[vision-fix]   /'
  if [ "$DRY" = "1" ]; then
    log "dry run — stopping here"
    exit 0
  fi
  DROPIN_DIR="$HOME/.config/systemd/user/${UNIT}.d"
  RSSH "mkdir -p '$DROPIN_DIR' && cat > '$DROPIN_DIR/$DROPIN_NAME'" <<EOF
# Generated by ops/apply_vision_fix.sh on $(date -u +%FT%TZ) — enables image
# input by mounting the BF16 vision projector into the GUFO container.
# Delete this file + daemon-reload + restart to roll back.
[Service]
ExecStart=
ExecStart=$NEW_EXEC
EOF
  RSSH "systemctl --user daemon-reload"
  log "drop-in written: $DROPIN_DIR/$DROPIN_NAME"
fi

# --- 3. restart GUFO and wait for vision=true -------------------------------
if [ "$DRY" = "1" ]; then exit 0; fi
if [ "$PATCHED" = "1" ]; then
  log "restarting $UNIT (model load incl. mmproj can take minutes; budget ${WAIT_SECS}s)"
  RSSH "systemctl --user restart '$UNIT'" || { err "restart failed"; exit 1; }
fi

DEADLINE=$(( $(date +%s) + WAIT_SECS ))
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  V=$(RSSH "curl -s -m 5 http://127.0.0.1:18080/props | python3 -c 'import json,sys;print(json.load(sys.stdin).get(\"modalities\",{}).get(\"vision\"))' 2>/dev/null")
  case "$V" in
    True)  log "GUFO /props modalities.vision=true"; break ;;
    *)     log "waiting for vision=true (current: ${V:-no-props})"; sleep 15 ;;
  esac
done
[ "${V:-}" = "True" ] || { err "timed out waiting for modalities.vision=true"; exit 1; }

# --- 4. shim restart (user unit; NOT sudo) ----------------------------------
RSSH "systemctl --user is-active -q '$SHIM_UNIT'" && {
  log "restarting $SHIM_UNIT (optional — shim has no capability cache)"
  RSSH "systemctl --user restart '$SHIM_UNIT'"
  sleep 2
}

# --- 5. verification ---------------------------------------------------------
if [ "$PROBE" = "1" ]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  RSSH "cat > /tmp/vision_probe.py" < "$SCRIPT_DIR/../verification/vision_probe.py"
  log "probing backend(18080) + shim(8081) + PAIR facade(8080):"
  RSSH "python3 /tmp/vision_probe.py --model '$MODEL'" && log "VERIFIED: image input works end-to-end" \
    || { err "probe failed — see output above"; exit 1; }
fi
log "done."
