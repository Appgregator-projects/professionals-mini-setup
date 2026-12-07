#!/usr/bin/env bash
# Long-context bench for an AI mini PC: one job, Qwen4 on llama-server, prompts of ~32k / 64k / 128k tokens.
#   wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/bench-ctx.sh | sudo bash
#   (CTXS="32768 65536" to test fewer)
# For each context: restarts llama-server with that --ctx-size (a temporary override in /run), sends one prompt that fills it,
# records prefill tok/s, generation tok/s and RAM. Afterwards the normal unit is back. Takes 30-90 min; the PC serves nothing meanwhile.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
CTXS=${CTXS:-"32768 65536 131072"}
PORT=8001; UNIT=/etc/systemd/system/llama-server.service; DROP=/run/systemd/system/llama-server.service.d
OUT=/etc/nodeagent/bench-ctx.json
[ -f "$UNIT" ] || { echo "no llama-server.service: not an AI PC" >&2; exit 1; }
BASE=$(awk '/^ExecStart=/{f=1} f{print} f&&!/\\$/{exit}' "$UNIT")

restore() { rm -rf "$DROP"; systemctl daemon-reload; systemctl restart llama-server; echo "llama-server back to its normal settings"; }
trap restore EXIT

healthy() { for _ in $(seq 1 360); do
  python3 -c "import urllib.request,sys;sys.exit(0 if b'ok' in urllib.request.urlopen('http://127.0.0.1:$PORT/health',timeout=3).read() else 1)" 2>/dev/null && return 0
  systemctl is-active --quiet llama-server || return 1; sleep 5; done; return 1; }

echo "[]" > /tmp/bench-ctx.json
for CTX in $CTXS; do
  echo; echo "==> ctx $CTX"
  mkdir -p "$DROP"
  { echo "[Service]"; echo "ExecStart="; sed "s/--ctx-size [0-9]*/--ctx-size $CTX/" <<<"$BASE"; } > "$DROP/bench.conf"
  systemctl daemon-reload; systemctl restart llama-server
  if ! healthy; then
    echo "  ctx $CTX: llama-server did not start (likely out of RAM)"; journalctl -u llama-server -n 5 --no-pager -o cat || true
    python3 - "$CTX" <<'P'
import json,sys; r=json.load(open('/tmp/bench-ctx.json')); r.append({"ctx":int(sys.argv[1]),"ok":False,"error":"server did not start"}); json.dump(r,open('/tmp/bench-ctx.json','w'))
P
    continue
  fi
  RAM_LOADED=$(free -m | awk '/^Mem:/{print $3}')
  python3 - "$CTX" "$PORT" "$RAM_LOADED" <<'P' || echo "  ctx $CTX: request failed"
import json, sys, time, urllib.request, subprocess
ctx, port, ram_loaded = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
def post(path, body, timeout):
    r = urllib.request.Request(f"http://127.0.0.1:{port}{path}", json.dumps(body).encode(), {"content-type": "application/json"})
    return json.load(urllib.request.urlopen(r, timeout=timeout))
para = ("Laporan operasional harian: tim gudang menerima 120 karton, 7 rusak, 3 salah kirim. "
        "Customer service menjawab 84 tiket, rata-rata 6 menit. Penjualan online naik 4 persen dibanding kemarin. ")
per = len(post("/tokenize", {"content": para}, 60)["tokens"])
target = ctx - 600                                   # room for the question and 128 new tokens
text = para * (target // per)
prompt = text + "\n\nPertanyaan: dari semua laporan di atas, tulis ringkasan 5 poin."
peak = [0]
t0 = time.time()
r = post("/completion", {"prompt": prompt, "n_predict": 128, "cache_prompt": False, "temperature": 0.2}, 4 * 3600)
wall = time.time() - t0
t = r["timings"]
ram = int(subprocess.run(["free", "-m"], capture_output=True, text=True).stdout.split("\n")[1].split()[2])
row = {"ctx": ctx, "ok": True, "promptTokens": t["prompt_n"], "prefillTokPerSec": round(t["prompt_per_second"], 1),
       "genTokPerSec": round(t["predicted_per_second"], 2), "prefillSeconds": round(t["prompt_ms"] / 1000), "wallSeconds": round(wall),
       "ramUsedMbLoaded": ram_loaded, "ramUsedMbAfter": ram}
print(f"  prompt {row['promptTokens']} tok | prefill {row['prefillTokPerSec']} tok/s ({row['prefillSeconds']} s) | generate {row['genTokPerSec']} tok/s | RAM {ram} MB")
rows = json.load(open('/tmp/bench-ctx.json')); rows.append(row); json.dump(rows, open('/tmp/bench-ctx.json', 'w'))
P
done

CPU=$(lscpu | sed -n 's/^Model name: *//p'); RAM=$(free -g | awk '/^Mem:/{print $2}'); HOST=$(hostname)
python3 - "$HOST" "$CPU" "$RAM" "$OUT" <<'P'
import json, sys, datetime
host, cpu, ram, out = sys.argv[1:5]
rows = json.load(open('/tmp/bench-ctx.json'))
json.dump({"host": host, "cpu": cpu, "ramGb": int(ram), "model": "Qwen4-35B-A3B UD-Q4_K_M (llama.cpp, parallel 1)",
           "at": datetime.datetime.now().isoformat(timespec="seconds"), "results": rows}, open(out, "w"), indent=2)
print(f"\n## Qwen4 context bench, {host} ({cpu}, {ram} GB), 1 job\n")
print("| Context | Prompt tokens | Prefill tok/s | Waktu prefill | Generate tok/s | RAM terpakai |")
print("|---|---|---|---|---|---|")
for r in rows:
    if not r.get("ok"): print(f"| {r['ctx']} | gagal: {r['error']} | | | | |"); continue
    print(f"| {r['ctx']} | {r['promptTokens']} | {r['prefillTokPerSec']} | {r['prefillSeconds']} s | {r['genTokPerSec']} | {r['ramUsedMbAfter']} MB |")
print(f"\nSaved: {out}")
P
