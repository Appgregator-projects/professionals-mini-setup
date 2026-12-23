# professionals-mini-setup

**AI PC (70%):** `wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/ai.sh | sudo bash`

**VM PC (30%):** `wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/vm.sh | sudo bash`

**One PC with Tailscale + Hermes Agent (not part of the fleet):** `wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/hermes.sh | sudo bash`
([details](#tailscale--hermes-on-one-pc-hermessh))

The first two ask for the member name and the Tailscale key. `wget` ships with Ubuntu Server, so nothing to install first.

Fresh Ubuntu Server without curl? `sudo apt-get -o DPkg::Lock::Timeout=900 update && sudo apt-get -o DPkg::Lock::Timeout=900 install -y curl` first (the timeout waits for Ubuntu's automatic updates instead of failing on the dpkg lock).

Installer for Professionals AI mini servers (Ryzen 7, 32 GB, Ubuntu). One line on a fresh mini PC:

```bash
curl -fsSL https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/setup-mini.sh | sudo bash
```

It asks for the Tailscale auth key with hidden input (paste it, press Enter), so the key never lands in shell history.

What it does (idempotent, safe to run again):

1. **Name = serial number, plus the member.** Asks who owns the PC (e.g. `rifqy`). Tailscale name = `prof-pcmini-<role>-<member>-<serial>` (e.g. `prof-pcmini-ai-rifqy-lxymqr720269827`); hostname and nodeId stay the serial, so a PC changing hands only needs `MEMBER=<new>` and a rerun.
    Reads the DMI serial (placeholder serials such as "Default string" are refused; then `mini-<uuid12>`). Hostname, nodeId and Tailscale name all become that serial.
2. **Tailscale** with `--ssh`, joined with the `tag:node` auth key. Without `TS_AUTHKEY` it shows a login link + QR.
3. **ROLE=ai: llama.cpp + Qwen4** / **ROLE=vm: Docker + gVisor + isolated `sandbox` network** (no model, 1 sandbox slot per 4 GB RAM, max 8). Fleet plan: ~70% ai, ~30% vm.
   AI detail: **llama.cpp + Qwen4** (`unsloth/Qwen4-35B-A3B-GGUF:UD-Q4_K_M`, ~35 GB download, ~21-25 GB RAM: the ~11.5 GB engram stays on SSD). Builds llama.cpp for this CPU, runs `llama-server` on `127.0.0.1:8001` (OpenAI API, model `qwen4`), then a tok/s test. Not Ollama: it cannot pull Qwen4's sharded GGUF.
4. **Redis** PING when `REDIS_URL` is given (stored root-only for phase 2).
5. Writes `/etc/nodeagent/identity.json` (serial, Tailscale name/IP, CPU, RAM, model, tok/s; no secrets).

Options (env, after `sudo`): `ROLE=ai` (default, Qwen4) or `ROLE=vm` (Docker + gVisor sandboxes, no model), `MEMBER=rifqy` and `TS_AUTHKEY` (skip their prompts), `REDIS_URL`, `MODEL_QUANT=UD-Q3_K_XL` (less RAM), `LLAMA_UPDATE=1` (rebuild llama.cpp from master; reruns otherwise keep it), `SKIP_MODEL=1`.

**This repo is public: never commit a key, token or Redis URL here.** Pass them as env when running.

Source of truth: `image/mini/setup-mini.sh` in `Appgregator-projects/professionals-server-container` (private). This repo is a public mirror of that one file.

## Update all mini PCs at once (from a laptop in the tailnet)

```bash
./fleet.sh list                 # every mini PC + online/OFFLINE
./fleet.sh update               # rerun setup on all (or: update ai / update vm)
./fleet.sh run ai "systemctl is-active llama-server"
```
Runs as root over Tailscale SSH, 5 PCs at a time, logs in `./fleet-logs/`. Offline PCs are skipped: run it again when they are back.

## Change the context size on every AI PC (fleet-config.json)

Every mini PC runs `node-config-sync` (installed by the setup, timer at boot + every 15 min). It reads
[`fleet-config.json`](fleet-config.json) from `main` and applies it. Today one setting: `ai.ctxSize` (llama-server `--ctx-size`).

To change it: edit `ai.ctxSize` in a PR, merge. Within ~15 min every online AI PC follows; a PC that was off follows when it boots.
In a hurry: `./fleet.sh sync`.

Safety:
- Data only: the PCs never run a script from this repo on their own, only read a number.
- Allowed values: 8192, 16384, 32768, 65536, 131072. Anything else is ignored (status `error`).
- Waits while a job or `bench-ctx.sh` is running (status `deferred`).
- If llama-server does not come back healthy with the new value (e.g. out of RAM), it goes back to the last good value
  (status `rolled_back`) and does not try that value again until the config changes. Retry by hand: `sudo FORCE=1 node-config-sync`.
- A PC that hung or lost power while loading the new value is rolled back on the next run.

Current value: **131072** (Faizal, 8 Dec 2026). Measured with `bench-ctx.sh` on a Ryzen 7 7735HS / 32 GB (one job, nothing else running):

| ctx | Prompt tokens | Prefill tok/s | Wait for first token | Generate tok/s |
|---|---|---|---|---|
| 32768 | 30889 | 42.1 | 734 s (~12 min) | 7.72 |
| 65536 | 62396 | 32.5 | 1919 s (~32 min) | 7.26 |
| 131072 | runs, no out-of-RAM (~18 GB still available while filling) | | ~1.5 h | |

`--ctx-size` is a ceiling, not a cost: a short prompt is as fast at 32k as at 16k (first token in seconds, ~9-10 tok/s).
Only a prompt that really fills the context waits that long. So whatever sends jobs to these PCs needs a timeout of
at least ~20 min at 32k and ~2 h at 128k (or a cap on prompt size), and with `--parallel 1` a long job holds that PC for the whole time.

Check every PC:
```bash
./fleet.sh status      # PC, TARGET (from the config), RUNNING, STATE, LAST CHECK, MESSAGE
```
Each PC keeps its status in `/etc/nodeagent/config-status.json` (no secrets), ready for the node agent's heartbeat to the console.
PCs set up before this existed show `no-sync`: run `./fleet.sh update ai` once (no rebuild, no download).

## Tailscale + Hermes on one PC (hermes.sh)

Installs Tailscale (with SSH), [Hermes Agent](https://github.com/NousResearch/hermes-agent) as your normal user, its background
gateway (starts at boot) and `mini-status`; turns off sleep. No local model. Then it opens the login menu (`hermes model`):

- **ChatGPT:** "ChatGPT or Codex Subscription", link + code.
- **Claude:** "Anthropic" -> OAuth, link + pasted code. Per the Hermes docs this needs Claude Max with extra usage credits; Pro does not work.

The login is stored only on the PC (`~/.hermes`). From home:

```bash
ssh -t <user>@<tailscale-ip> mini-status -w               # live: CPU, temperature, RAM, disk, Tailscale, Hermes
ssh -t <user>@<tailscale-ip> '~/.local/bin/hermes'        # chat
```

Options (env, after `sudo`): `NAME`, `TS_AUTHKEY`, `HERMES_USER`, `SKIP_LOGIN=1`.
