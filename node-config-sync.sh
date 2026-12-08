#!/usr/bin/env bash
# Pulls fleet-config.json from this repo and applies it to this mini PC. Installed by setup-mini.sh as
# /usr/local/sbin/node-config-sync and run by node-config-sync.timer at boot and every 15 min.
#
# Only data is pulled (a number), never a script: the repo is public, so nothing in it can run commands here.
# Today it applies one setting, ai.ctxSize (llama-server --ctx-size), and only on AI PCs:
#   - value must be in ALLOWED, else ignored (typo guard)
#   - waits while a job or a bench is running (never cuts a request)
#   - if llama-server does not come back healthy with the new value, it goes back to the last good one
#     and does not retry that value until the config changes (no restart loop every 15 min)
#   - a PC that hung or lost power mid-change counts that value as failed on the next run
# Every run writes /etc/nodeagent/config-status.json (no secrets): what the repo asks, what runs, ok or not.
# `./fleet.sh status` reads it on every PC; the node agent can send it with its heartbeat later.
#
# Manual run: sudo node-config-sync        Retry a value that failed: sudo FORCE=1 node-config-sync
set -uo pipefail

CONFIG_URL=${CONFIG_URL:-https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/fleet-config.json}
UNIT=${UNIT:-/etc/systemd/system/llama-server.service}
BENCH_DROP=${BENCH_DROP:-/run/systemd/system/llama-server.service.d/bench.conf}
DIR=${NODEAGENT_DIR:-/etc/nodeagent}
STATUS=$DIR/config-status.json
ENVF=$DIR/llm.env
IDENTITY=$DIR/identity.json
PORT=${LLAMA_PORT:-8001}
HEALTH_TRIES=${HEALTH_TRIES:-180}   # x 5 s = 15 min: loading ~24 GB takes 1-3 min, a bigger context a bit more
ALLOWED="8192 16384 32768 65536 131072"

[ "$(id -u)" = 0 ] || [ -n "${NODEAGENT_DIR:-}" ] || { echo "run with sudo" >&2; exit 1; }
exec 9>"${LOCK:-/run/node-config-sync.lock}"; flock -n 9 || { echo "already running"; exit 0; }

now() { date -Iseconds; }
PREV=$(cat "$STATUS" 2>/dev/null || true); jq -e . >/dev/null 2>&1 <<<"$PREV" || PREV='{}'
prev() { jq -r "$1 // empty" <<<"$PREV"; }
NODE=$(jq -r '.nodeId // empty' "$IDENTITY" 2>/dev/null || hostname)
ROLE=$(jq -r '.role // "ai"' "$IDENTITY" 2>/dev/null || echo ai)
VERSION=""; TARGET=""
current_ctx() { sed -n 's/.*--ctx-size \([0-9][0-9]*\).*/\1/p' "$UNIT" 2>/dev/null | head -1; }
num() { [[ "${1:-}" =~ ^[0-9]+$ ]] && echo "$1" || echo null; }

