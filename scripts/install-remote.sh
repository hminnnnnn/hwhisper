#!/usr/bin/env bash
#
# Install a release DMG on another Mac over SSH (e.g. the Mac mini) and
# confirm from its log that the new version launched with the hotkey armed.
# Same signing cert (hwhisper-dev), so its TCC grants survive the swap.
#
# Usage: bash scripts/install-remote.sh <ssh-host> [dmg]   (default: newest dist/*.dmg)
set -euo pipefail
cd "$(dirname "$0")/.."
HOST="$1"
DMG="${2:-$(ls -t dist/hwhisper-*.dmg | head -1)}"
VER="$(basename "$DMG" .dmg)"; VER="${VER#hwhisper-}"

scp -q "$DMG" "$HOST:/tmp/hwhisper-install.dmg"
ssh "$HOST" VER="$VER" 'bash -s' <<'REMOTE'
set -euo pipefail
LOG="$HOME/Library/Logs/Hwhisper.log"
BEFORE=$(wc -l < "$LOG" 2>/dev/null || echo 0)
osascript -e 'quit app "Hwhisper"' >/dev/null 2>&1 || true
sleep 2; pkill -f "Hwhisper.app/Contents/MacOS/Hwhisper" 2>/dev/null || true
M=$(hdiutil attach -nobrowse -readonly /tmp/hwhisper-install.dmg | awk -F'\t' '/Volumes/ {print $NF}')
rm -rf /Applications/Hwhisper.app
ditto "$M/Hwhisper.app" /Applications/Hwhisper.app
hdiutil detach -quiet "$M"; rm -f /tmp/hwhisper-install.dmg
xattr -dr com.apple.quarantine /Applications/Hwhisper.app
open -g /Applications/Hwhisper.app
for _ in $(seq 1 30); do
  NEW=$(tail -n +$((BEFORE + 1)) "$LOG" | grep -a -e "launch (version" -e "hotkey mode active" -e "Input Monitoring" || true)
  echo "$NEW" | grep -q "hotkey mode active" && break; sleep 0.5
done
echo "$NEW" | sed 's/^\[[^]]*\] /    /'
echo "$NEW" | grep -q "launch (version $VER," || { echo "✗ $VER 실행 로그 없음" >&2; exit 1; }
echo "$NEW" | grep -q "hotkey mode active" || { echo "✗ 단축키 미활성" >&2; exit 1; }
REMOTE
echo "✓ $HOST: $VER 설치·실행·단축키 활성 확인"
