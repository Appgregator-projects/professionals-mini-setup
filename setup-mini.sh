#!/usr/bin/env bash
# Mini server phase 1 (Ryzen 7 32 GB): serial-number identity + Tailscale + Ollama/Qwen4 + Redis check.
# Idempotent: run it again any time.
#
# Run on the mini PC itself (as the login user):
#   sudo bash image/mini/setup-mini.sh
# or from a Mac that reaches it (Tailscale or LAN), no repo needed on the mini PC:
#   ssh user@<host> "sudo TS_AUTHKEY=... REDIS_URL=... bash -s" < image/mini/setup-mini.sh
#
# Env (all optional):
#   TS_AUTHKEY   reusable, pre-approved, tag:node auth key (from the vault). Not given: asked on the terminal
#                (hidden, never in shell history); Enter there = login link + QR instead.
#   REDIS_URL    shared Redis (from the vault). Only tested and stored root-only for phase 2; never printed.
#   MEMBER       who this PC belongs to (e.g. rifqy). Not given: asked on the terminal.
#                Tailscale name = prof-pcmini-<member>-<serial> so people see the owner; hostname and nodeId stay the serial
#                (the queue uses the nodeId, so a PC changing hands only needs a Tailscale relabel).
#   MODEL        Ollama tag, default the Unsloth Qwen4 GGUF that fits 32 GB.
#   SKIP_MODEL=1 skip the ~20 GB download.
set -euo pipefail

