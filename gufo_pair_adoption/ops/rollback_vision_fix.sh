#!/usr/bin/env bash
# SPDX-FileCopyrightText: Copyright (c) 2026 teqonix
# SPDX-License-Identifier: Apache-2.0
#
# rollback_vision_fix.sh — remove the mmproj drop-in from the live GUFO unit
# and restart, returning amd-ai-core-two.lan to text-only serving.
#
# usage: rollback_vision_fix.sh [--host HOST] [--no-probe]
# Exit: 0 ok (text-only restored) | 1 failure | 2 usage

set -uo pipefail

HOST="${HOST:-amd-ai-core-two.lan}"
SSH_USER="${SSH_USER:-turnstone}"
UNIT="gufo-cockpit-server.service"
SHIM_UNIT="gufo-masquerade-shim.service"
# Both names are cleaned up: `20-vision-mmproj.conf` was the first attempt
# and is shadowed by the unit's own `override.conf` drop-in (loads after it);
# `zz-vision-mmproj.conf` is the working name (see apply_vision_fix.sh).
DROPIN_NAMES=("zz-vision-mmproj.conf" "20-vision-mmproj.conf")
WAIT_SECS="${WAIT_SECS:-900}"
RSSH() { ssh -o ConnectTimeout=15 -o BatchMode=yes "$SSH_USER@$HOST" "$1"; }

log() { printf '[vision-rollback] %s\n' "$*"; }
err() { printf '\033[31m[vision-rollback] ERROR: %s\033[0m\n' "$*" >&2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST="$2"; shift 2 ;;
    -h|--help) sed -n '2,10p' "$0"; exit 0 ;;
    *) err "unknown arg: $1"; exit 2 ;;
  esac
done

FOUND=0
for DROPIN_NAME in "${DROPIN_NAMES[@]}"; do
  DROPIN="$HOME/.config/systemd/user/${UNIT}.d/$DROPIN_NAME"
  if RSSH "test -f '$DROPIN'"; then
    RSSH "mv '$DROPIN' '${DROPIN}.disabled.$(date +%s)'" || { err "could not disable drop-in"; exit 1; }
    log "disabled $DROPIN"; FOUND=1
  fi
done
[ "$FOUND" = "1" ] || log "no vision drop-in present — unit already unpatched"

RSSH "systemctl --user daemon-reload && systemctl --user restart '$UNIT'" || { err "restart failed"; exit 1; }

DEADLINE=$(( $(date +%s) + WAIT_SECS ))
until [ "$(RSSH "curl -s -m 5 http://127.0.0.1:18080/health -o /dev/null -w '%{http_code}' 2>/dev/null")" = "200" ]; do
  [ "$(date +%s)" -lt "$DEADLINE" ] || { err "GUFO did not come back within ${WAIT_SECS}s"; exit 1; }
  log "waiting for GUFO /health ..."; sleep 15
done
RSSH "systemctl --user is-active -q '$SHIM_UNIT'" && RSSH "systemctl --user restart '$SHIM_UNIT'"
log "GUFO healthy; text-only state restored (expect /props vision=false, image -> 400)."
