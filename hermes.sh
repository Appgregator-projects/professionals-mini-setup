#!/usr/bin/env bash
# Tailscale + Hermes Agent on one Ubuntu mini PC, signed in with ChatGPT or Claude (OAuth), plus `mini-status`
# to monitor it from home. Safe to run again. Installs no local model.
#
#   wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/hermes.sh | sudo bash
#
# Env (all optional, after sudo):
#   NAME          name in Tailscale. Default hermes-<hostname>; a PC already in Tailscale keeps its name unless NAME is given.
#                 Do not use prof-pcmini-*: fleet.sh would treat it as a fleet PC.
#   TS_AUTHKEY    Tailscale auth key. Not given: asked hidden; Enter = login link + QR.
#   HERMES_USER   Linux user that runs Hermes, default the user who called sudo. Never root.
#   SKIP_LOGIN=1  do not open the ChatGPT/Claude login now (later: hermes model).
set -euo pipefail

G="\e[32m"; Y="\e[33m"; R="\e[31m"; B="\e[1m"; N="\e[0m"
step() { echo -e "\n${B}${G}==> $*${N}"; }
warn() { echo -e "${Y}!  $*${N}"; }
die()  { echo -e "${R}x  $*${N}" >&2; exit 1; }
has_tty() { { : </dev/tty; } 2>/dev/null; }

wait_apt() {
  local n=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
    [ $((n % 6)) = 0 ] && echo "   waiting for Ubuntu's automatic updates to finish (apt lock)..."
    n=$((n + 1)); sleep 10
  done
}

