#!/usr/bin/env bash
# Qwen4-35B-A3B local server (Basalt-Ada) -- mirror of Windows start-basalt.ps1
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export PATH="$HOME/.local/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/miniconda3/envs/infer/lib/python3.12/site-packages/nvidia/cu13/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
cd "$ROOT"
exec "$ROOT/basalt-v0.10.0-ada.2-linux-x64/bin/basalt" serve --config "$ROOT/basalt_config.json"
