# professionals-mini-setup

**AI PC (70%):** `wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/ai.sh | sudo bash`

**VM PC (30%):** `wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/vm.sh | sudo bash`

Both ask for the member name and the Tailscale key. `wget` ships with Ubuntu Server, so nothing to install first.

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
