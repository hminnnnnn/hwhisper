#!/usr/bin/env bash
#
# Change impact: which checks a change actually needs.
#
# Every check below guards a specific set of files. Running all of them on
# every release cost ~7 minutes, almost all of it the live-API refinement gate
# (34 cases × best-of-3 × 2 providers, Gemini paced under its free 15 RPM) —
# even for a release that only touched the history tab, which the gate never
# exercises. This maps changed files to the checks that cover them.
#
# Usage:
#   bash scripts/impact.sh [base]          list changed files and the checks they need
#   bash scripts/impact.sh --run [base]    also run the selected offline checks (seconds)
#   bash scripts/impact.sh --audit         fail if any tracked source file is in no mapping
#   bash scripts/impact.sh --gate-needed [base]
#                                          exit 0 if the live gate must run, 1 if not
#
# base defaults to the latest release tag. Uncommitted and untracked files count.
#
# The live gate is never skipped because it is slow — only because its inputs
# are byte-identical to the last release, which shipped only after the gate
# passed on them (release.sh aborts otherwise). It still runs when:
#   - any file it exercises changed (GATE_INPUTS), or
#   - the last release is older than GATE_MAX_AGE_DAYS: models are server-side
#     and drift or retire without any change here (pitfall 5), or
#   - HWHISPER_FULL_GATE=1.

set -euo pipefail
cd "$(dirname "$0")/.."

# Files the live refinement gate exercises (RefineSuite drives
# OpenAICompatibleRefiner directly; TextRefiner holds the shared types).
GATE_INPUTS=(
  Sources/HwhisperCore/OpenAICompatibleRefiner.swift
  Sources/HwhisperCore/TextRefiner.swift
  Sources/HwhisperEval/RefineSuite.swift
  Sources/HwhisperEval/main.swift
  scripts/release-gate.sh
  Package.swift
  Package.resolved
)
GATE_MAX_AGE_DAYS=14

MODE=list
case "${1:-}" in
  --run) MODE=run; shift ;;
  --gate-needed) MODE=gate; shift ;;
  --audit) MODE=audit; shift ;;
esac
BASE="${1:-$(git describe --tags --abbrev=0)}"

changed_files() {
  { git diff --name-only "$BASE" --
    git ls-files --others --exclude-standard -- Sources scripts Package.swift
  } | sort -u
}

