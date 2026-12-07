#!/usr/bin/env bash
# Short entry point: wget -qO- https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/vm.sh | sudo bash
# Runs setup-mini.sh with ROLE=vm; asks the member name and the Tailscale key on the terminal.
set -euo pipefail
T=$(mktemp)
wget -qO "$T" "https://raw.githubusercontent.com/Appgregator-projects/professionals-mini-setup/main/setup-mini.sh?v=$(date +%s)"
ROLE=vm bash "$T"
rm -f "$T"
