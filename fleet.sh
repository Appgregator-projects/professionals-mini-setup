#!/usr/bin/env bash
# Run one command on every mini PC at once, from a laptop that is in the tailnet.
#
#   ./fleet.sh list                  # show every mini PC (tag:node, name prof-pcmini-*) and whether it is online
#   ./fleet.sh update [ai|vm|all]    # rerun setup-mini.sh everywhere (keeps member + role, rebuilds only what changed)
#   ./fleet.sh run [ai|vm|all] '<cmd>'   # any command as root, e.g. './fleet.sh run ai "systemctl is-active llama-server"'
#   ./fleet.sh status [ai|vm|all]    # per PC: ctx asked by fleet-config.json vs ctx running, ok / deferred / rolled_back
#   ./fleet.sh sync [ai|vm|all]      # apply fleet-config.json now instead of waiting for the 15-min timer
#
# Connects as root through Tailscale SSH, 5 PCs at a time; a log per PC goes to ./fleet-logs/.
set -euo pipefail

TS=$(command -v tailscale || echo /Applications/Tailscale.app/Contents/MacOS/Tailscale)
[ -x "$TS" ] || { echo "tailscale CLI not found" >&2; exit 1; }
command -v jq >/dev/null || { echo "need jq (brew install jq)" >&2; exit 1; }
PAR=${PAR:-5}
SETUP='wget -qO- "https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/setup-mini.sh?v=$(date +%s)" | bash'

hosts() { # $1 = ai|vm|all, $2 = online only (1/0)
  "$TS" status --json | jq -r --arg r "$1" --argjson on "$2" '
    .Peer[] | select((.Tags // []) | index("tag:node"))
    | (.DNSName | split(".")[0]) as $n
    | select($n | startswith("prof-pcmini-"))
    | select($r == "all" or ($n | startswith("prof-pcmini-" + $r + "-")))
    | select($on == 0 or .Online)
    | "\($n)\t\(if .Online then "online" else "OFFLINE" end)\t\(.TailscaleIPs[0])"'
}

fanout() { # $1 = role, $2 = command
  local list; list=$(hosts "$1" 1 | cut -f1)
  [ -n "$list" ] || { echo "no online mini PCs for '$1'"; exit 0; }
  mkdir -p fleet-logs
  echo "$(wc -l <<<"$list" | tr -d ' ') PCs, $PAR at a time. Logs: ./fleet-logs/<name>.log"
  export CMD="$2"
  # Host goes in as $1, not via xargs -I: macOS xargs refuses -I commands over 255 bytes ("cannot be assembled, too long").
  xargs -P "$PAR" -n 1 sh -c '
    if ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "root@$1" "$CMD" > "fleet-logs/$1.log" 2>&1
    then echo "OK    $1"; else echo "FAIL  $1  (see fleet-logs/$1.log)"; fi' _ <<<"$list"
}

status() { # $1 = role. Reads /etc/nodeagent/config-status.json (written by node-config-sync) from every PC.
  local list dir; list=$(hosts "$1" 0)
  [ -n "$list" ] || { echo "no mini PCs for '$1'"; exit 0; }
  dir=fleet-logs/status; rm -rf "$dir"; mkdir -p "$dir"
  export DIR=$dir
  awk -F'\t' '$2 == "online" {print $1}' <<<"$list" | xargs -P "$PAR" -n 1 sh -c '
    ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new "root@$1" \
      "cat /etc/nodeagent/config-status.json 2>/dev/null || echo {}" > "$DIR/$1.json" 2>/dev/null \
      || echo "{\"state\":\"ssh-failed\"}" > "$DIR/$1.json"' _ || true
  { printf 'PC\tTARGET\tRUNNING\tSTATE\tLAST CHECK\tMESSAGE\n'
    while IFS=$'\t' read -r n on _; do
      if [ "$on" != online ]; then printf '%s\t-\t-\tOFFLINE\t-\t-\n' "$n"; continue; fi
      jq -r --arg n "$n" '[$n, (.target.ctxSize // "-"), (.applied.ctxSize // "-"),
        (.state // "no-sync (run: ./fleet.sh update)"), ((.checkedAt // "-") | sub("\\+.*$"; "")), (.message // "-")] | @tsv' \
        "$dir/$n.json" 2>/dev/null || printf '%s\t-\t-\tbad-status\t-\t-\n' "$n"
    done <<<"$list"; } | if command -v column >/dev/null; then column -t -s $'\t'; else cat; fi
}

case "${1:-list}" in
  list)   hosts all 0 ;;
  update) fanout "${2:-all}" "$SETUP" ;;
  run)    [ -n "${3:-}" ] || { echo "usage: $0 run ai|vm|all '<cmd>'" >&2; exit 1; }; fanout "$2" "$3" ;;
  status) status "${2:-all}" ;;
  sync)   fanout "${2:-all}" "systemctl start --no-block node-config-sync.service && echo started" ;;
  *)      sed -n 2,11p "$0"; exit 1 ;;
esac
