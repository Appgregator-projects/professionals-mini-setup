#!/usr/bin/env bash
# Mini server phase 1 (Ryzen 7 32 GB): serial-number identity + Tailscale + llama.cpp/Qwen4 + Redis check.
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
#   ROLE         ai (default): Qwen4 on llama.cpp, the whole PC for AI. vm: coding sandboxes (Docker + gVisor), no model.
#                Fleet plan (Faizal, 8 Dec 2026): ~70% of the mini PCs ai, ~30% vm; one role per PC.
#   MEMBER       who this PC belongs to (e.g. rifqy). Not given: asked on the terminal.
#                Tailscale name = prof-pcmini-<member>-<serial> so people see the owner; hostname and nodeId stay the serial
#                (the queue uses the nodeId, so a PC changing hands only needs a Tailscale relabel).
#   MODEL_QUANT  Unsloth Qwen4 quant, default UD-Q4_K_M (~35 GB download, ~21-25 GB RAM: the engram stays on SSD).
#                UD-Q3_K_XL (17-19 GB RAM) if RAM is short.
#   SKIP_MODEL=1 install llama.cpp but skip the download.
set -euo pipefail

MODEL_REPO=${MODEL_REPO:-unsloth/Qwen4-35B-A3B-GGUF}
MODEL_QUANT=${MODEL_QUANT:-UD-Q4_K_M}
MODEL_ALIAS=qwen4          # the model id the OpenAI API answers to (node agent defaultModel)
LLAMA_PORT=8001            # 8080 is the node agent's; engine "openai", ollamaUrl http://127.0.0.1:8001
MODEL="${MODEL_REPO}:${MODEL_QUANT}"
# Context size: whatever node-config-sync last applied from fleet-config.json (so a rerun keeps it), else 16k.
# (no llm.env yet on PCs set up before node-config-sync: sed fails, and with pipefail + set -e that killed the run silently)
LLAMA_CTX=$(sed -n 's/^LLAMA_CTX=\([0-9][0-9]*\)$/\1/p' /etc/nodeagent/llm.env 2>/dev/null | tail -1 || true)
LLAMA_CTX=${LLAMA_CTX:-16384}
REPO_RAW=https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main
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
# The Tailscale installer calls apt without a lock timeout: wait until nothing holds it.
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
# Role: kept from the last run unless ROLE is given; default ai.
OLD_ROLE=$(jq -r '.role // empty' /etc/nodeagent/identity.json 2>/dev/null || true)
ROLE=$(tr '[:upper:]' '[:lower:]' <<<"${ROLE:-${OLD_ROLE:-ai}}")
case "$ROLE" in ai|vm) ;; *) die "ROLE must be ai or vm (got '$ROLE')";; esac
echo -e "Role: ${B}${ROLE}${N}"
hostnamectl set-hostname "$SERIAL"
if grep -q '^127\.0\.1\.1' /etc/hosts; then sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t${SERIAL}/" /etc/hosts
else printf '127.0.1.1\t%s\n' "$SERIAL" >> /etc/hosts; fi

# Ubuntu Server's LVM layout gives / only about half the SSD (seen: 57 GB of a 128 GB SSD on the first MQR7).
# Grow it into the free space of its volume group; online, no data touched.
ROOT_DEV=$(findmnt -no SOURCE /)
if lvs "$ROOT_DEV" >/dev/null 2>&1; then
  VG=$(lvs --noheadings -o vg_name "$ROOT_DEV" | xargs)
  FREE_G=$(vgs --noheadings --units g --nosuffix -o vg_free "$VG" | xargs | cut -d. -f1)
  if [ "${FREE_G:-0}" -ge 5 ]; then
    echo "Growing / by ${FREE_G} GB of unused SSD space..."
    lvextend -l +100%FREE -r "$ROOT_DEV" >/dev/null && echo "   / is now $(df -h --output=size / | tail -1 | xargs)"
  fi
fi
RAM_GB=$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)
CPU=$(lscpu | awk -F: '/Model name/ {gsub(/^ +/,"",$2); print $2; exit}')
install -d -m 700 /etc/nodeagent
wait_apt
dpkg --configure -a >/dev/null 2>&1 || true   # a stopped upgrade can leave a package half configured
$APT update -q >/dev/null
$APT install -y -q curl jq ca-certificates redis-tools >/dev/null
jq -n --arg s "$SERIAL" --arg mem "$MEMBER" --arg role "$ROLE" --arg src "$SOURCE" --arg ps "$PRODUCT_SERIAL" --arg bs "$BOARD_SERIAL" --arg u "$UUID" \
      --arg v "$(dmi sys_vendor)" --arg p "$(dmi product_name)" --arg cpu "$CPU" --argjson ram "$RAM_GB" --arg at "$(date -Iseconds)" \
  '{nodeId:$s, serial:$s, member:$mem, role:$role, serialSource:$src, productSerial:$ps, boardSerial:$bs, hardwareId:$u, vendor:$v, product:$p, cpu:$cpu, ramGb:$ram, setupAt:$at}' \
  > /etc/nodeagent/identity.json
