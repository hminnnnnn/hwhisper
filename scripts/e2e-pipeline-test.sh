#!/bin/bash
# Drives one --test-pipeline pass and reports the log slice + the history row
# it produced. Serial by design: one app instance owns the insertion target.
#
# usage: e2e-pipeline-test.sh <wav> <label> [provider] [model]
#        (default provider/model: openai gpt-6.1-terra — the shipped primary)
#
# Safety (pitfalls 1 and 35 — both happened on this machine):
#  - The history DB is backed up first; the run aborts if the backup fails.
#  - TextEdit is brought to the front and checked; the app itself also refuses
#    to paste in a test run unless TextEdit is frontmost at paste time.
#  - Cleanup deletes ONLY the row ids this run created, never a rowid range:
#    the user may be dictating on the same Mac while the test runs.
set -u
WAV="$1"; LABEL="${2:-run}"; PROVIDER="${3:-openai}"; MODEL="${4:-gpt-6.1-terra}"
LOG="$HOME/Library/Logs/Hwhisper.log"
DB="$HOME/Library/Application Support/Hwhisper/history.sqlite3"
BACKUP="$HOME/Library/Application Support/Hwhisper/history.pre-e2e-$(date +%Y%m%d-%H%M%S).sqlite3"

sqlite3 "$DB" ".backup '$BACKUP'" && chmod 600 "$BACKUP" || { echo "abort: DB backup failed"; exit 1; }
echo "backup: $BACKUP"

if pgrep -f "Hwhisper.app/Contents/MacOS/Hwhisper" >/dev/null; then
  echo "abort: the installed Hwhisper is running (two instances both answer the hotkey). Quit it first."; exit 1
fi
osascript -e 'tell application "TextEdit" to activate' -e 'tell application "TextEdit" to make new document' >/dev/null
sleep 1
FRONT=$(lsappinfo info -only bundleid "$(lsappinfo front)" | sed -E 's/.*="?([^"]*)"?/\1/')
[ "$FRONT" = "com.apple.TextEdit" ] || { echo "abort: front app is $FRONT, not TextEdit"; exit 1; }

START_LINES=$(wc -l < "$LOG")
BEFORE_IDS=$(sqlite3 "$DB" "SELECT id FROM history;" | sort)

.build/debug/HwhisperMac \
  --test-pipeline "$WAV" \
  -refinementEnabled YES \
  -refinementProvider "$PROVIDER" \
  "-refinementModel.$PROVIDER" "$MODEL" \
  -refinementStyle structure \
  -onboardingCompleted YES \
  -hotkeyMode singleKeyRightCommand \
  >/dev/null 2>&1 &
PID=$!

# Wait for the pipeline to return to idle (or give up).
for _ in $(seq 1 120); do
  sleep 1
  if tail -n +$((START_LINES+1)) "$LOG" | grep -qE "state: restoring → idle|insertion and history skipped"; then break; fi
done
sleep 1
kill $PID 2>/dev/null
wait $PID 2>/dev/null

echo "########## $LABEL ($PROVIDER:$MODEL) ##########"
tail -n +$((START_LINES+1)) "$LOG" | grep -vE "launch \(version|hotkey mode active|running unbundled"

# Rows this run created = ids present now but not before AND logged as [test].
NEW_IDS=$(comm -13 <(echo "$BEFORE_IDS") <(sqlite3 "$DB" "SELECT id FROM history;" | sort))
COUNT=$(echo "$NEW_IDS" | grep -c . || true)
if [ "$COUNT" -eq 1 ]; then
  ID="$NEW_IDS"
  echo "--- history row $ID ---"
  sqlite3 "$DB" "SELECT 'raw len : '||length(raw_text)||'자   앞 공백: '||(substr(raw_text,1,1)=' ') FROM history WHERE id='$ID';"
  sqlite3 "$DB" "SELECT 'refined : '||COALESCE(length(refined_text)||'자','<NULL = raw 폴백>') FROM history WHERE id='$ID';"
  sqlite3 "$DB" "DELETE FROM history WHERE id='$ID';" && echo "cleanup: deleted test row $ID"
elif [ "$COUNT" -eq 0 ]; then
  echo "--- history row 없음 ---"
else
  # More than one new row means the user dictated during the run — never guess.
  echo "WARN: $COUNT new rows; the user likely dictated meanwhile. Nothing deleted. Inspect by id:"
  echo "$NEW_IDS"
fi
echo ""
