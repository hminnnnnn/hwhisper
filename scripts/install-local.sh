#!/usr/bin/env bash
#
# Put the current code into the app on THIS Mac — no version bump, no DMG,
# no tag, no GitHub release, no live gate.
#
# For trying a change in real use. A release (scripts/release.sh) is for
# shipping to other machines (the Mac mini, other users) and is cut when a
# batch of changes is ready, not after every feature.
#
# Steps: the offline checks the working-tree changes need (scripts/impact.sh
# --run HEAD) → release build of the native slice only (~25s incremental vs
# ~45s for both) → move it to /Applications → quit and relaunch → confirm
# from the log that the new build is the one running.
#
# Why /Applications and not dist/: launchers such as Raycast and Alfred list
# apps only from the standard app folders (Spotlight indexed dist/ fine, but
# Raycast never showed it), and a login item pointing into the project breaks
# when dist/ is cleaned. The built copy is moved, not copied, so there is one
# bundle with this ID on disk and search shows a single result.
#
# Usage: bash scripts/install-local.sh
set -euo pipefail
cd "$(dirname "$0")/.."
START=$SECONDS

echo "==> 변경 영향 검사 (기준: HEAD + 작업본)"
bash scripts/impact.sh --run HEAD

echo "==> 빌드 ($(uname -m)만)"
HWHISPER_ARCHS="$(uname -m)" bash scripts/make-app.sh >/dev/null

echo "==> 앱 재실행"
LOG="$HOME/Library/Logs/Hwhisper.log"
# Relaunching quits the user's app: never mid-dictation (함정 41). The last
# real (non-[test]) state line must be idle.
LAST_STATE=$(grep -a "state:" "$LOG" | grep -v "\[test\]" | tail -1 || true)
case "$LAST_STATE" in
  *"→ idle"|"") ;;
  *) echo "✗ 앱이 작업 중입니다(${LAST_STATE##* → }) — 받아쓰기가 끝난 뒤 다시 실행하세요" >&2; exit 1 ;;
esac
BEFORE=$(wc -l < "$LOG")
APP=/Applications/Hwhisper.app
RUNNING="Hwhisper.app/Contents/MacOS/Hwhisper"   # either the old dist/ copy or $APP
osascript -e 'quit app id "com.hminn.hwhisper"' >/dev/null 2>&1 || true
for _ in $(seq 1 20); do pgrep -f "$RUNNING" >/dev/null || break; sleep 0.25; done
pkill -f "$RUNNING" 2>/dev/null || true
rm -rf "$APP"
ditto dist/Hwhisper.app "$APP"
rm -rf dist/Hwhisper.app
open -g "$APP"   # -g: launch without bringing anything to the front
for _ in $(seq 1 20); do
  LINE=$(tail -n +$((BEFORE + 1)) "$LOG" | grep -a "=== launch (version" | tail -1 || true)
  [ -n "$LINE" ] && break; sleep 0.25
done
[ -n "${LINE:-}" ] || { echo "✗ 재실행 로그를 찾지 못했습니다" >&2; exit 1; }
echo "    ${LINE#*] }"
# The one behaviour every build must keep: the hotkey is armed. Test runs
# deliberately skip arming it, so check the real app did.
for _ in $(seq 1 20); do
  HK=$(tail -n +$((BEFORE + 1)) "$LOG" | grep -a "hotkey mode active" | tail -1 || true)
  [ -n "$HK" ] && break; sleep 0.25
done
[ -n "${HK:-}" ] || { echo "✗ 단축키가 활성화되지 않았습니다 — 로그 확인" >&2; exit 1; }
echo "    ${HK#*] }"
echo "==> 완료 ($((SECONDS - START))s) — 이 맥에만 적용됨. 다른 기기는 릴리스 때."