# write <state> <message> [applied] [appliedAt] [failedCtx]
write() {
  local applied=${3-$(current_ctx)} at=${4-$(prev .appliedAt)} failed=${5-$(prev .failedCtx)}
  install -d -m 700 "$DIR"
  jq -n --arg node "$NODE" --arg role "$ROLE" --arg src "$CONFIG_URL" --arg v "$VERSION" \
        --argjson target "$(num "$TARGET")" --argjson applied "$(num "$applied")" --argjson failed "$(num "$failed")" \
        --arg state "$1" --arg msg "$2" --arg checked "$(now)" --arg at "$at" '
    {schema:1, nodeId:$node, role:$role, configSource:$src, configVersion:($v|tonumber? // null),
     target:{ctxSize:$target}, applied:{ctxSize:$applied}, state:$state, message:$msg,
     checkedAt:$checked, appliedAt:(if $at == "" then null else $at end), failedCtx:$failed}' > "$STATUS.new" \
    && chmod 600 "$STATUS.new" && mv "$STATUS.new" "$STATUS"
  echo "$1: $2"
}

healthy() { curl -fs --max-time 3 "http://127.0.0.1:$PORT/health" 2>/dev/null | grep -q '"ok"'; }
set_ctx() { sed -i "s/--ctx-size [0-9][0-9]*/--ctx-size $1/" "$UNIT"; systemctl daemon-reload; systemctl restart llama-server; }
wait_healthy() { # ok only if healthy without systemd restarting it in between (an OOM crash loops otherwise)
  local r0; r0=$(systemctl show -p NRestarts --value llama-server 2>/dev/null || echo 0)
  for _ in $(seq 1 "$HEALTH_TRIES"); do
    healthy && return 0
    [ "$(systemctl show -p NRestarts --value llama-server 2>/dev/null || echo 0)" -gt "$r0" ] && return 1
    sleep 5
  done; return 1
}

# ---------- 1. a change that never finished (PC hung or lost power while loading the new value) ----------
if [ "$(prev .state)" = applying ] && [ -f "$UNIT" ]; then
  BAD=$(prev .target.ctxSize); GOOD=$(prev .applied.ctxSize); TARGET=$BAD; VERSION=$(prev .configVersion)
  if [ -n "$GOOD" ] && [ "$GOOD" != "$BAD" ]; then
    set_ctx "$GOOD"; wait_healthy || true
    printf 'LLAMA_CTX=%s\n' "$GOOD" > "$ENVF"
    PREV=$(jq --arg g "$GOOD" '.applied.ctxSize=($g|tonumber)' <<<"$PREV")
    write rolled_back "ctx $BAD did not finish loading (PC hung or restarted), back to $GOOD" "$GOOD" "$(now)" "$BAD"
    PREV=$(cat "$STATUS")
  fi
fi

# ---------- 2. read the config ----------
CFG=$(curl -fsS --max-time 20 "${CONFIG_URL}?v=$(date +%s)" 2>/dev/null) && jq -e . >/dev/null 2>&1 <<<"$CFG" \
  || { TARGET=$(prev .target.ctxSize); VERSION=$(prev .configVersion); write unreachable "could not read $CONFIG_URL, kept current settings"; exit 0; }
VERSION=$(jq -r '.version // empty' <<<"$CFG")
TARGET=$(jq -r '.ai.ctxSize // empty' <<<"$CFG")

if [ "$ROLE" != ai ]; then TARGET=""; write ok "role $ROLE: nothing to apply" null "" null; exit 0; fi
[ -f "$UNIT" ] || { write error "no llama-server.service: run setup-mini.sh first" null; exit 0; }
CUR=$(current_ctx)
[[ " $ALLOWED " == *" $TARGET "* ]] || { write error "ctxSize '$TARGET' not allowed ($ALLOWED), kept $CUR"; exit 0; }

if [ "$TARGET" = "$CUR" ]; then
  [ "$(prev .applied.ctxSize)" = "$CUR" ] && [ "$(prev .state)" = ok ] && AT=$(prev .appliedAt) || AT=$(now)
  write ok "ctx $CUR" "$CUR" "$AT" "$( [ "$(prev .failedCtx)" = "$CUR" ] || prev .failedCtx )"; exit 0
fi
if [ "$TARGET" = "$(prev .failedCtx)" ] && [ "${FORCE:-0}" != 1 ]; then
  write rolled_back "ctx $TARGET failed here before, staying on $CUR (FORCE=1 node-config-sync to retry)"; exit 0
fi
if [ -e "$BENCH_DROP" ]; then write deferred "bench running, will apply ctx $TARGET after it"; exit 0; fi
if curl -fs --max-time 5 "http://127.0.0.1:$PORT/slots" 2>/dev/null | jq -e 'any(.[]; .is_processing == true)' >/dev/null 2>&1; then
  write deferred "a job is running, will apply ctx $TARGET when idle"; exit 0
fi

# ---------- 3. apply, roll back if it does not come up ----------
write applying "switching ctx $CUR -> $TARGET" "$CUR"
set_ctx "$TARGET"
if wait_healthy; then
  printf 'LLAMA_CTX=%s\n' "$TARGET" > "$ENVF"
  write ok "ctx $TARGET (was $CUR)" "$TARGET" "$(now)" null
else
  LOG=$(journalctl -u llama-server -n 3 --no-pager -o cat 2>/dev/null | tail -1 | cut -c1-160)
  set_ctx "$CUR"; wait_healthy || true
  write rolled_back "ctx $TARGET did not start (likely RAM), back to $CUR. ${LOG}" "$CUR" "$(prev .appliedAt)" "$TARGET"
fi