chmod 600 /etc/nodeagent/identity.json

# ---------- 2. Tailscale, named prof-pcmini-<role>-<member>-<serial> ----------
TS_PREFIX=prof-pcmini
TS_WANT=$(clean "${TS_PREFIX}-${ROLE}-${MEMBER:+${MEMBER}-}${SERIAL}")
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

TPS=""; VM_TEST=""; SANDBOX_SLOTS=0
if [ "$ROLE" = ai ]; then
# ---------- 3. llama.cpp + Qwen4 ----------
# Qwen4's Unsloth GGUF is two shards: the weights (~24 GB at Q4, in RAM) and the engram (~11.5 GB n-gram table)
# that llama.cpp reads from SSD on demand (--load-mode mmap --lazy-mode on). Ollama can pull neither the shards
# nor keep the engram on disk, so this node runs llama-server (OpenAI API) like the Ryzen 7 in China (vault minipc-china).
step "3/5 llama.cpp + ${MODEL_REPO}:${MODEL_QUANT}"
# An earlier version of this script used Ollama: stop it so it holds no RAM or port.
if systemctl list-unit-files ollama.service >/dev/null 2>&1 && systemctl is-enabled --quiet ollama 2>/dev/null; then
  systemctl disable --now ollama >/dev/null 2>&1 || true
  echo "Ollama stopped and disabled (replaced by llama.cpp)"
fi
wait_apt
$APT install -y -q build-essential cmake git libcurl4-openssl-dev libssl-dev >/dev/null
SRC=/opt/llama.cpp/src
# A rerun (rename, new member) must not rebuild for 5-15 min: llama.cpp is only updated with LLAMA_UPDATE=1.
if [ ! -d "$SRC/.git" ]; then rm -rf "$SRC"; git clone -q --depth 1 https://github.com/ggml-org/llama.cpp "$SRC"
elif [ "${LLAMA_UPDATE:-0}" = 1 ]; then git -C "$SRC" fetch -q --depth 1 origin master && git -C "$SRC" reset -q --hard origin/master; fi
LLAMA_REV=$(git -C "$SRC" rev-parse --short HEAD)
if [ "$(cat /opt/llama.cpp/built-rev 2>/dev/null)" != "$LLAMA_REV" ] || [ ! -x /opt/llama.cpp/bin/llama-server ]; then
  echo "Building llama.cpp ${LLAMA_REV} for this CPU (5-15 min)..."
  cmake -S "$SRC" -B "$SRC/build" -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=ON -DCMAKE_BUILD_TYPE=Release >/dev/null
  cmake --build "$SRC/build" --config Release -j"$(nproc)" --target llama-server llama-cli >/dev/null
  install -d /opt/llama.cpp/bin
  install -m 755 "$SRC/build/bin/llama-server" "$SRC/build/bin/llama-cli" /opt/llama.cpp/bin/
  echo "$LLAMA_REV" > /opt/llama.cpp/built-rev
fi

id llama >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -U -m -d /var/lib/llama llama
install -d -o llama -g llama /var/lib/llama/cache
THREADS=$(lscpu -p=CORE 2>/dev/null | grep -v "^#" | sort -u | wc -l); [ "$THREADS" -gt 0 ] || THREADS=$(nproc)  # physical cores: SMT threads slow llama.cpp down
# Non-thinking defaults (thinking costs 2-6x the tokens on CPU); a request can still ask for more.
UNIT=/etc/systemd/system/llama-server.service
cat > "$UNIT.new" <<EOF
[Unit]
Description=llama.cpp server (Qwen4, OpenAI API on 127.0.0.1:${LLAMA_PORT})
After=network-online.target
Wants=network-online.target

[Service]
User=llama
Group=llama
Environment=HOME=/var/lib/llama
Environment=LLAMA_CACHE=/var/lib/llama/cache
ExecStart=/opt/llama.cpp/bin/llama-server -hf ${MODEL_REPO}:${MODEL_QUANT} --alias ${MODEL_ALIAS} \\
  --host 127.0.0.1 --port ${LLAMA_PORT} --jinja --ctx-size ${LLAMA_CTX} --parallel 1 --threads ${THREADS} \\
  --load-mode mmap --lazy-mode on -ot per_layer_token_embd=CPU \\
  --reasoning off --temp 0.7 --top-p 0.8 --top-k 20 --min-p 0.0 --presence-penalty 1.5
