#!/usr/bin/env bash
# Installs the cloud-ide command: curl -fsSL https://raw.githubusercontent.com/v4dkou/cloud-ide/main/install.sh | bash
set -euo pipefail
base=https://raw.githubusercontent.com/v4dkou/cloud-ide/main
launcher=$(mktemp)
trap 'rm -f -- "$launcher"' EXIT
curl -fsSL "$base/cloud-ide.sh" -o "$launcher"
bash "$launcher" install --artifact-base "$base"