# Run a command as the Hermes user, with that user's home and systemd session.
as_user() {
  (cd "$UHOME" && sudo -u "$HUSER" -H env "PATH=$UHOME/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    "XDG_RUNTIME_DIR=/run/user/$HUID" "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$HUID/bus" "$@")
}

install_status() {
  cat > /usr/local/bin/mini-status <<'EOF'
#!/usr/bin/env bash
# Health of this mini PC. `mini-status` = once, `mini-status -w` = refresh every 5 s. Run it as the Hermes user.
if [ "${1:-}" = -w ]; then exec watch -t -n 5 /usr/local/bin/mini-status; fi
export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
temp=$(cat /sys/class/hwmon/hwmon*/temp1_input /sys/class/thermal/thermal_zone*/temp 2>/dev/null | sort -n | tail -1)
cfg=$HOME/.hermes/config.yaml
field() { awk -v k="$1:" '/^[^ #]/ {m = ($1 == "model:")} m && $1 == k {gsub(/["\047]/, "", $2); print $2; exit}' "$cfg" 2>/dev/null; }
provider=$(field provider); model=$(field default)
echo "PC         $(hostname)   $(date '+%F %T')   $(uptime -p)"
echo "CPU        load $(cut -d' ' -f1-3 /proc/loadavg) of $(nproc) threads   ${temp:+hottest sensor $((temp / 1000)) C}"
free -h | awk '/^Mem/ {print "RAM        " $3 " used, " $7 " available of " $2}'
df -h --output=used,avail,pcent / | awk 'NR==2 {print "Disk       " $1 " used, " $2 " free (" $3 ")"}'
echo "Tailscale  $(systemctl is-active tailscaled)   $(tailscale ip -4 2>/dev/null | head -1)"
echo "Hermes     gateway $(systemctl --user is-active hermes-gateway 2>/dev/null || true)"
echo "AI         ${provider:-not signed in (run: hermes model)}${model:+ / $model}"
EOF
  chmod 755 /usr/local/bin/mini-status
}

main() {
  [ "$(id -u)" = 0 ] || die "run with sudo"
  [ -d /run/systemd/system ] || die "needs Ubuntu with systemd"
  HUSER=${HERMES_USER:-${SUDO_USER:-}}
  if [ -z "$HUSER" ] || [ "$HUSER" = root ]; then HUSER=$(getent passwd 1000 | cut -d: -f1 || true); fi
  [ -n "$HUSER" ] && id "$HUSER" >/dev/null 2>&1 || die "no normal user found: run again with HERMES_USER=<user>"
  HUID=$(id -u "$HUSER"); UHOME=$(getent passwd "$HUSER" | cut -d: -f6)
  [ "$HUID" != 0 ] || die "Hermes must not run as root: use HERMES_USER=<user>"
  export DEBIAN_FRONTEND=noninteractive
  local apt="apt-get -o DPkg::Lock::Timeout=600" name ts_ip installer hermes

  step "1/4 Basics (Hermes runs as '${HUSER}')"
  wait_apt
  $apt update -q >/dev/null
  $apt install -y -q curl git jq tar ca-certificates procps psmisc libatomic1 build-essential >/dev/null
  # A PC that goes to sleep cannot be monitored.
  systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target >/dev/null 2>&1
  install_status

  step "2/4 Tailscale"
  name=${NAME:-hermes-$(hostname -s)}
  name=$(tr '[:upper:]' '[:lower:]' <<<"$name" | sed 's/[^a-z0-9-]/-/g; s/--*/-/g; s/^-//' | cut -c1-63 | sed 's/-$//')
  wait_apt
  command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
  systemctl enable --now tailscaled >/dev/null 2>&1
  if tailscale status >/dev/null 2>&1; then
    echo "already signed in"
    [ -z "${NAME:-}" ] || tailscale set --hostname="$name"
    tailscale set --ssh || warn "Tailscale SSH not changed (are you connected through Tailscale right now?)"
  else
    if [ -z "${TS_AUTHKEY:-}" ] && has_tty; then
      read -rsp "Tailscale auth key (tskey-auth-..., Enter = login with QR instead): " TS_AUTHKEY </dev/tty || true
      echo
    fi
    if [ -n "${TS_AUTHKEY:-}" ]; then tailscale up --authkey="$TS_AUTHKEY" --hostname="$name" --ssh
    else tailscale up --hostname="$name" --ssh --qr; fi
  fi
  ts_ip=$(tailscale ip -4 | head -1)

  step "3/4 Hermes Agent"
  hermes=$UHOME/.local/bin/hermes
  loginctl enable-linger "$HUSER"            # its services start at boot, without anyone logging in
  systemctl start "user@${HUID}.service"
  if [ -x "$hermes" ]; then echo "already installed (update: hermes update)"
  else
    installer=$(mktemp); curl -fsSL https://hermesagent.com/install.sh -o "$installer"; chmod 644 "$installer"
    as_user bash "$installer" --non-interactive </dev/null
    rm -f "$installer"
    [ -x "$hermes" ] || die "Hermes did not install: see ${UHOME}/.hermes/logs/install.log"
  fi

  step "4/4 Sign in: ChatGPT or Claude"
  if [ "${SKIP_LOGIN:-0}" = 1 ] || ! has_tty; then warn "skipped. Later, as ${HUSER}: hermes model"
  else
    cat <<'EOF'
In the menu pick ONE, then a model:
  ChatGPT : "ChatGPT or Codex Subscription". Shows a link + code: open it on your phone or laptop.
  Claude  : "Anthropic" -> OAuth. Shows a link: open it on your phone or laptop, paste the code back here.
            Needs Claude Max WITH extra usage credits (Hermes docs); Pro does not work. Otherwise use an API key.
EOF
    as_user "$hermes" model </dev/tty || warn "not finished. Later, as ${HUSER}: hermes model"
  fi
  # After the login, so the background service starts with the chosen model.
  as_user "$hermes" gateway install --start-now --start-on-login </dev/null || warn "background service failed. As ${HUSER}: hermes gateway install"
  as_user "$hermes" gateway restart </dev/null >/dev/null 2>&1 || true

  echo; as_user mini-status
  echo -e "
${B}From home (laptop in the same Tailscale account):${N}
  Live monitor : ssh -t ${HUSER}@${ts_ip} mini-status -w
  Chat         : ssh -t ${HUSER}@${ts_ip} '~/.local/bin/hermes'
  Change login : ssh -t ${HUSER}@${ts_ip} '~/.local/bin/hermes model'
  Desktop app  : Hermes Desktop -> Settings -> Machines -> SSH -> ${HUSER}@${ts_ip}
"
  if [ "$(tailscale status --json | jq '(.Self.Tags // []) | length')" = 0 ]; then
    warn "Tailscale login on this PC expires (180 days by default). Admin console -> Machines -> this PC -> ... -> Disable key expiry"
  fi
}

main "$@"
