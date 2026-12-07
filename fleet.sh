#!/usr/bin/env bash
# Run one command on every mini PC at once, from a laptop that is in the tailnet.
#
#   ./fleet.sh list                  # show every mini PC (tag:node, name prof-pcmini-*) and whether it is online
#   ./fleet.sh update [ai|vm|all]    # rerun setup-mini.sh everywhere (keeps member + role, rebuilds only what changed)
#   ./fleet.sh run [ai|vm|all] '<cmd>'   # any command as root, e.g. './fleet.sh run ai "systemctl is-active llama-server"'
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
  xargs -P "$PAR" -I{} sh -c '
    if ssh -o BatchMode=yes -o ConnectTimeout=15 -o StrictHostKeyChecking=accept-new root@{} "$CMD" > fleet-logs/{}.log 2>&1
    then echo "OK    {}"; else echo "FAIL  {}  (see fleet-logs/{}.log)"; fi' <<<"$list"
}

case "${1:-list}" in
  list)   hosts all 0 ;;
  update) fanout "${2:-all}" "$SETUP" ;;
  run)    [ -n "${3:-}" ] || { echo "usage: $0 run ai|vm|all '<cmd>'" >&2; exit 1; }; fanout "$2" "$3" ;;
  *)      sed -n 2,9p "$0"; exit 1 ;;
esac