MODEL=${MODEL:-hf.co/unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M}
G="\e[32m"; Y="\e[33m"; R="\e[31m"; B="\e[1m"; N="\e[0m"
step() { echo -e "\n${B}${G}==> $*${N}"; }
warn() { echo -e "${Y}!  $*${N}"; }
die()  { echo -e "${R}x  $*${N}" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run with sudo"
export DEBIAN_FRONTEND=noninteractive
APT="apt-get -o DPkg::Lock::Timeout=600"
# A fresh Ubuntu runs unattended-upgrades for 5-15 min and holds the apt lock. Pause it for this setup:
# a stop finishes the package in hand and quits cleanly; the daily apt timer runs the rest later.
# The actual upgrade run is apt-daily-upgrade.service -> /usr/bin/unattended-upgrade; SIGTERM makes it stop
# after the package in hand. The timers start it again on schedule.
if pgrep -f '/usr/bin/unattended-upgrade$|/usr/bin/unattended-upgrade ' >/dev/null 2>&1 || systemctl is-active --quiet apt-daily-upgrade.service apt-daily.service 2>/dev/null; then
  echo "Pausing Ubuntu's automatic updates for this setup (they resume on their own later)..."
  systemctl stop apt-daily-upgrade.service apt-daily.service 2>/dev/null || true
  pkill -TERM -f '/usr/bin/unattended-upgrade( |$)' 2>/dev/null || true
fi
# The Tailscale/Ollama installers call apt without a lock timeout: wait until nothing holds it.
wait_apt() {
  local n=0
  while fuser /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >/dev/null 2>&1; do
    [ $((n % 6)) = 0 ] && echo "   waiting for Ubuntu's automatic updates to finish (apt lock)..."
    n=$((n + 1)); sleep 10
  done
}

# ---------- 1. identity: serial number ----------
step "1/5 Serial number → hostname"
dmi() { tr -d '\0' < "/sys/class/dmi/id/$1" 2>/dev/null | xargs || true; }
clean() { tr '[:upper:]' '[:lower:]' <<<"$1" | tr -c 'a-z0-9-\n' '-' | sed 's/--*/-/g; s/^-//; s/-$//' | cut -c1-63; }
# Cheap boards ship placeholder serials; those must never become a node name (two PCs would collide).
bogus() { [[ -z "$1" || ${#1} -lt 5 || "$1" =~ ^(default|to-be-filled|none|not-applicable|system-serial|0123456789|123456789|00000000|ffffffff) ]]; }
PRODUCT_SERIAL=$(dmi product_serial); BOARD_SERIAL=$(dmi board_serial); UUID=$(dmi product_uuid)
SERIAL=""; SOURCE=""
for pair in "product_serial:$PRODUCT_SERIAL" "board_serial:$BOARD_SERIAL"; do
  c=$(clean "${pair#*:}")
  if ! bogus "$c"; then SERIAL=$c; SOURCE=${pair%%:*}; break; fi
done
if [ -z "$SERIAL" ]; then
  [ -n "$UUID" ] || die "no serial and no product_uuid: set the name by hand"
  SERIAL="mini-$(clean "$UUID" | tr -d '-' | cut -c1-12)"; SOURCE=product_uuid
  warn "no real serial on this board, using $SERIAL (from product_uuid). Write it on a sticker on the PC."
fi
echo -e "Serial: ${B}${SERIAL}${N} (from ${SOURCE})"
# Member: kept from the last run unless MEMBER is given; asked when unknown.
OLD_MEMBER=$(jq -r '.member // empty' /etc/nodeagent/identity.json 2>/dev/null || true)
MEMBER=${MEMBER:-$OLD_MEMBER}
if [ -z "$MEMBER" ] && [ -r /dev/tty ]; then
  read -rp "Nama member pemilik PC ini (contoh: rifqy): " MEMBER < /dev/tty || true
fi
MEMBER=$(clean "${MEMBER:-}" | cut -c1-20 | sed 's/-$//')  # short enough that the serial is never cut from the 63-char name
[ -n "$MEMBER" ] && echo -e "Member: ${B}${MEMBER}${N}" || warn "no member name: set it later with MEMBER=<name> and run again"
hostnamectl set-hostname "$SERIAL"
if grep -q '^127\.0\.1\.1' /etc/hosts; then sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t${SERIAL}/" /etc/hosts
else printf '127.0.1.1\t%s\n' "$SERIAL" >> /etc/hosts; fi

RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
CPU=$(lscpu | awk -F: '/Model name/ {gsub(/^ +/,"",$2); print $2; exit}')
install -d -m 700 /etc/nodeagent
wait_apt
dpkg --configure -a >/dev/null 2>&1 || true   # a stopped upgrade can leave a package half configured
$APT update -q >/dev/null
$APT install -y -q curl jq ca-certificates redis-tools >/dev/null
jq -n --arg s "$SERIAL" --arg mem "$MEMBER" --arg src "$SOURCE" --arg ps "$PRODUCT_SERIAL" --arg bs "$BOARD_SERIAL" --arg u "$UUID" \
      --arg v "$(dmi sys_vendor)" --arg p "$(dmi product_name)" --arg cpu "$CPU" --argjson ram "$RAM_GB" --arg at "$(date -Iseconds)" \
  '{nodeId:$s, serial:$s, member:$mem, serialSource:$src, productSerial:$ps, boardSerial:$bs, hardwareId:$u, vendor:$v, product:$p, cpu:$cpu, ramGb:$ram, setupAt:$at}' \
  > /etc/nodeagent/identity.json
chmod 600 /etc/nodeagent/identity.json

# ---------- 2. Tailscale, named prof-pcmini-<member>-<serial> ----------
TS_PREFIX=prof-pcmini
TS_WANT=$(clean "${TS_PREFIX}-${MEMBER:+${MEMBER}-}${SERIAL}")
step "2/5 Tailscale (name: ${TS_WANT})"
wait_apt
command -v tailscale >/dev/null || curl -fsSL https://tailscale.com/install.sh | sh
systemctl enable --now tailscaled >/dev/null
# Ask for the key on the terminal (hidden) instead of the command line, so it never lands in shell history.
if [ -z "${TS_AUTHKEY:-}" ] && ! tailscale status >/dev/null 2>&1 && [ -r /dev/tty ]; then
  read -rsp "Tailscale auth key (tskey-auth-..., Enter = login with QR instead): " TS_AUTHKEY < /dev/tty || true
  echo
fi
if tailscale status >/dev/null 2>&1; then
  tailscale set --hostname="$TS_WANT" --ssh   # already logged in: just rename
elif [ -n "${TS_AUTHKEY:-}" ]; then
  tailscale up --authkey="$TS_AUTHKEY" --hostname="$TS_WANT" --ssh --advertise-tags=tag:node
else
  # QR login: the tag is requested too, so the device lands as tag:node (no key expiry) as long as the
  # person who logs in owns tag:node in the policy (tagOwners: admins, Faizal, Rifqy).
  echo "Open the link (or scan the QR) and log in with the Professionals Tailscale account (tailnet faizal.edrus@gmail.com):"
  tailscale up --hostname="$TS_WANT" --ssh --advertise-tags=tag:node --qr
fi
TS_IP=$(tailscale ip -4 2>/dev/null | head -1 || true)
# The admin shows the MagicDNS label, and a rename takes a few seconds to come back from the control server.
ts_name() { tailscale status --json 2>/dev/null | jq -r '(.Self.DNSName // "" | split(".")[0]) as $d | if $d != "" then $d else (.Self.HostName // "") end'; }
TS_NAME=$(ts_name)
for _ in $(seq 1 15); do [ "$TS_NAME" = "$TS_WANT" ] && break; sleep 2; TS_NAME=$(ts_name); done
[ "$TS_NAME" = "$TS_WANT" ] || warn "Tailscale name is '$TS_NAME', expected '$TS_WANT': in the admin, Machines -> $TS_NAME -> ... -> Edit machine name -> turn on 'Auto-generate from OS hostname' (or type $TS_WANT); remove any old device that already holds $TS_WANT"
TAGS=$(tailscale status --json 2>/dev/null | jq -r '(.Self.Tags // []) | join(",")')
[ -n "$TAGS" ] || warn "no tag on this device (joined before tags were requested): in the admin, Machines -> $TS_NAME -> ... -> Edit ACL tags -> tag:node (stops key expiry). Only needed once."

# ---------- 3. Ollama + Qwen4 ----------
step "3/5 Ollama + ${MODEL}"
# A run interrupted mid-install can leave the binary without its systemd unit: install again in that case.
has_unit() { systemctl cat ollama.service >/dev/null 2>&1; }
wait_apt
if ! command -v ollama >/dev/null || ! has_unit; then curl -fsSL https://ollama.com/install.sh | sh; fi
# Still no unit (the installer skipped systemd): write the standard one.
if ! has_unit; then
  warn "ollama.service missing after install: creating it"
  id ollama >/dev/null 2>&1 || useradd -r -s /bin/false -U -m -d /usr/share/ollama ollama
  printf '%s\n' "[Unit]" "Description=Ollama Service" "After=network-online.target" "" \
    "[Service]" "ExecStart=$(command -v ollama) serve" "User=ollama" "Group=ollama" "Restart=always" "RestartSec=3" \
    "Environment=\"PATH=/usr/local/bin:/usr/bin:/bin\"" "" "[Install]" "WantedBy=multi-user.target" \
    > /etc/systemd/system/ollama.service
fi
install -d /etc/systemd/system/ollama.service.d
cat > /etc/systemd/system/ollama.service.d/mini.conf <<'EOF'
[Service]
Environment="OLLAMA_HOST=127.0.0.1:11434"
Environment="OLLAMA_NUM_PARALLEL=1"
Environment="OLLAMA_MAX_LOADED_MODELS=1"
Environment="OLLAMA_CONTEXT_LENGTH=16384"
Environment="OLLAMA_KEEP_ALIVE=-1"
Environment="OLLAMA_FLASH_ATTENTION=1"
Environment="OLLAMA_KV_CACHE_TYPE=q8_0"
EOF
systemctl daemon-reload; systemctl enable ollama >/dev/null; systemctl restart ollama
for _ in $(seq 1 30); do curl -fs http://127.0.0.1:11434/api/version >/dev/null && break; sleep 1; done
TPS=""
if [ "${SKIP_MODEL:-0}" = 1 ]; then warn "SKIP_MODEL=1: no model"
else
  DISK_FREE=$(df -BG --output=avail /usr/share/ollama 2>/dev/null | tail -1 | tr -dc 0-9 || df -BG --output=avail / | tail -1 | tr -dc 0-9)
  [ "$RAM_GB" -ge 28 ] || warn "RAM ${RAM_GB} GB: Qwen4 Q4 needs ~24 GB free; try MODEL=hf.co/unsloth/Qwen4-35B-A3B-GGUF:UD-Q3_K_XL"
  [ "${DISK_FREE:-0}" -ge 30 ] || die "only ${DISK_FREE} GB disk free, the model needs ~25 GB"
  ollama pull "$MODEL"
  step "Speed test (one 300-token answer)"
  OUT=$(curl -fs --max-time 900 http://127.0.0.1:11434/api/generate -d "$(jq -n --arg m "$MODEL" \
    '{model:$m, prompt:"Jelaskan cara kerja antrian Redis dalam 250 kata, bahasa Indonesia.", stream:false, think:false, options:{num_predict:300}}')" || true)
  TPS=$(jq -r 'if .eval_duration then (.eval_count / (.eval_duration/1e9) * 10 | floor / 10) else empty end' <<<"$OUT" 2>/dev/null || true)
  [ -n "$TPS" ] && echo -e "Qwen4: ${B}${TPS} tok/s${N}" || warn "speed test failed: ollama run $MODEL --verbose"
fi

# ---------- 4. Redis (shared, outbound only) ----------
step "4/5 Redis"
REDIS_OK=skipped
if [ -n "${REDIS_URL:-}" ]; then
  if [ "$(timeout 10 redis-cli -u "$REDIS_URL" --no-auth-warning ping 2>/dev/null)" = PONG ]; then
    REDIS_OK=ok
    umask 077; printf 'REDIS_URL=%s\n' "$REDIS_URL" > /etc/nodeagent/redis.env
    echo "PONG, stored in /etc/nodeagent/redis.env (root only) for phase 2"
  else REDIS_OK=failed; warn "no PONG from Redis (URL, TLS rediss://, or firewall)"; fi
else warn "REDIS_URL not given: skipped (phase 2 needs it)"; fi

# ---------- 5. record + summary ----------
step "5/5 Summary"
jq --arg ip "${TS_IP:-}" --arg tn "${TS_NAME:-}" --arg tags "${TAGS:-}" --arg m "$MODEL" --arg tps "${TPS:-}" --arg r "$REDIS_OK" \
  '. + {tailscaleIp:$ip, tailscaleName:$tn, tailscaleTags:$tags, model:$m, tokPerSec:($tps|tonumber? // null), redis:$r}' \
  /etc/nodeagent/identity.json > /etc/nodeagent/identity.json.new && mv /etc/nodeagent/identity.json.new /etc/nodeagent/identity.json
chmod 600 /etc/nodeagent/identity.json
echo -e "
  Serial / nodeId : ${B}${SERIAL}${N}  (${SOURCE})
  Member          : ${B}${MEMBER:-(belum diisi)}${N}
  Tailscale       : ${TS_NAME:-?}  ${TS_IP:-?}  tags: ${TAGS:-none}
  CPU / RAM       : ${CPU} / ${RAM_GB} GB
  Model           : ${MODEL}  ${TPS:+(${TPS} tok/s)}
  Redis           : ${REDIS_OK}
  Saved           : /etc/nodeagent/identity.json
  SSH from laptop : ssh ${SUDO_USER:-user}@${TS_NAME:-$TS_WANT}
"
echo "Send 'sudo cat /etc/nodeagent/identity.json' to the team (no secrets in it)."
