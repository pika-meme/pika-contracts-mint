#!/usr/bin/env bash
# Builds the three Mint contracts registered with OpenFour (PikaMintToken, PikaMintTokenModule, PikaMintMigrateModule)
# under OpenFour's compiler settings (solc 0.8.24, paris, via-IR, optimizer 200 runs) into out-openfour/. The deploy
# scripts deploy these three from that build; everything else comes from the default profile (0.8.26, cancun).
# Run from anywhere.
set -euo pipefail
cd "$(dirname "$0")/.."
for f in src/PikaMintToken.sol src/openfour/PikaMintTokenModule.sol src/openfour/PikaMintMigrateModule.sol; do
    forge build --use 0.8.24 --evm-version paris --via-ir --optimize --optimizer-runs 200 \
        --out out-openfour --cache-path cache-openfour "$f" >/dev/null
done
for n in PikaMintToken PikaMintTokenModule PikaMintMigrateModule; do
    python3 - "$n" <<'PY'
import json, sys
n = sys.argv[1]
j = json.load(open(f"out-openfour/{n}.sol/{n}.json"))
meta = j.get("metadata") or {}
settings = meta.get("settings", {}) if isinstance(meta, dict) else {}
compiler = meta.get("compiler", {}).get("version", "?") if isinstance(meta, dict) else "?"
print(f"{n}: {(len(j['deployedBytecode']['object']) - 2) // 2} bytes runtime, solc {compiler}, evm {settings.get('evmVersion')}, viaIR {settings.get('viaIR')}")
PY
done