Restart=always
RestartSec=10
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
EOF
if cmp -s "$UNIT.new" "$UNIT"; then rm -f "$UNIT.new"; UNIT_CHANGED=0; else mv "$UNIT.new" "$UNIT"; UNIT_CHANGED=1; fi
systemctl daemon-reload; systemctl enable llama-server >/dev/null

if [ "${SKIP_MODEL:-0}" = 1 ]; then warn "SKIP_MODEL=1: llama-server installed but not started"
else
  DISK_FREE=$(df -BG --output=avail /var/lib/llama | tail -1 | tr -dc 0-9)
  [ "$RAM_GB" -ge 28 ] || warn "RAM ${RAM_GB} GB: Q4 needs ~21-25 GB; try MODEL_QUANT=UD-Q3_K_XL (17-19 GB)"
  [ "${DISK_FREE:-0}" -ge 45 ] || die "only ${DISK_FREE} GB disk free, ${MODEL_QUANT} needs ~40 GB (weights + engram)"
  # Already serving with this exact unit: leave it running (a restart reloads ~24 GB, 1-3 min).
  if [ "${UNIT_CHANGED:-1}" = 1 ] || ! curl -fs "http://127.0.0.1:${LLAMA_PORT}/health" 2>/dev/null | grep -q '"ok"'; then
    systemctl restart llama-server
    echo "Downloading ${MODEL_QUANT} (~35 GB) if needed and loading it; progress every 30 s (Ctrl+C is safe: run again to resume)."
  else
    echo "llama-server already running ${MODEL_QUANT}: kept as is"
  fi
  for i in $(seq 1 720); do   # up to 6 h on a slow line
    curl -fs "http://127.0.0.1:${LLAMA_PORT}/health" 2>/dev/null | grep -q '"ok"' && break
    systemctl is-active --quiet llama-server || { journalctl -u llama-server -n 20 --no-pager; die "llama-server stopped: see the log above"; }
    [ $((i % 6)) = 0 ] && echo "   $(du -sh /var/lib/llama/cache 2>/dev/null | cut -f1) downloaded / loading..."
    sleep 5
  done
  curl -fs "http://127.0.0.1:${LLAMA_PORT}/health" | grep -q '"ok"' || die "llama-server not ready after 6 h"
  step "Speed test (one 300-token answer)"
  OUT=$(curl -fs --max-time 900 "http://127.0.0.1:${LLAMA_PORT}/completion" -H 'content-type: application/json' \
    -d '{"prompt":"Jelaskan cara kerja antrian Redis dalam 250 kata, bahasa Indonesia.\n","n_predict":300,"cache_prompt":false}' || true)
  TPS=$(jq -r '.timings.predicted_per_second // empty | . * 10 | floor / 10' <<<"$OUT" 2>/dev/null || true)
  [ -n "$TPS" ] && echo -e "Qwen4: ${B}${TPS} tok/s${N}" || warn "speed test failed: journalctl -u llama-server -n 50"
fi

else
# ---------- 3b. VM role: Docker + gVisor for node-sandbox ----------
# A VM PC runs coding sandboxes only (no model): Docker, the gVisor runtime (runsc) so user code never
# touches the host kernel, and the isolated `sandbox` network (no traffic between sandboxes), as on the N100 (vault mini-server-sandbox).
step "3/5 VM host: Docker + gVisor (no model on this PC)"
# This PC may have been an AI PC before: free its RAM and port (the model files stay; delete /var/lib/llama/cache to reclaim ~35 GB).
if systemctl is-enabled --quiet llama-server 2>/dev/null; then
  systemctl disable --now llama-server >/dev/null 2>&1 || true
  echo "llama-server stopped and disabled (this PC is now a VM PC)"
fi
wait_apt
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh
if ! command -v runsc >/dev/null; then
  install -d /usr/share/keyrings
  curl -fsSL https://gvisor.dev/archive.key | gpg --dearmor --yes -o /usr/share/keyrings/gvisor-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/gvisor-archive-keyring.gpg] https://storage.googleapis.com/gvisor/releases release main" \
    > /etc/apt/sources.list.d/gvisor.list
  wait_apt
  $APT update -q >/dev/null
  $APT install -y -q runsc >/dev/null
fi
runsc install >/dev/null 2>&1 || true   # registers the runsc runtime in /etc/docker/daemon.json
systemctl restart docker
docker network inspect sandbox >/dev/null 2>&1 || docker network create \
  -o com.docker.network.bridge.name=br-sandbox -o com.docker.network.bridge.enable_icc=false sandbox >/dev/null
