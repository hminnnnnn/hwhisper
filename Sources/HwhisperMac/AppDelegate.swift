import AppKit
import SwiftUI
import ApplicationServices
import AVFoundation
import Combine
import Foundation
import HwhisperCore
import UserNotifications

/// Token counts reported by refiner responses during the refinement in
/// flight. One instance lives for the app's lifetime because refiners are
/// cached across dictations (`sharedRefiner`) and their `usageLog` closures
/// outlive any single job; the pipeline resets it at the start of each job
/// (refinement runs one job at a time).
final class RefinementUsageTally: @unchecked Sendable {
    private let lock = NSLock()
    private var prompt = 0, completion = 0, responses = 0
    func reset() { lock.lock(); prompt = 0; completion = 0; responses = 0; lock.unlock() }
    func add(_ p: Int, _ c: Int) { lock.lock(); prompt += p; completion += c; responses += 1; lock.unlock() }
    var snapshot: (prompt: Int, completion: Int, responses: Int) {
        lock.lock(); defer { lock.unlock() }
        return (prompt, completion, responses)
    }
}

/// Menubar app shell (§4): wires the global hotkey, mic capture, the B1
/// (Apple SpeechTranscriber) engine, and `TextInserter` into the dictation
/// loop. State-machine ownership (§3.1: idle→listening→transcribing→
/// refining→inserting→restoring→idle, single-flight queueing, cancel path)
/// lives in `HwhisperCore.PipelineActor`; this delegate is the UI adapter —
/// it drives the actor and mirrors its transitions onto the menu bar
/// icon/indicator/log, but owns no pipeline state of its own beyond
/// "is the mic currently capturing" (`isCapturing`), which is inherently
/// platform-specific (AVAudioEngine lifecycle).
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let idleIcon = StatusIcon.idle
    private static let recordingIcon = StatusIcon.recording
    private static let successIcon = StatusIcon.success
    private static let failureIcon = StatusIcon.failure
    private static let transcribingIcon = StatusIcon.transcribing
    private static let refiningIcon = StatusIcon.refining
    /// §3.1 cancel path: a second hotkey tap this soon after the recording
    /// started is treated as "cancel", not "stop and process" — a
    /// deliberately simple gesture (no separate key binding) since a real
    /// utterance essentially never finishes inside this window.
    private static let cancelTapWindow: TimeInterval = 0.4
    /// Guided recording duration (Typeless-style). The user speaks FREELY for
    /// `recordingGracePeriod`; only if they're still going past that point does
    /// a `recordingFinalWindow` countdown begin with an on-pill notice ("N초 후
    /// 음성 입력이 종료됩니다"), then a hard stop. Audio up to the cutoff is
    /// still transcribed + refined — nothing is discarded, and the whole
    /// transcript stays within a single coherent refinement call (no
    /// context-splitting chunking).
    ///
    /// Sizing: measured refinement output for Korean is ~0.46 tokens/char
    /// (Gemini 3.1 real E2E, HwhisperEval --refine-test), so the 8192-token
    /// ceiling only bites around ~16,000 chars (~1 hour of speech) — tokens are
    /// NOT the real limit; latency, coherence, and editing risk are. So the cap
    /// is set for UX, generously: 240s free speech + a 60s final window ⇒ 300s
    /// (5 min) total. At the 2.9-6.5 chars/s range measured across this app's
    /// own history that is ~870-1,940 chars → still only ~400-900 output tokens
    /// (~11% of the ceiling).
    ///
    /// Raised from 180+60 (240s) at user request — "가끔 시간이 조금 부족하다".
    /// Raised again to 540+60 (600s, 2026-12-17): on that day 4 of 8
    /// dictations ran into the 300s stop (5 of the 303 before 12-08), i.e.
    /// long monologues were being cut and split in two. A 613s TTS fixture
    /// through `AppleSpeechRecognizer` kept every numbered sentence in both
    /// halves (pitfall 24's chunked input), and the fastest real speech here
    /// (~6 chars/s) gives ~3,600 chars — inside `chunkCharBudget`.
    /// Safe to do only because the transcriber no longer loses the start of
    /// long recordings (see `AppleSpeechRecognizer.inputChunkSeconds`); before
    /// that fix, raising this cap would have *increased* silent data loss.
    ///
    /// `OpenAICompatibleRefiner.chunkCharBudget` was raised to 2,400 (v0.2.13)
    /// to match this cap, so a full 300s dictation refines in one call and an
    /// enumeration spanning the whole recording keeps continuous numbering.
    /// Chunking now only engages above ~2,400 chars, which simulation puts
    /// beyond the worst realistic 5-minute transcript.
    private static let recordingGracePeriod: TimeInterval = 540
    private static let recordingFinalWindow: TimeInterval = 60
    private static var recordingMaxDuration: TimeInterval { recordingGracePeriod + recordingFinalWindow }
    private static let notificationAuthorizationRequestedKey = "notificationAuthorizationRequested"
    private static let keychainMigrationAttemptedKey = "keychainMigrationAttempted"

    private var statusItem: NSStatusItem?
    /// The menu's usage rows. NSMenu sizes a custom view once, when it opens,
    /// and ignores later frame changes while open — so the frame must already
    /// fit the current rows before the menu appears (2026-12-08: rows filled
    /// in after launch overflowed a frame sized for the empty state, clipping
    /// the heading and the first row).
    private var usageMenuHost: NSHostingView<UsageMenuView>?
    private var usageRowsObserver: AnyCancellable?
    /// Status card at the top of the menu (state, hotkey hint, stop/cancel
    /// while recording, last error, most recent dictation).
    private lazy var statusMenuModel = StatusMenuModel(recordingLimit: Int(Self.recordingMaxDuration))
    private var statusHeaderHost: NSHostingView<StatusMenuHeaderView>?
    private var statusHeaderObserver: AnyCancellable?
    private var statusRenderer: StatusItemRenderer?
    /// Ticks the card's recording clock while the menu is open.
    private var menuClockTimer: Timer?
    /// The processing lane's latest state (transcribing/refining), kept even
    /// while a recording owns the icon so cancel/stop can fall back to it.
    private var processingIcon: StatusIcon?
    private var lastLoadedRecentID: UUID?
    private var historyRecordObserver: NSObjectProtocol?
    private var historyDeleteObserver: NSObjectProtocol?
    private var iconResetWorkItem: DispatchWorkItem?
    private let audioCapture = AudioCapture()
    private let textInserter = TextInserter()
    private let recordingIndicator = RecordingIndicatorController()
    private let settingsWindowController = SettingsWindowController()
    private lazy var welcomeWindowController = WelcomeWindowController(settingsWindowController: settingsWindowController)
    private lazy var onboardingWindowController = OnboardingWindowController(onFinish: { [weak self] in
        self?.mainWindowController.show()
    })
    /// Dictation history, shared by the pipeline (writer) and the main
    /// window (reader). Same owner-only App Support directory as
    /// `CredentialStore`.
    private let historyStore = SQLiteHistoryStore(
        databaseURL: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hwhisper/history.sqlite3")
    )
    /// Refinement usage ledger (token counts per dictation, no text) — feeds
    /// the usage card, the main-window footer, and the menu-bar summary.
    let usageStore = RefinementUsageStore(
        databaseURL: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hwhisper/usage.sqlite3")
    )
    private let usageTally = RefinementUsageTally()
    /// Transport-level ceiling for every refiner's URLSession; the per-attempt
    /// bound (RefinementLatency) is what actually cuts a hung call.
    /// 180s, not 120s: a 10-minute transcript (~4,800 chars) gives terra a
    /// final-attempt bound of 3×40+5 = 125s, which a 120s transport cap would
    /// silently undercut (pitfall 38).
    static let refinerTransportTimeout: TimeInterval = 180
    var usagePreviewWindow: NSWindow?
    /// Personal dictionary (§3 N-3 triple defense) — read fresh from the
    /// shared actor at each dictation so UI edits apply to the very next
    /// utterance without any invalidation plumbing.
    private let personalDictionary = FilePersonalDictionary(
        fileURL: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hwhisper/dictionary.json")
    )
    private lazy var mainWindowController = MainWindowController(
        historyStore: historyStore,
        personalDictionary: personalDictionary
    )
    private let pipelineActor = PipelineActor()
    /// B2 fallback engine for macOS < 26 (no Apple `SpeechTranscriber`).
    /// Persistent — its underlying WhisperKit model is ~600MB and takes
    /// seconds-to-minutes to load, so it must be created once and reused,
    /// never per-job (unlike the cheap `AppleSpeechRecognizer`).
    private let whisperKitRecognizer = WhisperKitRecognizer()
    /// Flips true after the first successful WhisperKit transcription, so the
    /// one-time "downloading model" notice only shows before the first use.
    private var hasUsedWhisperKit = false
    private var captureSnapshot: TargetContextSnapshot?
    private var isCapturing = false
    /// Monotonic — the cancel-tap window and the 300s auto-stop measure the
    /// user's real elapsed time, so they must not be read from the wall
    /// clock in a handler: `Date()` measures "user interval + app scheduling
    /// lag" and steps under NTP correction after wake (함정 27 — the monitor
    /// layer was fixed to `event.timestamp` in v0.2.16; these two sibling
    /// measurements had kept the old bug class).
    private var captureStartedAt: ContinuousClock.Instant?
    /// Ticks once a second while recording to drive the countdown warning and
    /// the hard auto-stop (see `startRecordingLimitTimer`). Invalidated by
    /// every path that ends a recording.
    private var recordingLimitTimer: Timer?
    /// Polls `audioCapture.currentLevel()` at ~12Hz (the old tap-driven
    /// cadence) to animate the indicator's waveform while recording. A timer
    /// on the main actor replaces the old per-buffer callback, which created
    /// a `Task { @MainActor }` on the realtime audio thread for every tap
    /// buffer (함정 21's forbidden shape, plus an allocation on a realtime
    /// thread). Invalidated by every path that ends a recording.
    private var levelMeterTimer: Timer?
    /// Set once notifications are confirmed denied, so `postNotification`
    /// logs the "skipping" fact exactly once instead of on every call.
    private var hasLoggedNotificationsDenied = false
    private lazy var singleKeyHotkeyMonitor = SingleKeyHotkeyMonitor { [weak self] in
        self?.handleHotkeyToggle()
    }
    private var hotkeyModeObserver: NSObjectProtocol?
    /// Keeps the app out of App Nap. hwhisper is `LSUIElement` and spends most
    /// of its life doing nothing, which makes it a prime nap candidate — but
    /// its whole job is to answer a global hotkey instantly, and a napped app's
    /// main thread is throttled enough to delay (or drop) the very key events
    /// it exists to observe. `.userInitiatedAllowingIdleSystemSleep` opts out
    /// of nap without holding the *system* awake, so the Mac still sleeps
    /// normally. Held for the process lifetime; releasing it re-enables nap.
    private var appNapToken: NSObjectProtocol?
    /// Re-arms the global hotkey monitors after the machine wakes. The event
    /// taps behind `NSEvent.addGlobalMonitorForEvents` can stop delivering
    /// across a sleep/wake cycle, and nothing else in the app would ever notice
    /// — before this, the only recovery was quitting and relaunching.
    private var wakeObservers: [NSObjectProtocol] = []
    /// Input Monitoring is requested at most once per launch — see `applyHotkeyMode`.
    private var hasRequestedInputMonitoring = false
    /// Provider rawValue → API key, so the file read happens at most once
    /// per provider per run. Cleared when the key is re-saved.
    private var apiKeyCache: [String: String] = [:]
    private var apiKeyObserver: NSObjectProtocol?
    /// Reused across dictations so the TLS connection pool survives: a fresh
    /// `URLSession` per dictation paid DNS + TCP + TLS (~100-300ms) at the
    /// head of every refine, and the discarded sessions were never
    /// invalidated (2026-08 audit). Rebuilt only when the config changes.
    private var cachedRefiner: (key: String, refiner: OpenAICompatibleRefiner)?

    /// Resolves the API key for `provider` — a read of `CredentialStore`'s
    /// small owner-only JSON file, moved off the main actor. The elaborate
    /// detached-task + 3s-poll machinery that used to live here guarded a
    /// Keychain `SecItemCopyMatching` that could block on a TCC prompt
    /// (함정 3); credentials moved to a plain file long since, and the
    /// poll's sleep-before-first-check charged every launch's first
    /// dictation a guaranteed ≥100ms for a hazard that no longer exists
    /// (2026-08 audit). The one-time keychain *migration* path still uses
    /// only the non-blocking `readWithoutPrompt`.
    private func fetchAPIKey(for provider: RefinerProvider) async -> String? {
        guard provider.requiresAPIKey else { return "" }
        if let cached = apiKeyCache[provider.rawValue] { return cached }
        let key = await Task.detached(priority: .userInitiated) {
            RefinementSettings.apiKey(for: provider)
        }.value
        guard let key, !key.isEmpty else { return nil }
        apiKeyCache[provider.rawValue] = key
        return key
    }

    private func sharedRefiner(for config: OpenAICompatibleRefinerConfig) -> OpenAICompatibleRefiner {
        let key = "\(config.endpoint.absoluteString)|\(config.model)|\(config.apiKey ?? "")|\(config.timeout)|\(config.style.rawValue)"
        if let cachedRefiner, cachedRefiner.key == key { return cachedRefiner.refiner }
        let fresh = OpenAICompatibleRefiner(config: config)
        cachedRefiner = (key, fresh)
        return fresh
    }

    /// One-time startup migration off the Keychain (§ bugfix: repeated
    /// "Always Allow" prompts — see `KeychainHelper`'s and
    /// `CredentialStore`'s doc comments for the root cause). Runs at most
    /// once per install (`keychainMigrationAttemptedKey`); for each
    /// provider that needs a key and doesn't already have one in
    /// `CredentialStore`, tries a **non-blocking, no-prompt** Keychain read
    /// (`KeychainHelper.readWithoutPrompt`) and, if it succeeds, copies the
    /// key into `CredentialStore` and deletes the Keychain item so it can
    /// never trigger a prompt again.
    ///
    /// If the read is blocked (`errSecInteractionNotAllowed` — the very
    /// prompt this migration exists to avoid), migration is skipped for
    /// that provider without ever showing UI: refinement's existing
    /// "API key unavailable" raw-text fallback already covers the gap, and
    /// the log line below tells the user (or a developer reading the log)
    /// that re-entering the key once in Settings finishes the migration.
    private func migrateKeychainCredentialsIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: Self.keychainMigrationAttemptedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.keychainMigrationAttemptedKey)

        for provider in RefinerProvider.allCases where provider.requiresAPIKey {
            guard CredentialStore.read(account: provider.rawValue) == nil else { continue }
            guard let key = KeychainHelper.readWithoutPrompt(account: provider.rawValue), !key.isEmpty else {
                HwhisperLog.log("keychain migration: no unprompted key available for provider \(provider.rawValue) — re-enter the API key in Settings if refinement was previously configured")
                continue
            }
            CredentialStore.save(key, account: provider.rawValue)
            KeychainHelper.delete(account: provider.rawValue)
            HwhisperLog.log("keychain migration: moved API key for provider \(provider.rawValue) from Keychain to CredentialStore")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 첫 로그보다 먼저 켜야 이 실행의 모든 줄에 표식이 붙는다. 합성 실행이
        // 운영 로그의 진단 신호를 오염시키면 회귀 감지 자체가 무력해진다.
        HwhisperLog.isTestRun = ProcessInfo.processInfo.arguments.contains { $0.hasPrefix("--test-") || $0 == "--agent" }
        HwhisperLog.logLaunchHeader()
        // Headless UI driver for agents (AgentDriver.swift): no menu-bar item,
        // no hotkeys, no pipeline — only an invisible window driven over stdin.
        if ProcessInfo.processInfo.arguments.contains("--agent") {
            NSApp.setActivationPolicy(.accessory)
            AppTheme.apply()
            AgentDriver.shared.start()
            return
        }
        migrateKeychainCredentialsIfNeeded()
        UsageMonitor.shared.start(store: usageStore)
        NSApp.setActivationPolicy(.accessory)
        AppTheme.apply()   // 저장된 화면 테마(다크/라이트)를 창 표시 전에 반영
        installStandardMenu()
        setUpStatusItem()
        LaunchAtLogin.applyDefaultIfNeeded()

        pipelineActor.onTransition = { old, new in
            HwhisperLog.log("state: \(old) → \(new)")
        }

        // Test runs never arm the global hotkeys: they run while the user's
        // installed app is up (a release runs the offline hooks on a Mac in
        // use), and an armed second instance would also answer a right-⌘ tap
        // — start the mic and paste (함정 1). No `--test-*` hook needs them;
        // `--test-hotkey-clock` drives its own monitor.
        let armsHotkeys = !HwhisperLog.isTestRun
        GlobalHotkey.registerDefaultIfUnset()
        if armsHotkeys {
            GlobalHotkey.onToggle { [weak self] in
                self?.handleHotkeyToggle()
            }
        } else {
            HwhisperLog.log("test run: global hotkeys not armed")
        }

        apiKeyObserver = NotificationCenter.default.addObserver(
            forName: .refinementAPIKeyDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.apiKeyCache.removeAll() }
        }

        if armsHotkeys {
            beginHotkeyResponsivenessActivity()

            applyHotkeyMode()
            hotkeyModeObserver = NotificationCenter.default.addObserver(
                forName: .hotkeyModeDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.applyHotkeyMode() }
            }
            observeWakeToReArmHotkey()
        }

        // Inline X on the indicator → cancel the in-progress recording
        // immediately (any time during listening, not just the double-tap
        // window). No transcription, no message — the clean cancel users
        // asked for.
        recordingIndicator.onCancel = { [weak self] in
            self?.cancelCapture()
        }

        let micGranted = AVAudioApplication.shared.recordPermission == .granted
        let accessibilityGranted = AXIsProcessTrusted()
        let allPermissionsGranted = micGranted && accessibilityGranted

        // §4 permission-awareness fix: only ask for microphone permission if
        // it isn't already granted — repeatedly invoking the request API
        // once granted is harmless to macOS itself, but skipping it entirely
        // makes the "no repeat requests once granted" contract explicit and
        // observable in the log.
        if !micGranted {
            Task {
                let granted = await AudioCapture.requestMicrophonePermission()
                if !granted {
                    HwhisperLog.log("microphone permission not granted; grant it in System Settings > Privacy & Security > Microphone, then relaunch.")
                }
            }
        }

        // Without requesting authorization, `UNUserNotificationCenter.add`
        // silently refuses every notification (confirmed via live
        // diagnosis) — so `postNotification` below, and `TextInserter`'s
        // own `SystemInsertionNotifier`, could never actually reach the
        // user even though the code calling them "succeeds". This request
        // is what makes those notifications real instead of no-ops.
        //
        // Only ever requested once per install (UserDefaults flag): once the
        // user has answered the system prompt (granted OR denied), asking
        // again on every launch just logs the same
        // "notification authorization request failed" line forever without
        // ever re-prompting the user (macOS never shows the dialog twice) —
        // the floating indicator already covers denied-state feedback, so
        // repeating the request buys nothing and only pollutes the log.
        // UserNotifications hard-crashes ("bundleProxyForCurrentProcess is
        // nil") when running as a bare SwiftPM binary outside an .app
        // bundle (dev loop) — guard every UNUserNotificationCenter touch.
        if Bundle.main.bundleIdentifier != nil {
            if !UserDefaults.standard.bool(forKey: Self.notificationAuthorizationRequestedKey) {
                Task {
                    do {
                        _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                    } catch {
                        HwhisperLog.log("notification authorization request failed: \(error)")
                    }
                    UserDefaults.standard.set(true, forKey: Self.notificationAuthorizationRequestedKey)
                }
            }
        } else {
            HwhisperLog.log("running unbundled (dev); notifications disabled")
        }

        // §D2: a stranger's very first launch gets the multi-step onboarding
        // wizard (value prop → permissions → hotkey → refinement choice →
        // done) instead of the permission-only welcome window. Once
        // onboarding has run (or been skipped) at least once, fall back to
        // the old "please grant permission" re-prompt so a later permission
        // regression is still surfaced — never both at once.
        let arguments = ProcessInfo.processInfo.arguments
        let forceOnboarding = arguments.contains("--open-onboarding")
        let activateOnboarding = !arguments.contains("--no-activate")
        let onboardingCompleted = UserDefaults.standard.bool(forKey: OnboardingView.completedDefaultsKey)

        if forceOnboarding {
            // Test hook: `--onboarding-page N` jumps to a page for screenshot
            // verification (e.g. the finish page's theme toggle).
            var onboardingPage = 0
            if let idx = arguments.firstIndex(of: "--onboarding-page"),
               idx + 1 < arguments.count, let n = Int(arguments[idx + 1]) {
                onboardingPage = n
            }
            onboardingWindowController.show(activate: activateOnboarding, initialPage: onboardingPage)
        } else if !onboardingCompleted {
            onboardingWindowController.show()
        } else if !allPermissionsGranted && !UserDefaults.standard.bool(forKey: WelcomeView.hideOnLaunchDefaultsKey) {
            // §4 permission-awareness fix: a user who already granted Mic +
            // Accessibility must never see a "please grant permission"
            // welcome window again — that repeated-prompt UX was itself
            // part of the reported bug. Only auto-show when something is
            // actually missing (still respecting the user's explicit
            // "don't show" preference).
            welcomeWindowController.show()
        }

        // Test-only hook: lets an external harness drive the Settings window
        // (e.g. to verify ⌘V paste in its text fields) without a real click
        // on the (Dock-less, `.accessory`) status item menu.
        if arguments.contains("--open-settings") {
            settingsWindowController.show()
        }
        if arguments.contains("--open-main") {
            // Optional section: `--open-main --open-section dictionary`.
            // `--no-activate` keeps focus on the current frontmost app
            // (visual-verification hook — see MainWindowController.show).
            var section: String?
            if let flagIndex = arguments.firstIndex(of: "--open-section"), flagIndex + 1 < arguments.count {
                section = arguments[flagIndex + 1]
            }
            mainWindowController.show(section: section, activate: !arguments.contains("--no-activate"))
        }

        // Test-only hook: shows the recording indicator in its "listening"
        // state (with the inline X) WITHOUT starting a real capture, so the
        // cancel affordance can be verified visually without synthesizing a
        // global hotkey or playing audio (both unsafe when a messenger/
        // meeting is frontmost). Feeds a slow fake level so the waveform is
        // non-flat in the screenshot.
        if arguments.contains("--test-indicator") {
            recordingIndicator.showListening()
            recordingIndicator.updateLevel(0.6)
        }
        // Test-only: exercises the single-key tap detector against fabricated
        // press/release events. Covers the regression that made the hotkey
        // "need pressing several times" after the app had been idle: the
        // detector used to time the tap with `Date()` read at handler entry,
        // which measures app-processing latency rather than how long the key
        // was actually down. Uses no global monitor and no synthesized system
        // events, so it is safe to run with anything frontmost.
        if arguments.contains("--test-hotkey-clock") {
            runHotkeyClockTest()
        }
        // Test-only: pins the home tab's week bucketing against a fixed "now"
        // so the trend chart can't silently start dropping or misfiling weeks.
        if arguments.contains("--test-home-stats") {
            runHomeStatsTest()
        }
        // Test-only: usage meter arithmetic (ledger, prices, reset windows, rows).
        if arguments.contains("--test-usage") {
            Task { @MainActor in await UsageSelfTest.run() }
            return
        }
        // Test/capture: the usage card and the menu-bar rows side by side in
        // one window (`bash scripts/shoot.sh out.png --test-usage-views`).
        // Add `--test-provider-out-of-credit` to render OpenAI's "크레딧 없음"
        // alert line (failing since 40 minutes ago) without a real 429.
        if arguments.contains("--test-provider-out-of-credit") {
            // First refusal 40 minutes ago, latest one just now (still cooling down).
            for minutesAgo in [40.0, 1.0] {
                ProviderHealth.shared.recordFailure(provider: RefinerProvider.openai.rawValue, kind: .outOfCredit,
                                                    at: Date().addingTimeInterval(-minutesAgo * 60))
            }
        }
        if arguments.contains("--test-usage-views") {
            showUsagePreviewWindow()
        }
        // Test/capture: the status menu's custom rows (status card + usage)
        // in a plain window, in any `--test-status-icon` state. Unlike
        // `--test-status-menu` this opens no real menu — a real NSMenu takes
        // over the user's mouse and keyboard while it is up (함정 41).
        if arguments.contains("--test-status-menu-views") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.3) { [self] in
                let root = VStack(alignment: .leading, spacing: 0) {
                    StatusMenuHeaderView(model: statusMenuModel)
                    Divider()
                    UsageMenuView()
                }
                .background(.regularMaterial)
                let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400),
                                      styleMask: [.titled], backing: .buffered, defer: false)
                window.title = "status menu (test)"
                let host = NSHostingView(rootView: root)
                window.contentView = host
                window.setContentSize(host.fittingSize)
                window.center()
                usagePreviewWindow = window
                window.orderFrontRegardless()
                HwhisperLog.log("main window shown (status menu views test) number=\(window.windowNumber)")
            }
        }
        // Test/capture: history card states with sample text (no real data).
        if arguments.contains("--test-history-cards") {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 1100),
                                  styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.title = "history cards (test)"
            window.contentView = NSHostingView(rootView: HistoryCardSamples())
            window.center()
            usagePreviewWindow = window
            window.orderFrontRegardless()
            HwhisperLog.log("main window shown (history cards test) number=\(window.windowNumber)")
        }
        // Test-only: draw one menu-bar state without recording or a job
        // (`--test-status-icon idle|recording|transcribing|refining|success|failure`),
        // for window captures of the badge and the menu's status card.
        if let index = arguments.firstIndex(of: "--test-status-icon"), index + 1 < arguments.count {
            let states: [String: StatusIcon] = ["idle": .idle, "recording": .recording, "transcribing": .transcribing,
                                                "refining": .refining, "success": .success, "failure": .failure]
            // After the status item has been laid out (its frame is empty
            // during launch, and the badge is placed from the button bounds).
            if let state = states[arguments[index + 1]] { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                drawStatus(state)
                if state == .recording { statusMenuModel.recordingElapsed = 12 }
                if state == .failure { setLastError("정제 서버가 응답하지 않아 원문을 붙여넣었습니다") }
                // Screen rect (top-left origin) for `screencapture -R`: the
                // status item's window isn't listed under this app's pid.
                if let frame = statusItem?.button?.window?.frame, let screen = NSScreen.screens.first {
                    let top = screen.frame.maxY - frame.maxY
                    HwhisperLog.log("status icon: forced \(arguments[index + 1]) (test) rect=\(Int(frame.minX)),\(Int(top)),\(Int(frame.width)),\(Int(frame.height))")
                }
            } }
        }
        // Test-only: open the real status menu 3s after launch (after the
        // usage rows have loaded — the order that clipped the rows) and close
        // it 5s later, logging the usage view's frame against its content.
        if arguments.contains("--test-status-menu") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, let menu = self.statusItem?.menu else { return }
                let close = Timer(timeInterval: 5, repeats: false) { _ in menu.cancelTracking() }
                RunLoop.main.add(close, forMode: .common)
                let probe = Timer(timeInterval: 1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let view = self?.usageMenuHost else { return }
                        HwhisperLog.log("status menu: usage view frame=\(Int(view.frame.height)) fitting=\(Int(view.fittingSize.height)) rows=\(UsageMonitor.shared.rows.count)")
                        if let header = self?.statusHeaderHost {
                            HwhisperLog.log("status menu: header view frame=\(Int(header.frame.height)) fitting=\(Int(header.fittingSize.height))")
                        }
                    }
                }
                RunLoop.main.add(probe, forMode: .common)
                HwhisperLog.log("status menu: opening (test)")
                self.statusItem?.button?.performClick(nil)
            }
        }
        // Test-only: 히스토리 집계가 행 단위 합계와 어긋나지 않는지 실 DB 사본으로 검사.
        if arguments.contains("--test-history-aggregate") {
            runHistoryAggregateTest()
        }
        // Test-only: cycles the home tab's period the same way the segmented
        // picker does (writing the @AppStorage-backed default from inside the
        // process), so the log shows whether changing the period actually
        // recomputes the figures. Catches the regression where the stats task
        // had no `id` and the numbers froze at whatever loaded first — the
        // titles changed but every period showed identical values.
        // Use with `--open-main --open-section home`.
        if arguments.contains("--test-home-period-cycle") {
            let sequence = ["week", "fourWeeks", "all"]
            for (index, value) in sequence.enumerated() {
                Timer.scheduledTimer(withTimeInterval: 1.5 * Double(index + 1), repeats: false) { _ in
                    MainActor.assumeIsolated {
                        HwhisperLog.log("test: home period → \(value)")
                        UserDefaults.standard.set(value, forKey: "homeStatsPeriod")
                    }
                }
            }
            Timer.scheduledTimer(withTimeInterval: 1.5 * Double(sequence.count + 1), repeats: false) { _ in
                exit(0)
            }
        }
        // Test-only: renders the soft no-speech warning pill (design check
        // without needing a real silent recording).
        if arguments.contains("--test-warning") {
            showNoSpeechWarning()
        }
        // Test-only: renders the "refinement is taking a while" pill (the >4s
        // slow-progress notice) without a real slow refine.
        if arguments.contains("--test-refining-slow") {
            // Long terra-sized refine: phrases rotate, seconds tick, bar fills.
            recordingIndicator.showRefining(expectedSeconds: 12, structured: true)
        }
        // Test-only: the refining pill after the chosen provider was skipped
        // for being out of credit (the reason line, not the generic retry).
        if arguments.contains("--test-refining-rerouted") {
            recordingIndicator.showRefining(expectedSeconds: 3, structured: true)
            recordingIndicator.showRefiningRerouted("OpenAI 크레딧 없음 — \(RefinementFailureText.withRo("Gemini")) 다듬는 중", expectedSeconds: 3)
        }
        // Test-only: renders the listening pill in its guided-duration final
        // window (the "N초 후 음성 입력이 종료됩니다" countdown notice) so the
        // second-line layout/color can be checked without waiting 3 minutes.
        if arguments.contains("--test-countdown") {
            recordingIndicator.showListening()
            recordingIndicator.updateLevel(0.6)
            recordingIndicator.updateCountdown(remaining: 12)
        }
        // Test-only: reproduces the "indicator stops appearing after repeated
        // use" race — show success (auto-hides at 0.9s), then start a new
        // listening state DURING the 0.25s hide fade (~1.0s). If the pill is
        // invisible after this, the alpha-restore bug is present.
        if arguments.contains("--test-indicator-race") {
            recordingIndicator.showSuccess()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.recordingIndicator.showListening()
                self?.recordingIndicator.updateLevel(0.6)
            }
        }
        // Test-only: `--test-pipeline <wav>` injects a WAV straight into the
        // REAL processing path (VAD → engine routing → refinement → history →
        // insertion), i.e. everything `stopCaptureAndEnqueue` would do with a
        // live recording, minus microphone capture and the guided-duration
        // timer. That makes the full chain verifiable without synthesizing a
        // global hotkey or playing audio out loud — both unsafe when a
        // messenger or meeting is frontmost (함정 1).
        //
        // Inherently serial: one app instance owns the hotkey, the mic and the
        // insertion target, so these runs cannot be parallelized at the app
        // level (run HwhisperEval for parallel component checks instead).
        if let flagIndex = arguments.firstIndex(of: "--test-pipeline"), flagIndex + 1 < arguments.count {
            let path = arguments[flagIndex + 1]
            // Let the launch settle so the snapshot sees the intended target
            // app rather than whatever was frontmost mid-launch.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.runTestPipeline(wavPath: path)
            }
        }
    }

    /// Drives one full pipeline pass over a WAV file — see `--test-pipeline`.
    private func runTestPipeline(wavPath: String) {
        guard let buffer = Self.decodeTestWav(path: wavPath) else {
            HwhisperLog.log("test-pipeline: failed to decode \(wavPath)")
            return
        }
        let seconds = buffer.sampleRate > 0 ? Double(buffer.samples.count) / buffer.sampleRate : 0
        HwhisperLog.log("test-pipeline: injecting \(buffer.samples.count) samples @ \(buffer.sampleRate)Hz = \(String(format: "%.1f", seconds))s from \((wavPath as NSString).lastPathComponent)")
        let snapshot = TargetContextSnapshot.capture()
        let jobID = UUID()
        HwhisperLog.log("job \(jobID) queued (test-pipeline)")
        pipelineActor.enqueue(PipelineJob(
            id: jobID,
            run: { [weak self] in await self?.processQueuedJob(buffer: buffer, snapshot: snapshot, enqueuedAt: .now) },
            onDropped: { [weak self] in self?.handleJobDropped(jobID: jobID) }
        ))
    }

    /// Minimal 16-bit PCM WAV reader for `--test-pipeline` fixtures (the shape
    /// `fixtures/generate_fixtures.py` emits: `afconvert -f WAVE -d LEI16@16000
    /// -c 1`). Not a general-purpose decoder — test-only.
    private static func decodeTestWav(path: String) -> PCMBuffer? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), data.count > 44 else { return nil }
        let bytes = [UInt8](data)
        func u32(_ i: Int) -> Int {
            Int(UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
        }
        var index = 12
        var sampleRate = 16000.0
        var channels = 1
        var samples: [Float] = []
        while index + 8 <= bytes.count {
            let id = String(bytes: bytes[index..<index + 4], encoding: .ascii) ?? ""
            let size = u32(index + 4)
            let body = index + 8
            if id == "fmt " {
                channels = Int(UInt16(bytes[body + 2]) | UInt16(bytes[body + 3]) << 8)
                sampleRate = Double(u32(body + 4))
            } else if id == "data" {
                let end = min(body + size, bytes.count)
                samples.reserveCapacity((end - body) / 2)
                var cursor = body
                while cursor + 1 < end {
                    let raw = Int16(bitPattern: UInt16(bytes[cursor]) | UInt16(bytes[cursor + 1]) << 8)
                    samples.append(Float(raw) / 32768.0)
                    cursor += 2
                }
            }
            index = body + size + (size % 2)
        }
        guard !samples.isEmpty else { return nil }
        return PCMBuffer(samples: samples, sampleRate: sampleRate, channelCount: max(channels, 1))
    }

    /// As an `.accessory` (menu-bar-only, no Dock icon) app, this process
    /// never gets AppKit's automatic application menu, which is what
    /// normally wires up standard edit commands (Cut/Copy/Paste/Select
    /// All/Undo/Redo) to every `NSTextField`/`NSSecureField`'s field editor
    /// via the responder chain. Without *some* `NSMenu` installed as
    /// `NSApp.mainMenu`, those key equivalents (⌘V etc.) are never
    /// intercepted at all — they don't even reach the responder chain — so
    /// pasting into the Settings window's API key / model name fields
    /// silently does nothing (reported bug). Installing a menu with the
    /// standard selectors (`cut:`/`copy:`/`paste:`/`selectAll:`/`undo:`/
    /// `redo:`, `target: nil` so AppKit routes them down the responder
    /// chain) restores those shortcuts even though the menu itself is never
    /// visible (no menu bar title) for an accessory app.
    private func installStandardMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(NSMenuItem(title: "Quit hwhisper", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu

        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(undoItem)
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))

        NSApp.mainMenu = mainMenu
    }

    /// Fires when the user reopens the app (Dock/Finder double-click) while
    /// it's already running as a menu-bar-only process. Without this, that
    /// reopen is a total no-op — exactly the "I opened it again and still
    /// nothing happened" recurrence of the original bug report. Reopening
    /// is an explicit user action, so this always shows regardless of
    /// permission state or the "don't show on launch" preference.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Reopening from Dock/Finder now lands on the main app window; the
        // welcome window still takes over when required permissions are
        // missing, since nothing in the main window can fix those.
        if AVAudioApplication.shared.recordPermission == .granted && AXIsProcessTrusted() {
            mainWindowController.show()
        } else {
            welcomeWindowController.show()
        }
        return true
    }

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusRenderer = StatusItemRenderer(button: item.button)

        let menu = NSMenu()
        // Status card: brand mark + what hwhisper is doing now and the next
        // action (hotkey hint; stop/cancel while recording; the last error;
        // the most recent dictation to copy). Replaces the plain name row and
        // the separate "최근 오류" item.
        statusMenuModel.onStop = { [weak self] in
            self?.statusItem?.menu?.cancelTracking()
            HwhisperLog.log("status menu: stop recording")
            self?.stopCaptureAndEnqueue()
        }
        statusMenuModel.onCancel = { [weak self] in
            self?.statusItem?.menu?.cancelTracking()
            HwhisperLog.log("status menu: cancel recording")
            self?.cancelCapture()
        }
        statusMenuModel.onCopyRecent = { [weak self] in
            guard let self, let text = self.statusMenuModel.recent?.text else { return }
            self.statusItem?.menu?.cancelTracking()
            AppPasteboard.board.clearContents()
            AppPasteboard.board.setString(text, forType: .string)
            HwhisperLog.log("status menu: copied recent dictation (\(text.count) chars)")
        }
        let headerItem = NSMenuItem()
        let headerView = NSHostingView(rootView: StatusMenuHeaderView(model: statusMenuModel))
        headerItem.view = headerView
        statusHeaderHost = headerView
        fitMenuView(headerView)
        statusHeaderObserver = statusMenuModel.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let view = self?.statusHeaderHost else { return }
                self?.fitMenuView(view)
            }
        menu.addItem(headerItem)
        menu.addItem(.separator())
        loadRecentDictation()
        historyRecordObserver = NotificationCenter.default.addObserver(
            forName: .hwhisperHistoryDidRecord, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadRecentDictation() }
        }
        historyDeleteObserver = NotificationCenter.default.addObserver(
            forName: .hwhisperHistoryDidDelete, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadRecentDictation() }
        }

        func symbolImage(_ name: String) -> NSImage? {
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .regular))
            image?.isTemplate = true
            return image
        }

        let openItem = NSMenuItem(title: "hwhisper 열기", action: #selector(openMainWindow), keyEquivalent: "o")
        openItem.keyEquivalentModifierMask = [.command]
        openItem.target = self
        openItem.image = symbolImage("macwindow")
        menu.addItem(openItem)
        let historyItem = NSMenuItem(title: "히스토리", action: #selector(openHistory), keyEquivalent: "y")
        historyItem.keyEquivalentModifierMask = [.command]
        historyItem.target = self
        historyItem.image = symbolImage("clock.arrow.circlepath")
        menu.addItem(historyItem)
        let dictionaryItem = NSMenuItem(title: "개인 사전", action: #selector(openDictionary), keyEquivalent: "d")
        dictionaryItem.keyEquivalentModifierMask = [.command]
        dictionaryItem.target = self
        dictionaryItem.image = symbolImage("character.book.closed")
        menu.addItem(dictionaryItem)
        let settingsItem = NSMenuItem(title: "설정…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        settingsItem.image = symbolImage("gearshape")
        menu.addItem(settingsItem)

        // Usage rows (Orca-style), refreshed each time the menu opens.
        menu.addItem(.separator())
        let usageItem = NSMenuItem()
        let usageView = NSHostingView(rootView: UsageMenuView())
        usageItem.view = usageView
        usageMenuHost = usageView
        resizeUsageMenuView()
        // Re-fit whenever the rows change (timer, a finished refine, the
        // org-spend fetch), so the frame is right before the next open.
        usageRowsObserver = UsageMonitor.shared.$rows
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.resizeUsageMenuView() }
        menu.addItem(usageItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "hwhisper 종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        menu.delegate = self
        item.menu = menu

        statusItem = item
    }

    @objc private func openSettings() {
        // Settings now lives inside the main window (§BACKLOG v0.2-1); the
        // standalone `SettingsWindowController` remains only for the welcome
        // window's "설정 열기" path.
        mainWindowController.show(section: "settings")
    }

    @objc private func openMainWindow() {
        mainWindowController.show()
    }

    @objc private func openHistory() {
        mainWindowController.show(section: "history")
    }

    @objc private func openDictionary() {
        mainWindowController.show(section: "dictionary")
    }

    /// Runs a processing-lane UI update (job progress/outcome on the pill or
    /// menu icon) only while no recording is live. The indicator and status
    /// icon are single-slot, but recording and job processing overlap by
    /// design — before this guard, a background job finishing its
    /// refine→success→auto-hide sequence would clobber and then HIDE the
    /// live LISTENING pill (and revert the red menu icon), leaving an open
    /// microphone with zero indication and no reachable cancel X (2026-08
    /// audit). The recording lane always wins; a suppressed job outcome is
    /// still fully logged and recorded to history.
    private func showProcessingUI(_ update: () -> Void) {
        guard !isCapturing else { return }
        update()
    }

    /// Sets the menu bar icon, optionally auto-reverting after `interval` —
    /// used so success/failure states are visible but don't get stuck once
    /// the moment has passed. Reverts to the processing state when a job is
    /// still in flight, else to idle. `jobLane: false` is for events outside
    /// the running job (mic failed to start, a queued job dropped): they
    /// flash the icon but must not end the job's state.
    private func setStatusIcon(_ symbol: StatusIcon, autoRevertAfter interval: TimeInterval? = nil, jobLane: Bool = true) {
        if jobLane {
            switch symbol {
            case .transcribing, .refining: processingIcon = symbol
            case .success, .failure, .idle: processingIcon = nil
            case .recording: break
            }
        }
        // Recording-lane priority (see `showProcessingUI`): while capturing,
        // only the recording state may draw the icon.
        guard !isCapturing || symbol == Self.recordingIcon else { return }
        iconResetWorkItem?.cancel()
        drawStatus(symbol)
        guard let interval else { return }
        let workItem = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                // A revert scheduled before a recording started must not
                // overwrite the live recording badge.
                guard let self, !self.isCapturing else { return }
                self.drawStatus(self.processingIcon ?? .idle)
            }
        }
        iconResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
    }

    private func drawStatus(_ symbol: StatusIcon) {
        if statusRenderer?.current != symbol { HwhisperLog.log("status icon: \(symbol)") }
        statusRenderer?.apply(symbol)
        statusMenuModel.phase = switch symbol {
        case .recording: .recording
        case .transcribing: .transcribing
        case .refining: .refining
        case .idle, .success, .failure: .idle
        }
    }

    private func setLastError(_ message: String?) {
        statusMenuModel.lastError = message.map { "최근 오류: \($0)" }
    }

    /// Posts a system notification, but only after confirming authorization
    /// — a denied user was already told via the floating indicator, so this
    /// skips the (guaranteed-to-fail) `add` call silently rather than
    /// retrying and logging "failed" on every single dictation. The denial
    /// itself is logged exactly once (`hasLoggedNotificationsDenied`) so a
    /// developer can still discover *why* notifications are quiet without
    /// the log filling up with the same line on every recording.
    private func postNotification(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else {
            HwhisperLog.log("notification suppressed (unbundled): \(title) — \(body)")
            return
        }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
                if !hasLoggedNotificationsDenied {
                    hasLoggedNotificationsDenied = true
                    HwhisperLog.log("notifications not authorized (status=\(settings.authorizationStatus.rawValue)); skipping future notifications — indicator already shows status")
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                HwhisperLog.log("notification delivery failed (\(error))")
            }
        }
    }

    /// Shared "no speech" advisory for both no-speech paths (entirely-silent
    /// recording, or a recording that transcribes to nothing). Deliberately
    /// a soft warning, not a failure: the menu-bar icon returns straight to
    /// idle and nothing is written to the "최근 오류" item — there's nothing
    /// wrong to record, the user just needs to speak and retry.
    private func showNoSpeechWarning() {
        setStatusIcon(Self.idleIcon)
        recordingIndicator.showWarning(title: "들리지 않았어요", message: "다시 한 번 말씀해 주세요.")
    }

    private func describeCaptureError(_ error: Error) -> String {
        if let captureError = error as? AudioCaptureError {
            switch captureError {
            case .permissionDenied:
                return "마이크 권한이 없습니다. 메뉴의 설정에서 시스템 설정을 열어 허용해 주세요."
            case .engineStartFailed(let reason):
                return "오디오 엔진을 시작하지 못했습니다: \(reason)"
            }
        }
        return "\(error)"
    }

    /// Distinguishes the three failure classes the plan calls out (mic
    /// permission / Accessibility permission / engine error) so both the
    /// indicator and the menu's "최근 오류" item say something actionable
    /// instead of a generic failure string.
    private func describeTranscriptionError(_ error: Error) -> String {
        if let sttError = error as? SpeechRecognizerError {
            switch sttError {
            case .engineUnavailable:
                return "받아쓰기 엔진을 사용할 수 없습니다."
            case .assetsNotProvisioned:
                return "한국어/영어 음성 인식 데이터가 아직 준비되지 않았습니다. 시스템 설정 > 손쉬운 사용 > 받아쓰기(Dictation)에서 언어 자산을 내려받아 주세요."
            case .recognitionFailed(let message):
                return "받아쓰기 엔진 오류: \(message)"
            }
        }
        return "받아쓰기에 실패했습니다: \(error)"
    }

    /// Distinguishes insertion failure causes — in particular, a missing
    /// Accessibility grant (which breaks both the AX and CGEvent-based
    /// insertion strategies) from a generic insertion failure.
    private func describeInsertionFailure() -> String {
        AXIsProcessTrusted()
            ? "텍스트 삽입에 실패했습니다 (전사 결과가 클립보드에 보존되었을 수 있습니다)."
            : "손쉬운 사용 권한이 없어 텍스트를 삽입하지 못했습니다. 메뉴 > 설정에서 권한을 확인하세요 (전사 결과는 클립보드에 있습니다)."
    }

    /// (Re)starts the single-key monitor to match the current `HotkeyMode`
    /// selection (§4 user feedback #1); a no-op stop when `.combination` is
    /// selected. The combination `KeyboardShortcuts` hotkey registered above
    /// is left running regardless of mode — both can fire simultaneously.
    /// Drives the real `SingleKeyHotkeyMonitor` decision path with fabricated
    /// press/release pairs, controlling the physical tap duration and the
    /// app-side processing delay independently. Prints a table and exits
    /// non-zero if any scenario is judged wrong.
    private func runHotkeyClockTest() {
        struct Scenario {
            let name: String
            let physicalTapMs: Int
            let processingDelayMs: Int
            let expectFire: Bool
        }
        let scenarios: [Scenario] = [
            Scenario(name: "responsive app, quick tap", physicalTapMs: 80, processingDelayMs: 0, expectFire: true),
            Scenario(name: "responsive app, deliberate 300ms tap", physicalTapMs: 300, processingDelayMs: 5, expectFire: true),
            Scenario(name: "idle app: 80ms tap, 600ms stall", physicalTapMs: 80, processingDelayMs: 600, expectFire: true),
            Scenario(name: "idle app: 120ms tap, 1200ms stall", physicalTapMs: 120, processingDelayMs: 1200, expectFire: true),
            Scenario(name: "genuine hold, responsive app", physicalTapMs: 900, processingDelayMs: 0, expectFire: false),
            Scenario(name: "genuine hold, stalled app", physicalTapMs: 900, processingDelayMs: 700, expectFire: false),
        ]

        func flagsEvent(down: Bool, at physicalTime: TimeInterval) -> NSEvent? {
            NSEvent.keyEvent(
                with: .flagsChanged,
                location: .zero,
                modifierFlags: down ? [.command] : [],
                timestamp: physicalTime,
                windowNumber: 0,
                context: nil,
                characters: "",
                charactersIgnoringModifiers: "",
                isARepeat: false,
                keyCode: 54 // right ⌘
            )
        }

        var failures = 0
        print("hotkey tap-detector check (tap window 0.5s)\n")
        for s in scenarios {
            var fired = false
            let monitor = SingleKeyHotkeyMonitor { fired = true }
            monitor.armForTesting(mode: .singleKeyRightCommand)

            // Boot-relative origin; only the difference is meaningful.
            let origin: TimeInterval = 42_000
            guard let down = flagsEvent(down: true, at: origin),
                  let up = flagsEvent(down: false, at: origin + Double(s.physicalTapMs) / 1000.0) else {
                print("could not fabricate events — aborting"); exit(2)
            }

            monitor.injectForTesting(down)
            if s.processingDelayMs > 0 {
                Thread.sleep(forTimeInterval: Double(s.processingDelayMs) / 1000.0)
            }
            monitor.injectForTesting(up)

            let ok = fired == s.expectFire
            if !ok { failures += 1 }
            print(String(format: "  %@  %-38@ tap %4dms  stall %4dms  → %@",
                         (ok ? "✅" : "❌") as NSString,
                         s.name as NSString,
                         s.physicalTapMs, s.processingDelayMs,
                         (fired ? "fires" : "ignored") as NSString))
        }
        print("\n\(scenarios.count - failures)/\(scenarios.count) scenarios correct")
        exit(failures == 0 ? 0 : 1)
    }

    /// 히스토리 집계(`aggregate`/`metrics`/`appCounts`)가 행 단위 합계와 일치하는지,
    /// `word_count` 백필이 멱등인지 검사한다. **실 DB를 복사한 사본에서만** 돌기
    /// 때문에 사용자의 기록을 건드리지 않는다.
    ///
    /// 원래 scratchpad 하네스로 검증했는데 세션이 끝나며 사라졌다 — 검증 원칙대로
    /// 영구 훅으로 승격시킨 것(같은 실수를 막으려고 규칙까지 적어둔 참이었다).
    private func runHistoryAggregateTest() {
        let live = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Hwhisper/history.sqlite3")
        let copy = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hwhisper-aggregate-check-\(UUID().uuidString).sqlite3")
        do {
            try FileManager.default.copyItem(at: live, to: copy)
        } catch {
            print("실 DB를 복사할 수 없습니다: \(error)"); exit(2)
        }
        let store = SQLiteHistoryStore(databaseURL: copy)
        var failures = 0
        func check(_ label: String, _ ok: Bool, _ detail: String = "") {
            print("  \(ok ? "✅" : "❌")  \(label)\(detail.isEmpty ? "" : "  — \(detail)")")
            if !ok { failures += 1 }
        }

        // `Task {}` 는 이 MainActor 컨텍스트를 상속한다 — 세마포어로 메인 스레드를
        // 막으면 Task 가 실행될 기회를 잃고 그대로 멈춘다(실제로 걸렸다).
        // 런루프를 살려 두고 Task 안에서 종료한다.
        Task {
            do {
                let all = try await store.aggregate(since: nil)
                let rows = try await store.items(since: Date(timeIntervalSince1970: 0))
                let expectedWords = rows.reduce(0) { $0 + TranscriptMetrics.wordCount($1.insertedText) }
                let expectedSecs = rows.reduce(0.0) { $0 + $1.durationSeconds }

                print("  대상: \(all.dictations)건, \(String(format: "%.1f", all.speechSeconds/60))분, \(all.words)단어\n")
                check("SQL 집계 건수 == 행 수", all.dictations == rows.count, "\(all.dictations) vs \(rows.count)")
                check("SQL 발화시간 == 행별 합계", abs(all.speechSeconds - expectedSecs) < 0.01)
                check("SQL 단어수 == 행별 합계(백필 정확)", all.words == expectedWords, "\(all.words) vs \(expectedWords)")

                // 재오픈 시 백필이 값을 바꾸지 않아야 한다(멱등).
                let again = try await SQLiteHistoryStore(databaseURL: copy).aggregate(since: nil)
                check("백필 멱등(재오픈 후 동일)", again == all)

                // 차트 소스와 카드 숫자가 어긋나면 화면이 자기모순이 된다.
                let pts = try await store.metrics(since: nil)
                check("metrics 합계 == aggregate 합계",
                      pts.count == all.dictations && pts.reduce(0) { $0 + $1.words } == all.words)

                // 구간 집계는 전체의 부분집합이어야 한다.
                let weekStart = Calendar.current.dateInterval(of: .weekOfYear, for: Date())?.start ?? Date()
                let week = try await store.aggregate(since: weekStart)
                check("구간 집계 ⊆ 전체", week.dictations <= all.dictations && week.words <= all.words)

                // 앱별 집계가 전체 건수를 넘을 수 없다.
                let apps = try await store.appCounts(since: nil)
                check("앱별 합계 ≤ 전체 건수", apps.reduce(0) { $0 + $1.count } <= all.dictations)
            } catch {
                print("  ❌ 예외: \(error)"); failures += 1
            }
            print("\n\(failures == 0 ? "모든 검사 통과" : "\(failures)건 실패")")
            try? FileManager.default.removeItem(at: copy)
            exit(failures == 0 ? 0 : 1)
        }
    }

    /// Checks the home tab's week bucketing against a fixed "now", so the
    /// trend chart's assignment of dictations to weeks is pinned. Pure
    /// function, no database, no UI — safe to run anywhere.
    private func runHomeStatsTest() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
        calendar.locale = Locale(identifier: "ko_KR")

        // Fixed reference point: 2026-08-14 12:00 KST (a Friday).
        var components = DateComponents()
        components.year = 2026; components.month = 8; components.day = 14; components.hour = 12
        guard let now = calendar.date(from: components),
              let thisWeekStart = calendar.dateInterval(of: .weekOfYear, for: now)?.start else {
            print("could not build reference date"); exit(2)
        }

        func daysBefore(_ days: Int) -> Date { calendar.date(byAdding: .day, value: -days, to: now)! }
        let points: [HistoryMetricPoint] = [
            .init(createdAt: now, durationSeconds: 60, words: 100),            // 이번 주
            .init(createdAt: daysBefore(1), durationSeconds: 30, words: 50),   // 이번 주
            .init(createdAt: daysBefore(21), durationSeconds: 90, words: 200), // 3주 전
            .init(createdAt: daysBefore(400), durationSeconds: 10, words: 10), // 8주보다 오래 전 → 제외
        ]
        let buckets = HomeView.bucketByWeek(points, calendar: calendar, now: now)

        var failures = 0
        func check(_ label: String, _ condition: Bool) {
            print("  \(condition ? "✅" : "❌")  \(label)")
            if !condition { failures += 1 }
        }

        check("최근 8주 = 버킷 8개", buckets.count == 8)
        check("마지막 버킷이 이번 주", buckets.last?.weekStart == thisWeekStart)
        check("버킷이 주 간격으로 오름차순", zip(buckets, buckets.dropFirst()).allSatisfy {
            calendar.dateComponents([.day], from: $0.weekStart, to: $1.weekStart).day == 7
        })
        check("이번 주에 2건·90초·150단어", buckets.last?.dictations == 2 && buckets.last?.speechSeconds == 90 && buckets.last?.words == 150)
        check("3주 전 버킷에 1건", buckets[buckets.count - 4].dictations == 1)
        check("8주보다 오래된 기록은 제외", buckets.reduce(0) { $0 + $1.dictations } == 3)
        check("기록 없는 주도 버킷으로 남음", buckets.contains { $0.dictations == 0 })

        print("\n\(7 - failures)/7 checks passed")
        exit(failures == 0 ? 0 : 1)
    }

    /// Opts out of App Nap for the life of the process — see `appNapToken`.
    private func beginHotkeyResponsivenessActivity() {
        guard appNapToken == nil else { return }
        appNapToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Global dictation hotkey must stay responsive while idle"
        )
        HwhisperLog.log("App Nap suppressed (hotkey responsiveness activity begun)")
    }

    /// Rebuilds the global hotkey monitors after a wake. Cheap (removing and
    /// re-adding two `NSEvent` monitors), and it is the only thing that can
    /// recover a tap that the system stopped delivering to while asleep.
    private func observeWakeToReArmHotkey() {
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        wakeObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    HwhisperLog.log("woke (\(name.rawValue)) — re-arming hotkey monitors")
                    self.applyHotkeyMode()
                }
            }
        }
    }

    private func applyHotkeyMode() {
        let mode = HotkeyMode.current
        guard mode != .combination else {
            singleKeyHotkeyMonitor.stop()
            return
        }

        // Global key/flags monitoring can be gated by Input Monitoring, a
        // TCC category distinct from the Accessibility permission the rest
        // of this app relies on (AX reads, CGEvent posting). Request it
        // explicitly rather than silently registering a monitor that may
        // never see events.
        // Ask at most once per launch. `applyHotkeyMode` now also runs on every
        // wake (to re-arm the monitors), and re-requesting each time would
        // nag a user who has deliberately declined — once is informative,
        // every wake is harassment.
        if !CGPreflightListenEventAccess() {
            if !hasRequestedInputMonitoring {
                hasRequestedInputMonitoring = true
                HwhisperLog.log("Input Monitoring not yet granted; requesting (required for single-key hotkey mode: \(mode.displayName))")
                _ = CGRequestListenEventAccess()
            } else {
                HwhisperLog.log("Input Monitoring still not granted — single-key hotkey will not receive events")
            }
        }

        singleKeyHotkeyMonitor.start(mode: mode)
        HwhisperLog.log("single-key hotkey mode active: \(mode.displayName)")
    }

    /// Toggle entry point (§3.1): while idle, starts a new recording
    /// regardless of whether an earlier job is still transcribing/refining/
    /// inserting in the background (overlap path — see `PipelineActor`).
    /// While capturing, either cancels (fast double-tap) or stops and
    /// enqueues the recorded buffer for processing.
    private func handleHotkeyToggle() {
        if isCapturing {
            if let startedAt = captureStartedAt,
               startedAt.duration(to: .now) <= .seconds(Self.cancelTapWindow) {
                cancelCapture()
            } else {
                stopCaptureAndEnqueue()
            }
        } else {
            startCapture()
        }
    }

    private func startCapture() {
        guard !isCapturing else { return }
        isCapturing = true
        captureStartedAt = .now
        captureSnapshot = TargetContextSnapshot.capture()

        do {
            try audioCapture.start()
            setStatusIcon(Self.recordingIcon)
            recordingIndicator.showListening()
            pipelineActor.transition(to: .listening)
            HwhisperLog.log("recording started")
            startRecordingLimitTimer()
            startLevelMeterTimer()
        } catch {
            isCapturing = false
            captureStartedAt = nil
            captureSnapshot = nil
            let reason = describeCaptureError(error)
            HwhisperLog.log("failed to start audio capture: \(error)")
            setLastError(reason)
            setStatusIcon(Self.failureIcon, autoRevertAfter: 2.5, jobLane: false)
            recordingIndicator.showFailure(reason)
            postNotification(title: "hwhisper: 녹음을 시작하지 못했습니다", body: reason)
        }
    }

    /// Drives the guided-duration UX (Typeless-style): ticks once a second
    /// while recording, shows a countdown in the pill during the final
    /// `recordingMaxDuration - recordingWarnAt` seconds, then hard-stops at
    /// `recordingMaxDuration` by routing through the normal stop path — so the
    /// captured audio is transcribed + refined, never dropped.
    private func startRecordingLimitTimer() {
        recordingLimitTimer?.invalidate()
        recordingLimitTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordingLimitTick() }
        }
    }

    private func stopRecordingLimitTimer() {
        recordingLimitTimer?.invalidate()
        recordingLimitTimer = nil
        recordingIndicator.updateCountdown(remaining: nil)
    }

    private func startLevelMeterTimer() {
        levelMeterTimer?.invalidate()
        levelMeterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 12.0, repeats: true) { [weak self] _ in
            // Timer callbacks are delivered on the scheduling (main) thread —
            // same `assumeIsolated` pattern as `recordingLimitTimer` (함정 21:
            // no `Task { @MainActor }` from event/timer callbacks).
            MainActor.assumeIsolated {
                guard let self, self.isCapturing else { return }
                self.recordingIndicator.updateLevel(self.audioCapture.currentLevel())
            }
        }
    }

    private func stopLevelMeterTimer() {
        levelMeterTimer?.invalidate()
        levelMeterTimer = nil
    }

    private func recordingLimitTick() {
        guard isCapturing, let startedAt = captureStartedAt else {
            stopRecordingLimitTimer()
            return
        }
        let elapsedDuration = startedAt.duration(to: .now)
        let elapsed = Double(elapsedDuration.components.seconds)
            + Double(elapsedDuration.components.attoseconds) / 1e18
        if elapsed >= Self.recordingMaxDuration {
            HwhisperLog.log("recording auto-stopped at max duration (\(Int(Self.recordingMaxDuration))s)")
            stopCaptureAndEnqueue() // invalidates the timer via stopRecordingLimitTimer
        } else if elapsed >= Self.recordingGracePeriod {
            let remaining = max(0, Int(ceil(Self.recordingMaxDuration - elapsed)))
            recordingIndicator.updateCountdown(remaining: remaining)
        }
    }

    /// §3.1 cancel path: discards the in-flight recording outright — no
    /// transcription, no queueing, nothing preserved to the clipboard
    /// (there is no transcript yet to preserve). Triggered either by a
    /// second hotkey tap within `cancelTapWindow` of the recording's start,
    /// or by clicking the indicator's inline X at any point while listening.
    private func cancelCapture() {
        guard isCapturing else { return }
        stopRecordingLimitTimer()
        stopLevelMeterTimer()
        isCapturing = false
        captureStartedAt = nil
        captureSnapshot = nil
        _ = audioCapture.stop()

        HwhisperLog.log("recording cancelled")
        setStatusIcon(processingIcon ?? Self.idleIcon)
        recordingIndicator.showCancelled()
        pipelineActor.transition(to: .idle)
    }

    /// Stops capture and hands the recorded buffer off to `PipelineActor`
    /// as a queued job (§3.1 overlap path / N-2 backpressure) rather than
    /// processing it inline — this is what lets a brand-new recording start
    /// immediately afterward without waiting for this job's transcribe/
    /// refine/insert to finish.
    private func stopCaptureAndEnqueue() {
        guard isCapturing else { return }
        stopRecordingLimitTimer()
        stopLevelMeterTimer()
        isCapturing = false
        captureStartedAt = nil

        let buffer = audioCapture.stop()
        HwhisperLog.log("recording stopped (\(buffer.samples.count) samples @ \(buffer.sampleRate)Hz = \(String(format: "%.1f", Double(buffer.samples.count) / buffer.sampleRate))s)")

        guard let snapshot = captureSnapshot else {
            HwhisperLog.log("no capture snapshot; dropping buffer")
            setStatusIcon(processingIcon ?? Self.idleIcon, jobLane: false)
            recordingIndicator.hide()
            pipelineActor.transition(to: .idle)
            return
        }
        captureSnapshot = nil

        // Engine selection happens in `processQueuedJob` (Apple on macOS 26+,
        // WhisperKit fallback below) — no OS gate here anymore, so older Macs
        // queue and transcribe instead of being rejected outright.
        let jobID = UUID()
        let enqueuedAt = ContinuousClock.now
        HwhisperLog.log("job \(jobID) queued")
        // The recording badge must not outlive the recording; show the job
        // lane (an earlier job's state, or this one about to transcribe).
        setStatusIcon(processingIcon ?? Self.transcribingIcon)
        let job = PipelineJob(
            id: jobID,
            run: { [weak self] in
                await self?.processQueuedJob(buffer: buffer, snapshot: snapshot, enqueuedAt: enqueuedAt)
            },
            onDropped: { [weak self] in
                self?.handleJobDropped(jobID: jobID)
            }
        )
        pipelineActor.enqueue(job)
    }

    /// Runs one queued job's full transcribe→refine→insert pass. Only one
    /// job runs at a time (`PipelineActor`'s single-flight queue), so this
    /// method never overlaps with another call to itself — safe to freely
    /// mutate the shared icon/indicator/log state.
    private func processQueuedJob(buffer: PCMBuffer, snapshot: TargetContextSnapshot, enqueuedAt: ContinuousClock.Instant) async {
        pipelineActor.transition(to: .transcribing)
        setStatusIcon(Self.transcribingIcon)
        showProcessingUI { recordingIndicator.showTranscribing() }

        let trimResult = EnergyVAD().trim(buffer)
        if trimResult.leadingTrimmedSeconds > 0 || trimResult.trailingTrimmedSeconds > 0 {
            HwhisperLog.log("VAD: trimmed leading \(String(format: "%.2f", trimResult.leadingTrimmedSeconds))s / trailing \(String(format: "%.2f", trimResult.trailingTrimmedSeconds))s of silence")
        }
        if trimResult.isEntirelySilent {
            HwhisperLog.log("VAD: entire recording is silence; skipping STT")
            setStatusIcon(Self.idleIcon)   // outside the guard: clears the job state even mid-recording
            showProcessingUI { showNoSpeechWarning() }
            pipelineActor.transition(to: .idle)
            return
        }

        do {
            let biasingPhrases = await personalDictionary.biasingPhrases()
            if !biasingPhrases.isEmpty {
                HwhisperLog.log("dictionary: biasing recognition with \(biasingPhrases.count) term(s)")
            }

            let result: TranscriptionResult
            let engine: String
            let transcribeStart = Date()
            if #available(macOS 26.0, *) {
                // B1: Apple SpeechTranscriber (on-device, macOS 26+). Cheap to
                // construct, so a fresh instance per job is fine.
                engine = "apple-speechtranscriber"
                result = try await AppleSpeechRecognizer().transcribe(
                    [trimResult.buffer],
                    languageMode: RecognitionLanguageMode.current,
                    contextualStrings: biasingPhrases
                )
            } else {
                // B2: WhisperKit fallback (macOS < 26 — no Apple engine).
                // First use downloads/loads the ~600MB model (seconds to
                // minutes); surface that instead of looking hung.
                if !hasUsedWhisperKit {
                    HwhisperLog.log("WhisperKit: first use on this run — loading model (downloads ~600MB on first ever run)")
                    showProcessingUI { recordingIndicator.showPreparingModel("음성 모델 준비 중… 최초 1회 다운로드(수 분 걸릴 수 있음)") }
                }
                engine = "whisperkit"
                result = try await whisperKitRecognizer.transcribe(
                    [trimResult.buffer],
                    languageMode: RecognitionLanguageMode.current,
                    contextualStrings: biasingPhrases
                )
                hasUsedWhisperKit = true
            }
            // Log the length/outcome only, never the transcript content:
            // the log is a plaintext file and the dictated text is exactly
            // the sensitive content the app otherwise keeps on-device
            // (security review #3).
            HwhisperLog.log("transcribed \(result.text.count) chars (engine=\(engine), elapsed=\(String(format: "%.2f", Date().timeIntervalSince(transcribeStart)))s)")

            // No-speech guard (user request): VAD only catches pure silence;
            // low background noise can clear the VAD threshold yet still
            // transcribe to nothing (empty/whitespace, or a lone "." the
            // engine emits for non-speech). Warn instead of inserting an
            // empty/garbage result.
            let trimmedText = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasWords = trimmedText.contains { $0.isLetter || $0.isNumber }
            guard hasWords else {
                HwhisperLog.log("no-speech guard: transcript had no words (\(result.text.count) chars); skipping insertion")
                setStatusIcon(Self.idleIcon)
                showProcessingUI { showNoSpeechWarning() }
                pipelineActor.transition(to: .idle)
                return
            }

            // Trimmed speech length — recorded with the history row as the
            // basis for the home tab's 받아쓰기/절약 시간 stats.
            let speechSeconds = trimResult.buffer.sampleRate > 0
                ? Double(trimResult.buffer.samples.count) / trimResult.buffer.sampleRate
                : 0
            await runRefinementPipeline(rawText: result.text, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
        } catch {
            HwhisperLog.log("transcription failed: \(error)")
            let reason = describeTranscriptionError(error)
            setLastError(reason)
            setStatusIcon(Self.failureIcon, autoRevertAfter: 2.5)
            showProcessingUI { recordingIndicator.showFailure(reason) }
            postNotification(title: "hwhisper: 받아쓰기 실패", body: reason)
            pipelineActor.transition(to: .idle)
        }
    }

    /// N-2 backpressure: a queued job was dropped before it ever started
    /// running because the pending queue was already at
    /// `PipelineActor.maxQueueDepth`. There is no transcript to preserve
    /// yet at this point (the dropped job's audio was never even
    /// transcribed) — the user is notified that a recording was lost so
    /// they can redo it, rather than silently disappearing.
    private func handleJobDropped(jobID: UUID) {
        let reason = "처리 대기열이 가득 차 오래된 녹음이 삭제되었습니다."
        HwhisperLog.log("job \(jobID) dropped: pipeline backpressure exceeded depth \(PipelineActor.maxQueueDepth)")
        setLastError(reason)
        setStatusIcon(Self.failureIcon, autoRevertAfter: 2.5, jobLane: false)
        // Mirror on the pill too: if notifications are denied,
        // `postNotification` goes silent and a dropped recording would
        // otherwise be invisible (함정 7 — every other failure path already
        // shows the indicator).
        showProcessingUI { recordingIndicator.showFailure(reason) }
        postNotification(title: "hwhisper: 녹음이 삭제되었습니다", body: reason)
    }

    /// Refines `rawText` when refinement is enabled (§4 M2), always falling
    /// back to the raw transcript on any failure/timeout/misconfiguration —
    /// refinement must never be a dead end (AC2). Logs elapsed time,
    /// provider, and outcome to `HwhisperLog` either way.
    private func runRefinementPipeline(rawText: String, snapshot: TargetContextSnapshot, speechSeconds: Double = 0, enqueuedAt: ContinuousClock.Instant) async {
        guard RefinementSettings.isEnabled else {
            await insertAndReport(text: rawText, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
            return
        }
        pipelineActor.transition(to: .refining)

        let provider = RefinementSettings.provider
        let endpointString = RefinementSettings.endpoint(for: provider)
        guard let endpointURL = URL(string: endpointString), !endpointString.isEmpty else {
            HwhisperLog.log("refinement skipped: no valid endpoint configured for provider \(provider.rawValue)")
            await insertAndReport(text: rawText, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
            return
        }

        // Defense-in-depth (security review #4): the shared policy refuses
        // cleartext to non-local hosts (ATS blocks http:// too, but the
        // explicit check fails safe to raw insertion) and refuses query-
        // string credentials (which would leak into error logs). Same rule
        // the connection tests apply, so "인증되었습니다" and the real
        // pipeline can't disagree.
        if let rejection = RefinerEndpointPolicy.rejectionReason(for: endpointURL) {
            HwhisperLog.log("refinement skipped: endpoint for provider \(provider.rawValue) rejected (\(rejection)) — inserting raw text")
            await insertAndReport(text: rawText, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
            return
        }

        let timeout = RefinementSettings.timeout
        let model = RefinementSettings.model
        let style = RefinementSettings.refinementStyle
        let expectedSeconds = RefinementLatency.expectedSeconds(model: model, characters: rawText.count)
        setStatusIcon(Self.refiningIcon)
        showProcessingUI { recordingIndicator.showRefining(expectedSeconds: expectedSeconds, structured: style == .structure) }
        // Only protect terms that actually appear in this transcript — a
        // term absent from the input, if listed as "keep this term", makes the
        // LLM inject it into the output as a salient entity (observed live:
        // "오웬" spliced onto a sentence that never contained it).
        // No app/bundle identifier is passed to the refiner: the transcript
        // must not be adapted to the focused app, and doing so only ever risked
        // leaking the app name into the output (user report). snapshot's bundle
        // ID is still used for history stats, just never for refinement.
        let context = RefinementContext(
            protectedTerms: await personalDictionary.protectedTerms(presentIn: rawText)
        )

        guard let apiKey = await fetchAPIKey(for: provider) else {
            HwhisperLog.log("refinement skipped: API key unavailable (missing or empty) — inserting raw text")
            await insertAndReport(text: rawText, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
            return
        }

        let start = Date()
        usageTally.reset()
        let config = OpenAICompatibleRefinerConfig(
            endpoint: endpointURL,
            model: model,
            apiKey: apiKey.isEmpty ? nil : apiKey,
            // Transport ceiling only. Per-attempt bounds come from
            // `RefinementLatency` via the failover loop below; a fixed value
            // here keeps the cached refiner (and its connection) reusable.
            timeout: Self.refinerTransportTimeout,
            style: style,
            dialect: provider.requestDialect,
            // Core has no logger; wire chunk-level degradation (e.g. "2/5
            // chunks fell back to raw") into the app log so partial failures
            // stay diagnosable (they used to vanish behind "refinement
            // succeeded" — 2026-08 audit).
            diagnosticLog: { HwhisperLog.log($0) },
            usageLog: { [usageTally] p, c in usageTally.add(p, c) }
        )
        let refiner = sharedRefiner(for: config)
        // Long input is refined as ceil(chunks / concurrency) rounds of parallel
        // calls (see OpenAICompatibleRefiner.refineChunked); give the per-attempt
        // bound that many timeouts so a legitimately long refine isn't killed.
        let chunkCount = OpenAICompatibleRefiner.chunkCount(for: rawText)
        let rounds = max(1, Int(ceil(Double(chunkCount) / Double(OpenAICompatibleRefiner.chunkConcurrency))))
        // Per-attempt bounds scale with the model's measured speed and the
        // input length (2026-12-04: a 1,466-char gpt-6.1-terra refine takes
        // ~11-15s, past the old fixed 20s/stall-18s bounds tuned on Gemini
        // lite). The stored Settings timeout stays as a floor. Progress is
        // shown by the indicator itself (`showRefining(expectedSeconds:)`),
        // replacing the old fixed "입력이 많아…" notice at 6s.
        let charsPerRound = max(1, rawText.count / max(1, chunkCount))
        func attemptBounds(_ t: RefinerTarget) -> (stall: TimeInterval, full: TimeInterval) {
            let b = RefinementLatency.bounds(model: t.model, characters: charsPerRound, floor: timeout)
            let r = Double(rounds)
            return (min(Self.refinerTransportTimeout, b.stall * r), min(Self.refinerTransportTimeout, b.full * r))
        }
        let effectiveTimeout = attemptBounds(RefinerTarget(provider: provider, model: model)).full

        // Auto-retry up to 3 times on any failure/timeout before falling back to
        // raw, so the user only has to register a key — transient errors, rate
        // limits, and slow calls recover on their own (user request). Retries
        // rotate through the provider's failover models, a stalled call is cut
        // early while another model is left, and the whole loop shares one
        // wall-clock budget — policy and rationale in `RefinementFailover`.
        // Retries can move across providers (2026-12-03 study): the chosen
        // model first, then `RefinerProvider.failoverChain` entries whose
        // provider has a saved key. Local/custom endpoints never leave for a
        // cloud provider (`allowsCrossProviderFailover`).
        let primary = RefinerTarget(provider: provider, model: model)
        var targets: [String: (target: RefinerTarget, endpoint: URL, apiKey: String?)] = [
            primary.label: (primary, endpointURL, apiKey.isEmpty ? nil : apiKey)
        ]
        var candidates = [primary.label]
        if provider.allowsCrossProviderFailover {
            for next in RefinerProvider.failoverChain where next != primary && targets[next.label] == nil {
                guard let url = URL(string: next.provider.defaultEndpoint),
                      let key = next.provider == provider ? apiKey : await fetchAPIKey(for: next.provider),
                      !key.isEmpty else { continue }
                targets[next.label] = (next, url, key)
                candidates.append(next.label)
            }
        }
        // Skip providers that recently failed at the account level (out of
        // credit / key rejected) instead of paying a guaranteed refusal on
        // every dictation; after `ProviderHealth.defaultCooldown` one
        // dictation probes them again. Never skips everything.
        let health = ProviderHealth.shared
        let healthFilter = health.filter(candidates: candidates)
        for skip in healthFilter.skipped {
            let retry = skip.state.lastFailure.addingTimeInterval(health.cooldown)
            HwhisperLog.log("refinement: skipping \(skip.provider) (\(skip.state.kind.rawValue) since \(Self.utcClock(skip.state.since)), retry after \(Self.utcClock(retry)))")
        }
        if healthFilter.skipped.isEmpty, candidates.contains(where: { health.isCoolingDown(RefinementFailover.provider(of: $0)) }) {
            HwhisperLog.log("refinement: every candidate provider is cooling down — trying anyway")
        }
        candidates = healthFilter.kept
        if let primarySkip = healthFilter.skipped.first(where: { $0.provider == provider.rawValue }),
           let label = primarySkip.state.kind.accountStateLabel,
           let first = targets[candidates[0]]?.target {
            let message = "\(provider.displayName) \(label) — \(RefinementFailureText.withRo(first.provider.displayName)) 다듬는 중"
            let firstExpected = RefinementLatency.expectedSeconds(model: first.model, characters: rawText.count)
            showProcessingUI { recordingIndicator.showRefiningRerouted(message, expectedSeconds: firstExpected) }
        }
        let attemptTargets = targets
        var perCandidate: [String: (stall: TimeInterval, full: TimeInterval)] = [:]
        for (label, entry) in targets { perCandidate[label] = attemptBounds(entry.target) }
        let failover = RefinementFailover(
            candidates: candidates,
            // Room for the primary's full bound plus a fallback attempt.
            overallBudget: min(180, effectiveTimeout + 30),
            stallTimeout: RefinementFailover.stallTimeout(forCharacters: rawText.count, fullTimeout: effectiveTimeout),
            fullTimeout: effectiveTimeout,
            perCandidateTimeouts: perCandidate
        )
        let outcome = await failover.run(
            refine: { label in
                guard let entry = attemptTargets[label] else { throw TextRefinerError.unavailable }
                let attemptRefiner = label == primary.label
                    ? refiner
                    : OpenAICompatibleRefiner(config: OpenAICompatibleRefinerConfig(
                        endpoint: entry.endpoint,
                        model: entry.target.model,
                        apiKey: entry.apiKey,
                        timeout: config.timeout,
                        style: config.style,
                        dialect: entry.target.provider.requestDialect,
                        diagnosticLog: config.diagnosticLog,
                        usageLog: config.usageLog
                    ))
                return try await attemptRefiner.refine(rawText, context: context)
            },
            log: { HwhisperLog.log($0) },
            onRetry: { [weak self] next, nextLabel in
                let nextExpected = attemptTargets[nextLabel].map {
                    RefinementLatency.expectedSeconds(model: $0.target.model, characters: rawText.count)
                } ?? expectedSeconds
                Task { @MainActor in
                    self?.showProcessingUI {
                        self?.recordingIndicator.showRefiningRetry(attempt: next, of: failover.maxAttempts, expectedSeconds: nextExpected)
                    }
                }
            },
            onProviderSwitch: { [weak self] next, nextLabel, failedProvider, kind in
                let nextTarget = attemptTargets[nextLabel]?.target
                let nextExpected = nextTarget.map {
                    RefinementLatency.expectedSeconds(model: $0.model, characters: rawText.count)
                } ?? expectedSeconds
                let failedName = RefinementFailureText.providerName(failedProvider)
                let message: String
                if let label = kind.accountStateLabel, let nextTarget, nextTarget.provider.rawValue != failedProvider {
                    message = "\(failedName) \(label) — \(RefinementFailureText.withRo(nextTarget.provider.displayName)) 다듬는 중"
                } else {
                    message = "다른 모델로 이어서 다듬는 중 (\(next)/\(failover.maxAttempts))"
                }
                Task { @MainActor in
                    self?.showProcessingUI {
                        self?.recordingIndicator.showRefiningRerouted(message, expectedSeconds: nextExpected)
                    }
                }
            }
        )
        let refined = outcome.refined
        let usedLabel = outcome.model
        // Remember account-level failures across dictations; a success on a
        // provider that was failing means it recovered (credit refilled).
        let healthNow = Date()
        for (failedProvider, kind) in outcome.providerFailures {
            // The verdict is about the key this job used. If the user saved a
            // new key (or passed a connection test) meanwhile, that cleared the
            // state on purpose — don't put it back for a key that's gone.
            let usedKey = targets.values.first { $0.target.provider.rawValue == failedProvider }?.apiKey ?? ""
            let currentKey = RefinerProvider(rawValue: failedProvider).flatMap { RefinementSettings.apiKey(for: $0) } ?? ""
            guard usedKey == currentKey else {
                HwhisperLog.log("refinement: \(failedProvider) \(kind.rawValue) not recorded — its key changed during the job")
                continue
            }
            health.recordFailure(provider: failedProvider, kind: kind, at: healthNow)
        }
        if refined != nil {
            let usedProvider = RefinementFailover.provider(of: usedLabel)
            if let previous = health.recordSuccess(provider: usedProvider) {
                let minutes = Int(healthNow.timeIntervalSince(previous.since) / 60)
                HwhisperLog.log("refinement: \(usedProvider) recovered after \(minutes)m (was \(previous.kind.rawValue) since \(Self.utcClock(previous.since)))")
            }
        }
        recordUsage(
            target: targets[usedLabel]?.target ?? primary,
            succeeded: refined != nil,
            usedFailover: usedLabel != primary.label,
            seconds: Date().timeIntervalSince(start),
            attempts: outcome.attempts
        )

        if let refined {
            let elapsed = Date().timeIntervalSince(start)
            let used = targets[usedLabel]?.target ?? primary
            let failoverNote = usedLabel == primary.label ? "" : ", failover from \(primary.label)"
            HwhisperLog.log("refinement succeeded (provider=\(used.provider.rawValue), model=\(used.model)\(failoverNote), elapsed=\(String(format: "%.2f", elapsed))s)")
            await insertAndReport(text: refined, snapshot: snapshot, rawText: rawText, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt)
        } else {
            // Say why the text went in unrefined — after insertion, via the
            // "최근 오류" menu line only, so the insertion's own success
            // feedback isn't replaced by an error.
            let kind = outcome.lastFailureKind ?? .other
            let reason = kind.rawFallbackMessage(provider: RefinementFailureText.providerName(RefinementFailover.provider(of: usedLabel)))
            HwhisperLog.log("refinement fell back to raw text (kind=\(kind.rawValue), model=\(usedLabel))")
            await insertAndReport(text: rawText, snapshot: snapshot, speechSeconds: speechSeconds, enqueuedAt: enqueuedAt, refinementFallbackReason: reason)
        }
    }

    /// "02:34Z" — UTC wall clock for log lines (the log is shared in bug
    /// reports, so no local time zone in it).
    private static func utcClock(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "HH:mm'Z'"
        return f.string(from: date)
    }

    /// Writes one ledger row for the refinement that just finished (counts
    /// only, no text) and tells the usage views to refresh.
    private func recordUsage(target: RefinerTarget, succeeded: Bool, usedFailover: Bool, seconds: Double, attempts: Int) {
        let tally = usageTally.snapshot
        // Calls made = every response that came back (chunks included) plus
        // the attempts that failed before one did.
        let failedAttempts = succeeded ? max(0, attempts - 1) : attempts
        let record = RefinementUsageRecord(
            date: Date(), provider: target.provider.rawValue, model: target.model,
            promptTokens: tally.prompt, completionTokens: tally.completion,
            succeeded: succeeded, usedFailover: usedFailover, seconds: seconds,
            requests: tally.responses + failedAttempts
        )
        let store = usageStore
        Task {
            do { try await store.record(record) } catch { HwhisperLog.log("usage: ledger write failed") }
            await MainActor.run { NotificationCenter.default.post(name: .refinementUsageDidChange, object: nil) }
        }
    }

    /// Inserts `text` at `snapshot`'s target and mirrors the outcome on the
    /// menu bar icon, "최근 오류" menu item, and floating indicator. Shared
    /// by both the raw and refined paths so refinement never changes how
    /// insertion outcomes are reported.
    /// `refinementFallbackReason`: set when `text` is the raw transcript
    /// because refinement failed — shown as "최근 오류" after a successful
    /// insertion (and replaced by nil on the next clean one).
    private func insertAndReport(text: String, snapshot: TargetContextSnapshot, rawText: String? = nil, speechSeconds: Double = 0, enqueuedAt: ContinuousClock.Instant, refinementFallbackReason: String? = nil) async {
        // N-3 last-mile pass: runs after refinement (and on the raw path)
        // so dictionary spellings survive no matter what STT/LLM produced.
        let substituted = await personalDictionary.applyLastMileSubstitution(to: text)
        if substituted != text {
            HwhisperLog.log("dictionary: last-mile substitution applied")
        }
        // A --test-pipeline run pastes synthetic text for real, and a long
        // refine gives the user time to switch apps: twice a test paste
        // landed in the app they had moved to. Test runs insert into
        // TextEdit only, checked here at paste time rather than at launch.
        if HwhisperLog.isTestRun {
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?"
            if front != "com.apple.TextEdit" {
                HwhisperLog.log("test run: front app is \(front), not TextEdit — insertion and history skipped")
                setStatusIcon(Self.idleIcon)
                pipelineActor.transition(to: .idle)
                return
            }
        }
        pipelineActor.transition(to: .inserting)
        // Follow-the-caret (함정 25) is right for the normal seconds-scale
        // job, but a job that sat through slow refines/retries can complete
        // minutes after the user moved on — typing into whatever app they're
        // in *now* would be an unexpected paste. Stale jobs may still insert
        // into the app dictation started in; a different app gets
        // clipboard-only (2026-08 audit).
        let isFresh = enqueuedAt.duration(to: .now) <= .seconds(30)
        let outcome = await textInserter.insert(substituted, originalSnapshot: snapshot, allowCrossAppInsertion: isFresh)
        HwhisperLog.log("insertion outcome: \(outcome)\(isFresh ? "" : " (stale job: cross-app insertion disabled)")")
        recordHistory(insertedText: substituted, rawText: rawText ?? text, snapshot: snapshot, outcome: outcome, durationSeconds: speechSeconds)
        // §3.1's "restoring" stage (clipboard restore, best-effort
        // verification) is carried out inside `TextInserter`/
        // `ClipboardPasteInserter` themselves; from here it covers the
        // post-insert icon/indicator/log bookkeeping shared by every
        // outcome before returning to idle.
        pipelineActor.transition(to: .restoring)
        switch outcome {
        case .inserted(_, let bundleIdentifier):
            setLastError(refinementFallbackReason)
            setStatusIcon(Self.successIcon, autoRevertAfter: 1.5)
            // Landing somewhere other than where dictation started is allowed
            // now (the caret is followed, not the snapshot), but it must never
            // be silent — otherwise text could appear in a chat window without
            // the user noticing. Same app ⇒ the plain "완료" pill as before.
            if bundleIdentifier != snapshot.bundleIdentifier,
               let name = movedTargetDisplayName(for: bundleIdentifier) {
                showProcessingUI { recordingIndicator.showCopiedToClipboard("\(name)에 입력했습니다 — 클립보드에도 복사됨") }
            } else {
                showProcessingUI { recordingIndicator.showSuccess() }
            }
        case .copiedToClipboard(let reason):
            // Nothing focused could accept text. The transcript is on the
            // clipboard; say so rather than reporting a bare failure.
            setLastError(refinementFallbackReason)
            setStatusIcon(Self.successIcon, autoRevertAfter: 1.5)
            showProcessingUI { recordingIndicator.showCopiedToClipboard(reason) }
        case .abortedSecureField:
            let reason = "보안 입력 필드로 판단되어 삽입을 건너뛰었습니다."
            setLastError(reason)
            setStatusIcon(Self.failureIcon, autoRevertAfter: 2.5)
            showProcessingUI { recordingIndicator.showFailure(reason) }
        case .failed:
            // `TextInserter` already posted its own precisely-worded
            // notification (clipboard-preserved reason, etc.) via its
            // internal `SystemInsertionNotifier` — just mirror the failure
            // on the icon/menu/indicator, don't double-notify.
            let reason = describeInsertionFailure()
            setLastError(reason)
            setStatusIcon(Self.failureIcon, autoRevertAfter: 2.5)
            showProcessingUI { recordingIndicator.showFailure(reason) }
        }
        pipelineActor.transition(to: .idle)
    }

    /// Display name for an app the transcript landed in when it is *not* the
    /// app dictation started in. `nil` when it can't be resolved — the caller
    /// then shows the plain success pill rather than an awkward bundle ID.
    private func movedTargetDisplayName(for bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier else { return nil }
        return NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleIdentifier)
            .first?
            .localizedName
    }

    /// Fire-and-forget history write (§BACKLOG v0.2-2). Never blocks the
    /// pipeline: the save runs in its own task, and a failure only logs —
    /// dictation must not degrade because the history DB is unhappy.
    private func recordHistory(
        insertedText: String,
        rawText: String,
        snapshot: TargetContextSnapshot,
        outcome: InsertionResult,
        durationSeconds: Double = 0
    ) {
        guard HistorySettings.isEnabled, !rawText.isEmpty else { return }
        // A dictation refused as a secure field is, by the very reason it was
        // refused, the one transcript that must not be persisted: the user
        // was most likely speaking a credential. Refusing the clipboard but
        // keeping the text in a plaintext DB (and rendering it in the
        // history tab) forever would be strictly worse (2026-08 audit).
        if case .abortedSecureField = outcome {
            HwhisperLog.log("history: skipping secure-field dictation (not persisted)")
            return
        }
        let outcomeLabel: String
        // Record where the text actually landed, not where dictation started —
        // the caret may have moved to another app, and the home tab's app-usage
        // stats should reflect reality.
        var targetBundleID = snapshot.bundleIdentifier
        switch outcome {
        case .inserted(_, let bundleIdentifier):
            outcomeLabel = "inserted"
            targetBundleID = bundleIdentifier ?? snapshot.bundleIdentifier
        case .copiedToClipboard: outcomeLabel = "clipboard"
        case .abortedSecureField: outcomeLabel = "secureField" // unreachable (guarded above); keeps the switch exhaustive
        case .failed: outcomeLabel = "failed"
        }
        let item = HistoryItem(
            rawText: rawText,
            refinedText: insertedText == rawText ? nil : insertedText,
            targetBundleID: targetBundleID,
            outcome: outcomeLabel,
            durationSeconds: durationSeconds
        )
        let store = historyStore
        Task {
            do {
                try await store.save(item)
                await MainActor.run {
                    NotificationCenter.default.post(name: .hwhisperHistoryDidRecord, object: nil)
                }
            } catch {
                HwhisperLog.log("history: save failed: \(error)")
            }
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        // Size for what's on screen now — a resize after the menu is open is
        // ignored (함정 40). The refreshes below re-fit for the next open via
        // the observers.
        updateMenuRecordingClock()
        if let header = statusHeaderHost { fitMenuView(header) }
        resizeUsageMenuView()
        if isCapturing {
            let tick = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateMenuRecordingClock() }
            }
            RunLoop.main.add(tick, forMode: .common)
            menuClockTimer = tick
        }
        Task { @MainActor in await UsageMonitor.shared.refresh() }
        loadRecentDictation()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuClockTimer?.invalidate()
        menuClockTimer = nil
    }
}

extension AppDelegate {
    func resizeUsageMenuView() {
        guard let view = usageMenuHost else { return }
        fitMenuView(view)
    }

    func fitMenuView(_ view: NSView) {
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        if view.frame.size != size { view.setFrameSize(size) }
    }

    private func updateMenuRecordingClock() {
        guard isCapturing, let startedAt = captureStartedAt else { return }
        statusMenuModel.recordingElapsed = Int(startedAt.duration(to: .now).components.seconds)
    }

    /// Feeds the menu's "최근 받아쓰기" row. Loaded at launch, after every
    /// recorded dictation, and on each menu open (for the next one — the
    /// fetch is async and the open menu's size is already fixed).
    func loadRecentDictation() {
        let store = historyStore
        Task { @MainActor [weak self] in
            let latest = try? await store.search(query: "", limit: 1).first
            guard let self, latest?.id != self.lastLoadedRecentID || latest == nil else { return }
            self.lastLoadedRecentID = latest?.id
            self.statusMenuModel.setRecent(latest)
        }
    }
}

extension AppDelegate {
    func showUsagePreviewWindow() {
        let root = HStack(alignment: .top, spacing: 24) {
            UsageCardView().frame(width: 460)
            UsageMenuView().background(Brand.inkRaise).clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .padding(20)
        .background(Brand.inkDeep)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 520),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "사용량 미리보기"
        window.contentView = NSHostingView(rootView: root)
        window.center()
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        usagePreviewWindow = window
        HwhisperLog.log("main window shown (usage preview) number=\(window.windowNumber)")
    }
}
