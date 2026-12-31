#!/usr/bin/env bash
set -euo pipefail

echo "=== Running Pre-Flight Checks ==="
python3 -m py_compile ../bridge/bridge.py
python3 -c '
txt = open("src/init.lua").read()
assert txt.startswith("local capabilities"), "src/init.lua must start with local capabilities"
assert "vesync_driver:run()" in txt, "Missing driver:run()"
print("[OK] Python & Lua pre-flight checks passed.")
'

echo "=== Packaging & Installing to Teletran Hub ==="
smartthings edge:drivers:package . \
  --channel 9ad14999-5920-49e0-a3ee-38141d82f5d6 \
  --hub 1435dbde-0263-4972-ae15-a193c69ac9bd
