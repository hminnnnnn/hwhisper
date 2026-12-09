#!/usr/bin/env bash
#
# Run an AgentDriver session (HwhisperMac --agent) from a JSONL command file
# and print its JSONL answers. Safety interlock: the session is killed the
# moment any answer reports "intrusive" (our app became active or showed a
# visible window), and after a hard time limit. No leftover process survives.
#
# Usage: bash scripts/agent-ui.sh commands.jsonl [limit-seconds=60]
#        echo '{"cmd":"open","section":"history"}' | bash scripts/agent-ui.sh -
set -euo pipefail
cd "$(dirname "$0")/.."
IN="$1"; LIMIT="${2:-60}"
BIN=.build/debug/HwhisperMac
[ -x "$BIN" ] || swift build >/dev/null
OUT="$(mktemp)"; trap 'rm -f "$OUT"' EXIT

if [ "$IN" = "-" ]; then cat; else cat "$IN"; fi | "$BIN" --agent > "$OUT" 2>/dev/null &
PID=$!
STATUS=0; SHOWN=0
for _ in $(seq 1 $((LIMIT * 10))); do
  LINES=$(grep -c '^{' "$OUT" || true)
  if [ "$LINES" -gt "$SHOWN" ]; then
    tail -n +$((SHOWN + 1)) "$OUT" | grep '^{' | head -n $((LINES - SHOWN))
    SHOWN=$LINES
  fi
  if grep -q '"intrusive":"' "$OUT"; then
    echo "agent-ui: ✗ 세션이 화면에 드러남 — 즉시 종료" >&2; STATUS=3; break
  fi
  kill -0 $PID 2>/dev/null || break
  sleep 0.1
done
if kill -0 $PID 2>/dev/null; then
  [ $STATUS = 0 ] && { echo "agent-ui: ✗ ${LIMIT}s 초과 — 종료" >&2; STATUS=4; }
  kill $PID 2>/dev/null || true
fi
LINES=$(grep -c '^{' "$OUT" || true)
[ "$LINES" -gt "$SHOWN" ] && tail -n +$((SHOWN + 1)) "$OUT" | grep '^{'
grep -q '"ok":false' "$OUT" && [ $STATUS = 0 ] && STATUS=1
exit $STATUS