# path → space-separated checks. Order matters only for readability.
checks_for() {
  case "$1" in
    Sources/HwhisperCore/OpenAICompatibleRefiner.swift) echo "gate hygiene" ;;
    Sources/HwhisperCore/TextRefiner.swift)             echo "gate hygiene failover" ;;
    Sources/HwhisperCore/RefinementFailover.swift|Sources/HwhisperCore/ProviderHealth.swift) echo "failover" ;;
    Sources/HwhisperMac/RefinementFailureText.swift)    echo "usage" ;;
    Sources/HwhisperEval/FailoverTest.swift)            echo "failover" ;;
    Sources/HwhisperEval/RefineSuite.swift|Sources/HwhisperEval/main.swift|scripts/release-gate.sh) echo "gate" ;;
    scripts/refine-hygiene*)                            echo "hygiene" ;;
    Package.swift|Package.resolved)                     echo "gate failover hotkey usage history home" ;;
    Sources/HwhisperCore/RefinementUsage.swift)         echo "usage" ;;
    Sources/HwhisperMac/UsageMonitor.swift|Sources/HwhisperMac/UsageViews.swift|Sources/HwhisperMac/UsageSelfTest.swift) echo "usage" ;;
    Sources/HwhisperMac/SingleKeyHotkey.swift|Sources/HwhisperMac/GlobalHotkey.swift) echo "hotkey" ;;
    Sources/HwhisperCore/SQLiteHistoryStore.swift|Sources/HwhisperCore/HistoryStore.swift) echo "history home" ;;
    Sources/HwhisperMac/HomeView.swift)                 echo "home" ;;
    # No automatic check beyond the build: either no hook can exercise them
    # without a mic, a hotkey or a paste (pipeline/insertion — 함정 1, 39), or
    # they are views checked by eye with a capture hook (see visual_hint).
    Sources/HwhisperCore/AppleSpeechRecognizer.swift|Sources/HwhisperCore/AudioPipeline.swift|\
    Sources/HwhisperCore/PersonalDictionary.swift|Sources/HwhisperCore/PipelineOrchestrator.swift|\
    Sources/HwhisperCore/SpeechRecognizer.swift|Sources/HwhisperCore/VAD.swift|\
    Sources/HwhisperCore/WhisperKitRecognizer.swift|\
    Sources/HwhisperMac/AppDelegate.swift|Sources/HwhisperMac/AgentDriver.swift|Sources/HwhisperMac/AppNameResolver.swift|\
    Sources/HwhisperMac/AudioCapture.swift|Sources/HwhisperMac/BrandTheme.swift|Sources/HwhisperMac/LaunchAtLogin.swift|\
    Sources/HwhisperMac/CredentialStore.swift|Sources/HwhisperMac/KeychainHelper.swift|\
    Sources/HwhisperMac/Logging.swift|Sources/HwhisperMac/main.swift|Sources/HwhisperMac/MainWindow.swift|\
    Sources/HwhisperMac/OnboardingWindow.swift|Sources/HwhisperMac/RecordingIndicator.swift|\
    Sources/HwhisperMac/RefinementSettings.swift|Sources/HwhisperMac/SettingsWindow.swift|\
    Sources/HwhisperMac/StatusMenu.swift|Sources/HwhisperMac/WelcomeWindow.swift|\
    Sources/HwhisperMac/Insertion/*|\
    Sources/HwhisperEval/Fixtures.swift|Sources/HwhisperEval/RefineBatch.swift|\
    Sources/HwhisperEval/RSSSampler.swift|Sources/HwhisperEval/TextMetrics.swift|\
    Sources/HwhisperEval/WavLoader.swift)               echo "" ;;
    Sources/*)                                          echo "UNMAPPED" ;;
    *)                                                  echo "" ;;
  esac
}

# Views have no assertion-style test; a window capture is the check. Listed,
# not run: someone has to look at the picture.
visual_hint() {
  case "$1" in
    Sources/HwhisperMac/MainWindow.swift)      echo "bash scripts/shoot.sh out.png --test-history-cards" ;;
    Sources/HwhisperMac/StatusMenu.swift)      echo "bash scripts/shoot.sh out.png --test-status-icon recording --test-status-menu-views" ;;
    Sources/HwhisperMac/HomeView.swift)        echo "bash scripts/shoot.sh out.png --open-main --open-section home" ;;
    Sources/HwhisperMac/UsageViews.swift)      echo "bash scripts/shoot.sh out.png --test-usage-views" ;;
    Sources/HwhisperMac/RecordingIndicator.swift) echo "bash scripts/shoot.sh out.png --test-indicator" ;;
    Sources/HwhisperMac/OnboardingWindow.swift) echo "bash scripts/shoot.sh out.png --open-onboarding" ;;
    Sources/HwhisperMac/SettingsWindow.swift)  echo "bash scripts/shoot.sh out.png --open-main --open-section settings" ;;
  esac
}

gate_inputs_changed() {
  [ -n "$(git diff --name-only "$BASE" -- "${GATE_INPUTS[@]}")" ]
}

release_age_days() {
  local then now
  then=$(git log -1 --format=%ct "$BASE")
  now=$(date +%s)
  echo $(( (now - then) / 86400 ))
}

gate_reason() {   # prints why the gate must run; empty = not needed
  if [ "${HWHISPER_FULL_GATE:-0}" = 1 ]; then echo "HWHISPER_FULL_GATE=1"; return; fi
  if gate_inputs_changed; then
    echo "정제 경로 파일 변경: $(git diff --name-only "$BASE" -- "${GATE_INPUTS[@]}" | tr '\n' ' ')"; return
  fi
  local age; age=$(release_age_days)
  if [ "$age" -gt "$GATE_MAX_AGE_DAYS" ]; then
    echo "마지막 릴리스($BASE)가 ${age}일 전 — 모델은 서버 쪽에서 바뀌므로 ${GATE_MAX_AGE_DAYS}일마다 재검증"; return
  fi
  return 0
}

if [ "$MODE" = audit ]; then
  MISSING=0
  while IFS= read -r f; do
    if [ "$(checks_for "$f")" = UNMAPPED ]; then echo "UNMAPPED $f"; MISSING=1; fi
  done < <(git ls-files Sources; git ls-files --others --exclude-standard Sources)
  [ $MISSING = 0 ] && echo "매핑 감사: 모든 소스 파일이 검사 또는 빌드 전용으로 분류됨"
  exit $((MISSING * 2))
fi

FILES="$(changed_files)"
CHECKS=""
UNMAPPED=()
VISUAL=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  c="$(checks_for "$f")"
  if [ "$c" = UNMAPPED ]; then UNMAPPED+=("$f"); continue; fi
  CHECKS="$CHECKS $c"
  v="$(visual_hint "$f")"; [ -n "$v" ] && VISUAL+=("$v")
done <<< "$FILES"
REASON="$(gate_reason)"
[ -n "$REASON" ] && CHECKS="$CHECKS gate"
OFFLINE="$(echo "$CHECKS" | tr ' ' '\n' | { grep -v -e '^$' -e '^gate$' || true; } | sort -u | tr '\n' ' ')"

if [ "$MODE" = gate ]; then
  if [ -n "$REASON" ]; then echo "$REASON"; exit 0; fi
  echo "정제 경로 파일이 $BASE 이후 그대로이고 ${GATE_MAX_AGE_DAYS}일 이내 — $BASE 릴리스 때 통과한 게이트가 유효"
  exit 1
fi

echo "기준: $BASE"
echo "변경 파일:"
if [ -n "$FILES" ]; then echo "$FILES" | sed 's/^/  /'; else echo "  (없음)"; fi
if [ -n "$REASON" ]; then echo "라이브 게이트: 필요 — $REASON"; else echo "라이브 게이트: 불필요 (정제 경로 무변경, ${GATE_MAX_AGE_DAYS}일 이내)"; fi
echo "오프라인 검사: ${OFFLINE:-(없음 — 빌드만)}"
if [ ${#VISUAL[@]} -gt 0 ]; then
  echo "눈으로 확인 (자동 실행 안 함):"; printf '%s\n' "${VISUAL[@]}" | sort -u | sed 's/^/  /'
fi
if [ ${#UNMAPPED[@]} -gt 0 ]; then
  echo "✗ 매핑에 없는 소스 파일 — scripts/impact.sh의 checks_for에 검사 또는 빌드 전용으로 추가하세요:" >&2
  printf '  %s\n' "${UNMAPPED[@]}" >&2
  exit 2
fi

[ "$MODE" = run ] || exit 0
[ -n "$OFFLINE" ] || exit 0

# ------------------------------------------------------------ offline checks
# Each is a deterministic test hook: no network (except hygiene's one real
# call), no synthetic keys, no insertion — safe on a Mac in use.
swift build >/dev/null
swift build --product HwhisperEval >/dev/null
FAILED=()
run_hook() { # name, command...
  local name=$1; shift
  local start=$SECONDS
  if "$@" >/dev/null 2>&1; then
    printf '  ✓ %-9s %ss\n' "$name" $((SECONDS - start))
  else
    printf '  ✗ %-9s (rerun: %s)\n' "$name" "$*"; FAILED+=("$name")
  fi
}
for c in $OFFLINE; do
  case "$c" in
    failover) run_hook failover .build/debug/HwhisperEval --refine-failover-test ;;
    hygiene)  run_hook hygiene bash scripts/refine-hygiene-test.sh ;;
    hotkey)   run_hook hotkey .build/debug/HwhisperMac --test-hotkey-clock ;;
    usage)    run_hook usage .build/debug/HwhisperMac --test-usage -onboardingCompleted YES ;;
    history)  run_hook history .build/debug/HwhisperMac --test-history-aggregate ;;
    home)     run_hook home .build/debug/HwhisperMac --test-home-stats ;;
  esac
done
[ ${#FAILED[@]} -eq 0 ] || { echo "오프라인 검사 실패: ${FAILED[*]}" >&2; exit 1; }
