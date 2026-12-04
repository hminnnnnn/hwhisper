#!/usr/bin/env bash
# Refinement RELEASE GATE.
#
# Builds HwhisperEval and runs the refinement suite (Sources/HwhisperEval/
# RefineSuite.swift) against the LIVE Gemini API. BLOCKS the release with a
# non-zero exit unless coverage is 100%. Run this FIRST on every version bump,
# before make-app.sh / make-dmg.sh / git tag / push.
#
# Requires a Gemini key in credentials.json (BYOK):
#   ~/Library/Application Support/Hwhisper/credentials.json  {"gemini":"<key>"}
#
# Usage: bash scripts/release-gate.sh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building refinement gate (HwhisperEval)…"
swift build --product HwhisperEval >/dev/null

# Gate every provider that ships as a real refinement path: the Gemini default
# always, plus OpenAI (gpt-5.4-mini, the recommended primary since v0.2.21)
# when credentials.json carries an OpenAI key. Different providers have
# separate rate limits, so they run in parallel.
CRED="$HOME/Library/Application Support/Hwhisper/credentials.json"
PROVIDERS=(gemini)
if python3 -c "import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get('openai') else 1)" "$CRED" 2>/dev/null; then
    PROVIDERS+=(openai)
fi

LOG_DIR="$(mktemp -d)"
trap 'rm -rf "$LOG_DIR"' EXIT
echo "==> Running refinement release gate (live API): ${PROVIDERS[*]}"
PIDS=()
for p in "${PROVIDERS[@]}"; do
    HWHISPER_GATE_PROVIDER="$p" .build/debug/HwhisperEval --refine-suite > "$LOG_DIR/$p.log" 2>&1 &
    PIDS+=($!)
done
FAILED=()
for i in "${!PROVIDERS[@]}"; do
    if ! wait "${PIDS[$i]}"; then FAILED+=("${PROVIDERS[$i]}"); fi
done
for p in "${PROVIDERS[@]}"; do
    echo ""
    echo "────────── gate: $p ──────────"
    grep -vE "^AppleSpeechRecognizer|skipped:" "$LOG_DIR/$p.log"
done

if [ ${#FAILED[@]} -eq 0 ]; then
    echo ""
    echo "==> ✅ GATE PASSED (100% coverage: ${PROVIDERS[*]}) — safe to build & release."
else
    echo ""
    echo "==> ❌ GATE FAILED (${FAILED[*]}) — refinement coverage < 100%. Release BLOCKED." >&2
    echo "    Fix the failing case(s) above (prompt or code) before releasing." >&2
    exit 1
fi