# One sandbox gets up to 4 GB / 2 CPUs (agent/src/sandbox.ts); keep ~4 GB for the host.
SANDBOX_SLOTS=$(( (RAM_GB - 4) / 4 )); [ "$SANDBOX_SLOTS" -gt 8 ] && SANDBOX_SLOTS=8; [ "$SANDBOX_SLOTS" -lt 1 ] && SANDBOX_SLOTS=1
if docker run --rm --runtime=runsc --network sandbox hello-world >/dev/null 2>&1; then
  VM_TEST=ok; echo -e "gVisor sandbox test: ${B}ok${N} (${SANDBOX_SLOTS} sandbox slots for ${RAM_GB} GB RAM)"
else
  VM_TEST=failed; warn "gVisor test failed: docker run --rm --runtime=runsc hello-world"
fi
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

# ---------- 5. config sync + record + summary ----------
step "5/5 Config sync + summary"
# node-config-sync pulls fleet-config.json (data only, never a script) at boot and every 15 min, applies it
# (today: ai.ctxSize) with a rollback, and writes /etc/nodeagent/config-status.json for ./fleet.sh status.
SYNC=/usr/local/sbin/node-config-sync
if curl -fsSL --max-time 30 "${REPO_RAW}/node-config-sync.sh?v=$(date +%s)" -o "$SYNC.new" && bash -n "$SYNC.new"; then
  install -m 755 "$SYNC.new" "$SYNC"; rm -f "$SYNC.new"
  cat > /etc/systemd/system/node-config-sync.service <<'EOF'
[Unit]
Description=Apply fleet-config.json from professionals-mini-setup (ctx size), with rollback
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/node-config-sync
TimeoutStartSec=40min
EOF
  cat > /etc/systemd/system/node-config-sync.timer <<'EOF'
[Unit]
Description=Check fleet-config.json at boot and every 15 min

[Timer]
OnBootSec=2min
OnUnitActiveSec=15min
RandomizedDelaySec=60

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now node-config-sync.timer >/dev/null 2>&1
  SYNC_OK=on
else
  rm -f "$SYNC.new"; SYNC_OK=failed; warn "could not install node-config-sync (network?): run this setup again later"
fi

jq --arg ip "${TS_IP:-}" --arg tn "${TS_NAME:-}" --arg tags "${TAGS:-}" --arg m "$MODEL" --arg tps "${TPS:-}" --arg r "$REDIS_OK" \
  --arg role "$ROLE" --arg vt "${VM_TEST:-}" --argjson slots "${SANDBOX_SLOTS:-0}" \
  '. + {role:$role, tailscaleIp:$ip, tailscaleName:$tn, tailscaleTags:$tags, redis:$r}
     + (if $role == "ai" then {engine:"llama.cpp", modelUrl:"http://127.0.0.1:8001", modelAlias:"qwen4", model:$m, tokPerSec:($tps|tonumber? // null), sandboxSlots:0}
        else {engine:null, model:null, tokPerSec:null, sandboxRuntime:"runsc", sandboxSlots:$slots, vmTest:$vt} end)' \
  /etc/nodeagent/identity.json > /etc/nodeagent/identity.json.new && mv /etc/nodeagent/identity.json.new /etc/nodeagent/identity.json
chmod 600 /etc/nodeagent/identity.json
echo -e "
  Serial / nodeId : ${B}${SERIAL}${N}  (${SOURCE})
  Member          : ${B}${MEMBER:-(belum diisi)}${N}
  Tailscale       : ${TS_NAME:-?}  ${TS_IP:-?}  tags: ${TAGS:-none}
  CPU / RAM       : ${CPU} / ${RAM_GB} GB
  Role            : ${B}${ROLE}${N}
  $( [ "$ROLE" = ai ] && echo "Model           : ${MODEL}  ${TPS:+(${TPS} tok/s)}" || echo "Sandbox         : gVisor ${VM_TEST:-?}, ${SANDBOX_SLOTS} slots" )
  Redis           : ${REDIS_OK}
  Config sync     : ${SYNC_OK:-?}  $( [ "$ROLE" = ai ] && echo "(ctx ${LLAMA_CTX} now; follows fleet-config.json)" )
  Saved           : /etc/nodeagent/identity.json
  SSH from laptop : ssh ${SUDO_USER:-user}@${TS_NAME:-$TS_WANT}
"
echo "Send 'sudo cat /etc/nodeagent/identity.json' to the team (no secrets in it)."
