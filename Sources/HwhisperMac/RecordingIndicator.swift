import AppKit
import SwiftUI

/// Timing for the refining pill's live progress: when the current attempt
/// started and how long a healthy call to that model usually takes
/// (`RefinementLatency`).
struct RefineProgress: Equatable {
    let start: Date
    let expected: TimeInterval
    let structured: Bool
}

/// The refining pill's moving parts (2026-12-04: gpt-6.1-terra takes 4-15s,
/// and a static "다듬는 중…" for that long read as stuck). Like Claude Code's
/// rotating "-ing" words: a present-progressive phrase that changes every
/// ~1.6s, the elapsed seconds, and a bar that fills toward the expected
/// duration but never claims 100% before the result is actually in.
struct RefiningProgressLabel: View {
    let progress: RefineProgress

    private var phrases: [String] {
        var p = ["다듬는 중", "군더더기 덜어내는 중", "문장 매만지는 중", "쉼표·마침표 찍는 중"]
        if progress.structured { p += ["목록으로 묶는 중", "단락 나누는 중"] }
        p += ["말투 맞추는 중", "흐름 정돈하는 중", "마지막 손질 중"]
        return p
    }

    /// Asymptotic fill: ~67% at the expected time, ~89% at twice it, capped
    /// at 95% so a slow call never shows a full bar.
    static func fraction(elapsed: TimeInterval, expected: TimeInterval) -> Double {
        min(0.95, 1 - exp(-elapsed / max(0.5, expected * 0.9)))
    }

    var body: some View {
        TimelineView(.periodic(from: progress.start, by: 0.25)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(progress.start))
            let list = phrases
            let phrase = list[Int(elapsed / 1.6) % list.count]
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: phrase + "…")
                        .font(.system(size: 14, weight: .semibold))
                        .tracking(-0.2)
                        .foregroundStyle(Brand.inkText.opacity(0.95))
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.3), value: phrase)
                        .frame(width: 168, alignment: .leading)
                    Text(verbatim: "\(Int(elapsed))초")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(Brand.inkText.opacity(0.55))
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Brand.inkText.opacity(0.12))
                        Capsule()
                            .fill(Brand.accent)
                            .frame(width: geo.size.width * Self.fraction(elapsed: elapsed, expected: progress.expected))
                            .animation(.linear(duration: 0.25), value: elapsed)
                    }
                }
                .frame(width: 210, height: 3)
            }
        }
    }
}

/// What the floating recording indicator (below) is currently showing.
enum RecordingIndicatorState: Equatable {
    case listening
    case transcribing
    /// LLM text-refinement pass in flight (§4 M2) — distinct from
    /// `.transcribing` so the user can tell STT and refinement apart.
    case refining
    /// Refinement still running past the "taking a while" threshold — same
    /// spinner as `.refining` plus an explanatory second line so a long refine
    /// (large input / slow network / retry) doesn't look stuck.
    case refiningSlow(String)
    /// One-time heavy setup in flight (WhisperKit model download/load on
    /// macOS < 26) — a spinner plus an explanatory line so a multi-minute
    /// first-run load doesn't look like a hang.
    case preparing(String)
    case success
    case failure(String)
    /// A soft advisory (e.g. no speech detected) — a deliberate, low-stakes
    /// outcome that must NOT read as a hard error. Carries an optional title
    /// + a message; styled amber/circle rather than the failure red/triangle.
    case warning(title: String, message: String)
    /// Focus changed before insertion — the transcript was copied to the
    /// clipboard instead of being discarded (user-requested fallback,
    /// distinct from `.failure` so it doesn't read as an error).
    case copiedToClipboard(String)
    /// The user cancelled the in-progress recording (double-tap the hotkey
    /// within the cancel window) — distinct from `.failure` since this is a
    /// deliberate action, not an error.
    case cancelled
}

/// Wraps an `NSVisualEffectView` so SwiftUI content can sit on real macOS
/// window-blur ("glass") instead of a flat translucent color fill. `.hudWindow`
/// gives the dark frosted material Wispr Flow's Flow Bar uses; `.behindWindow`
/// blending samples whatever is on-screen behind the panel so the blur
/// actually reacts to the desktop under it. `state = .active` is load-bearing:
/// this panel is `.nonactivatingPanel` and never becomes key, and a vibrancy
/// view left at the default `.followsWindowActiveState` renders as a dim,
/// washed-out "inactive" material forever since the window can never become
/// active — pinning `.active` keeps the glass looking alive regardless.
private struct GlassBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// SwiftUI content for the floating indicator panel. Wispr-Flow-style: a
/// single-row compact pill — status icon, status text, and (while listening)
/// a live waveform meter — that hugs its content instead of sitting in a
/// fixed box. A first pass tried a larger fixed-size panel with a bright
/// colored border for visibility; a real-device screenshot showed that read
/// as an error/warning box and clipped the helper line at the fixed frame's
/// edge. This version drops the border, lets the panel auto-size to content
/// (see `RecordingIndicatorController.resizePanelToFitContent`), and reserves
/// the red accent for the pulsing "recording" dot only — the rest of the
/// pill stays a neutral glass fill so it doesn't read as a warning while
/// listening is the normal, expected state.
///
/// A second pass (this one) replaced the flat black fill with real
/// `NSVisualEffectView` glass, turned the level meter into a
/// center-anchored scrolling waveform, and added motion to every state
/// change — a flat capsule that snaps between states read as "cheap" even
/// though the layout was already right.
private struct RecordingIndicatorView: View {
    let state: RecordingIndicatorState
    let level: Float
    /// Tapped by the inline X button while listening — cancels the
    /// in-progress recording immediately (no transcription, no message),
    /// the click-to-cancel affordance users asked for instead of the
    /// fiddly double-tap-within-0.4s gesture.
    var onCancel: (() -> Void)? = nil
    /// Seconds until the recording hard-stops, shown as an amber countdown in
    /// the pill's final seconds (guided-duration UX). `nil` outside the warning
    /// window (the normal listening pill shows no timer).
    var remainingSeconds: Int? = nil
    /// Live progress for `.refining` / `.refiningSlow`; nil shows the plain label.
    var refineProgress: RefineProgress? = nil

    @State private var isPulsing = false
    @State private var successScale: CGFloat = 0.5

    /// Exponentially-smoothed level (`displayed = displayed*0.7 + new*0.3`)
    /// so a single loud transient doesn't make a bar jump its full height in
    /// one frame — the smoothing itself is what removes the "jittery, cheap"
    /// look from the old raw-threshold bars.
    @State private var smoothedLevel: Float = 0
    /// Rolling window of the last `barCount` smoothed levels. Each new
    /// sample is pushed on the end and the oldest drops off the front, so
    /// the whole bar row reads left-to-right as a few hundred milliseconds
    /// of recent history scrolling past — the same trick a scope/DAW
    /// waveform uses to look alive instead of just "12 independent meters".
    @State private var levelHistory: [Float] = Array(repeating: 0, count: 13)

    private let barCount = 13

    var body: some View {
        HStack(alignment: hasSecondLine ? .top : .center, spacing: 11) {
            statusIcon
                .frame(width: 17, height: 17)
                // Nudge the icon to sit on the title's optical baseline when
                // there's a second line below.
                .padding(.top, hasSecondLine ? 1 : 0)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 10) {
                    if isRefining, let refineProgress {
                        RefiningProgressLabel(progress: refineProgress)
                    } else {
                        Text(statusText)
                            .font(.system(size: 14, weight: .semibold))
                            .tracking(-0.2)
                            .foregroundStyle(Brand.inkText.opacity(0.95))
                            .fixedSize()
                    }
                    if state == .listening {
                        waveformMeter
                        if let onCancel {
                            Button(action: onCancel) {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 15))
                                    .foregroundStyle(Brand.inkText.opacity(0.55))
                            }
                            .buttonStyle(.plain)
                            .help("입력 취소")
                            .accessibilityLabel("입력 취소")
                        }
                    }
                }
                if let reason {
                    Text(reason)
                        .font(.system(size: 12.5, weight: .regular))
                        .tracking(-0.1)
                        .foregroundStyle(Brand.inkText.opacity(0.72))
                        .lineSpacing(2)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 300, alignment: .leading)
                }
                // Guided-duration notice: shown in the recording's final
                // seconds so the user knows exactly when input will end and can
                // wrap up (informative, not an error — amber, plain sentence).
                if state == .listening, let remainingSeconds {
                    Text("\(remainingSeconds)초 후 음성 입력이 종료됩니다")
                        .font(.system(size: 12, weight: .medium))
                        .tracking(-0.1)
                        .monospacedDigit()
                        .foregroundStyle(Brand.warningAmber)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, reason == nil ? 13 : 15)
        .background(
            GlassBackground()
                .clipShape(Capsule(style: .continuous))
        )
        .overlay(
            // Sub-1px hairline "edge catching light" highlight — the detail
            // that reads as glass rather than a dark plastic pill.
            Capsule(style: .continuous)
                .strokeBorder(Brand.inkText.opacity(0.12), lineWidth: 0.75)
        )
        .fixedSize()
        .onChange(of: level) { _, newValue in
            smoothedLevel = smoothedLevel * 0.7 + newValue * 0.3
            levelHistory.removeFirst()
            levelHistory.append(smoothedLevel)
        }
    }

    /// Failure/clipboard-copy/warning states carry an explanatory second
    /// line — everything else stays a single-row pill.
    private var reason: String? {
        switch state {
        case .failure(let reason), .copiedToClipboard(let reason): reason
        case .warning(_, let message): message
        case .preparing(let message): message
        case .refiningSlow(let message): message
        default: nil
        }
    }

    private var isRefining: Bool {
        switch state {
        case .refining, .refiningSlow: true
        default: false
        }
    }

    /// Whether the pill renders a second line (drives icon/row alignment).
    private var hasSecondLine: Bool {
        reason != nil || (state == .listening && remainingSeconds != nil)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch state {
        case .listening:
            Circle()
                .fill(Color(nsColor: .systemRed))
                .frame(width: 11, height: 11)
                .shadow(color: .red.opacity(0.6), radius: 5)
                .opacity(isPulsing ? 0.75 : 1)
                .scaleEffect(isPulsing ? 0.85 : 1.0)
                .onAppear {
                    withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                        isPulsing = true
                    }
                }
        case .transcribing, .refining, .refiningSlow, .preparing:
            ProgressView()
                .controlSize(.small)
                .tint(Brand.inkText.opacity(0.85))
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.green)
                .scaleEffect(successScale)
                .onAppear {
                    successScale = 0.5
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.55)) {
                        successScale = 1.0
                    }
                }
        case .failure:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16))
                .foregroundStyle(.orange)
        case .warning:
            // Circle (not triangle) + amber (not red-orange) so a soft
            // advisory like "no speech" doesn't read as a hard error.
            Image(systemName: "waveform.slash")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Brand.warningAmber)
        case .copiedToClipboard:
            Image(systemName: "doc.on.clipboard.fill")
                .font(.system(size: 16))
                .foregroundStyle(.blue)
        case .cancelled:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 16))
                .foregroundStyle(Brand.inkText.opacity(0.6))
        }
    }

    private var statusText: String {
        switch state {
        case .listening: "듣는 중…"
        case .transcribing: "변환 중…"
        case .refining, .refiningSlow: "다듬는 중…"
        case .success: "완료"
        case .failure: "실패"
        case .preparing: "준비 중…"
        case .warning(let title, _): title
        case .copiedToClipboard: "클립보드에 복사됨"
        case .cancelled: "취소됨"
        }
    }

    /// Center-anchored scrolling waveform (replaces the old bottom-anchored
    /// bar-graph meter). Bars grow symmetrically up/down from the row's
    /// vertical center, each showing one sample of `levelHistory`, and get
    /// brighter (not just taller) as they get louder. The container's
    /// width/height are fixed regardless of bar height — level changes must
    /// never resize the panel (see
    /// `RecordingIndicatorController.updateLevel`), only redraw within this
    /// box.
    private var waveformMeter: some View {
        HStack(spacing: 3) {
            ForEach(0..<barCount, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Brand.inkText.opacity(barBrightness(for: index)))
                    .frame(width: 3, height: barHeight(for: index))
                    .shadow(color: Brand.inkText.opacity(barGlow(for: index)), radius: 2.5)
            }
        }
        .frame(width: CGFloat(barCount) * 3 + CGFloat(barCount - 1) * 3, height: 20, alignment: .center)
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: levelHistory)
    }

    private func sample(at index: Int) -> Float {
        guard levelHistory.indices.contains(index) else { return 0 }
        return min(max(levelHistory[index], 0), 1)
    }

    private func barHeight(for index: Int) -> CGFloat {
        3 + 16 * CGFloat(sample(at: index))
    }

    private func barBrightness(for index: Int) -> Double {
        0.32 + 0.68 * Double(sample(at: index))
    }

    private func barGlow(for index: Int) -> Double {
        let value = Double(sample(at: index))
        return value > 0.55 ? (value - 0.55) * 0.9 : 0
    }
}

/// Persisted "사운드 피드백"설정 (녹음 시작/종료를 짧은 시스템 사운드로
/// 알림) — real-device check found the visual indicator alone easy to miss
/// (small, low-contrast, bottom of screen, no entrance cue); a sound the
/// user can hear without looking at the screen closes that gap (Wispr
/// Flow/Typeless both do this). Defaults to ON; UserDefaults has no
/// built-in "default true" bool, so an unset key reads as enabled.
enum SoundFeedbackSettings {
    private static let enabledKey = "soundFeedbackEnabled"

    static var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}

/// Owns the always-on-top floating recording indicator (§4 M1 UX fix).
///
/// `.nonactivatingPanel` is load-bearing, not cosmetic: this panel must
/// NEVER take keyboard focus or become the frontmost app, because doing so
/// would change `NSWorkspace.shared.frontmostApplication` out from under the
/// `TargetContextSnapshot` captured at hotkey-down and silently break
/// insertion targeting (AC8) — the whole point of dictation is to insert
/// into whatever app the user was just in, not into this indicator.
@MainActor
final class RecordingIndicatorController {
    /// 모든 Space에 떠 있고, Exposé/창 순환에 끼지 않는 HUD 성격.
    /// `orderFrontOnActiveSpace`가 띄울 때마다 이 값을 다시 대입한다.
    private static let indicatorCollectionBehavior: NSWindow.CollectionBehavior =
        [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

    private var panel: NSPanel?
    private var hostingView: NSHostingView<RecordingIndicatorView>?
    private var state: RecordingIndicatorState = .listening
    private var level: Float = 0
    /// Guided-duration countdown shown in the listening pill's final seconds;
    /// `nil` outside the warning window.
    private var remainingSeconds: Int?
    private var autoHideWorkItem: DispatchWorkItem?
    /// True while a `hide()` fade is in flight. `present()` clears it so the
    /// fade's completion no longer `orderOut`s the (now re-shown) panel.
    private var hidePending = false
    private var refineProgress: RefineProgress?
    /// Set by `AppDelegate`; invoked when the user clicks the inline X while
    /// listening. Cancels the recording regardless of how long it's been
    /// running (unlike the double-tap gesture, which only cancels within
    /// `cancelTapWindow`).
    var onCancel: (() -> Void)?

    /// Single place the SwiftUI root view is built so every construction
    /// site (present/updateLevel/panel creation) carries the cancel handler.
    private func makeRootView() -> RecordingIndicatorView {
        RecordingIndicatorView(state: state, level: level, onCancel: onCancel, remainingSeconds: remainingSeconds,
                               refineProgress: refineProgress)
    }

    func showListening() {
        level = 0
        remainingSeconds = nil
        present(.listening)
        playSound(named: "Tink")
    }

    /// Guided-duration countdown (see `AppDelegate.recordingLimitTick`). Shows
    /// "N초 후 음성 입력이 종료됩니다" in the listening pill; `nil` clears it.
    /// Refits the panel only when the line count actually changes (nil↔value),
    /// so per-second number updates are cheap redraws, not resizes.
    func updateCountdown(remaining: Int?) {
        let lineCountChanged = (remainingSeconds == nil) != (remaining == nil)
        remainingSeconds = remaining
        guard state == .listening else { return }
        hostingView?.rootView = makeRootView()
        if lineCountChanged {
            resizePanelToFitContent(animated: true)
        }
    }

    /// `level` arrives from `AudioCapture.onLevelUpdate`, fired on the
    /// real-time audio tap thread; callers must already have hopped to the
    /// main actor before calling this (see `AppDelegate`). This intentionally
    /// does NOT go through `resizePanelToFitContent` — the waveform lives in
    /// a fixed-size box (see `RecordingIndicatorView.waveformMeter`), so a
    /// level tick can only ever change bar heights inside that box, never
    /// the panel's fitting size. Re-measuring/resizing the window on every
    /// tick (the old behavior) was pure wasted work at audio-tap rate.
    func updateLevel(_ newLevel: Float) {
        level = newLevel
        guard state == .listening else { return }
        hostingView?.rootView = makeRootView()
    }

    /// Called right as recording ends and transcription begins — the
    /// "종료" cue in the start/end sound pair, distinct from the start
    /// sound so the user can tell the two apart without looking.
    func showTranscribing() {
        present(.transcribing)
        playSound(named: "Bottle")
    }

    /// Shown while an LLM refinement pass is in flight (§4 M2), distinct
    /// from `.transcribing` so "받아쓰기 중" and "다듬는 중" read as
    /// different stages of the pipeline.
    func showRefining() {
        showRefining(expectedSeconds: 3, structured: false)
    }

    /// Starts the live progress (rotating phrase, elapsed seconds, bar) for a
    /// refinement expected to take `expectedSeconds`.
    func showRefining(expectedSeconds: TimeInterval, structured: Bool) {
        refineProgress = RefineProgress(start: Date(), expected: expectedSeconds, structured: structured)
        present(.refining)
    }

    /// A failover attempt started on another model: restart the progress for
    /// its expected time and say so on the second line.
    func showRefiningRetry(attempt: Int, of total: Int, expectedSeconds: TimeInterval) {
        refineProgress = RefineProgress(start: Date(), expected: expectedSeconds,
                                        structured: refineProgress?.structured ?? false)
        present(.refiningSlow("다른 모델로 이어서 다듬는 중 (\(attempt)/\(total))"))
    }

    /// Refinement moved off the chosen provider for an account-level reason
    /// (out of credit, key rejected) — say that reason instead of the generic
    /// failover line, e.g. "OpenAI 크레딧 없음 — Gemini로 다듬는 중".
    func showRefiningRerouted(_ message: String, expectedSeconds: TimeInterval) {
        refineProgress = RefineProgress(start: Date(), expected: expectedSeconds,
                                        structured: refineProgress?.structured ?? false)
        present(.refiningSlow(message))
    }

    /// Refinement is running past the "taking a while" threshold — keep the
    /// spinner but add an explanatory line so the user knows it's still working
    /// (not stuck) and why. Only swaps in if we're still on a refining state.
    func showRefiningSlow(_ message: String) {
        guard state == .refining || isRefiningSlow else { return }
        if refineProgress == nil { refineProgress = RefineProgress(start: Date(), expected: 3, structured: false) }
        present(.refiningSlow(message))
    }

    private var isRefiningSlow: Bool {
        if case .refiningSlow = state { return true }
        return false
    }

    /// One-time heavy setup (WhisperKit model download/load). No auto-hide —
    /// it stays until the transcription that follows swaps the state.
    func showPreparingModel(_ message: String) {
        present(.preparing(message))
    }

    func showSuccess() {
        present(.success)
        scheduleAutoHide(after: 0.9)
    }

    /// Shows the failure reason directly on the indicator rather than
    /// relying solely on a system notification, which the user may not have
    /// authorized (§4 requirement: don't depend on notifications alone).
    func showFailure(_ message: String) {
        present(.failure(message))
        scheduleAutoHide(after: 3.5)
    }

    /// A soft advisory (e.g. no speech detected) — deliberately gentler than
    /// `showFailure`: amber, not red, and a shorter dwell since there's
    /// nothing for the user to fix beyond trying again.
    func showWarning(title: String, message: String) {
        present(.warning(title: title, message: message))
        scheduleAutoHide(after: 2.6)
    }

    /// Focus changed before insertion — the transcript landed on the
    /// clipboard instead (user-requested fallback). Shown longer than
    /// `.success` since the user still has to act (⌘V).
    func showCopiedToClipboard(_ message: String) {
        present(.copiedToClipboard(message))
        scheduleAutoHide(after: 3.5)
    }

    /// The user cancelled the in-progress recording (double-tap the hotkey
    /// within the cancel window, §3.1 cancel path). Auto-hides quickly since
    /// this is a deliberate, low-stakes action — no clipboard/transcript to
    /// act on.
    func showCancelled() {
        present(.cancelled)
        scheduleAutoHide(after: 1.2)
    }

    /// Fade + slight downward settle (0.25s) rather than an instant
    /// `orderOut` — an indicator that's suddenly just gone reads as a glitch
    /// as much as one that suddenly just appears does.
    func hide() {
        autoHideWorkItem?.cancel()
        guard let panel, panel.isVisible else { return }
        hidePending = true
        var frame = panel.frame
        frame.origin.y -= 8
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
            panel.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
            Task { @MainActor in
                // If a `present()` ran during the fade it cleared `hidePending`
                // and re-showed the panel — don't order it out from under the
                // new state.
                guard let self, self.hidePending else { return }
                self.hidePending = false
                self.panel?.orderOut(nil)
            }
        }
    }

    private func present(_ newState: RecordingIndicatorState) {
        autoHideWorkItem?.cancel()
        hidePending = false // cancel any in-flight hide's pending orderOut
        state = newState
        let panel = makePanelIfNeeded()
        let wasVisible = panel.isVisible

        // Only intercept mouse events while listening (so the inline X is
        // clickable). In every other state the pill is purely informational
        // and must let clicks pass through to the app behind it. The panel
        // is `.nonactivatingPanel`, so even an intercepted click never
        // changes the frontmost app / insertion target.
        panel.ignoresMouseEvents = (newState != .listening)

        if wasVisible {
            // Crossfade the content (icon/text swap) and ease the pill's
            // frame to its new fitting size in the same 0.25s transaction,
            // instead of the old instant swap + instant resize — this is
            // the single change that made state transitions (listening →
            // transcribing → ✅) stop feeling like a slideshow.
            withAnimation(.easeInOut(duration: 0.25)) {
                hostingView?.rootView = makeRootView()
            }
            resizePanelToFitContent(animated: true)
            // Restore opacity: a new recording can begin during the 0.25s hide
            // fade, when the panel is still `isVisible` but its alpha is being
            // animated toward 0. Without this the pill orders front at alpha 0
            // (invisible) and stays stuck there across later state changes —
            // "the indicator stopped appearing after repeated use".
            panel.animator().alphaValue = 1
            orderFrontOnActiveSpace(panel)
            verifyOnActiveSpace(panel)
        } else {
            hostingView?.rootView = makeRootView()
            resizePanelToFitContent(animated: false)
            animateIn(panel, to: panel.frame.origin)
            // 무음 실패 금지(함정 7): 인디케이터가 화면에 뜬 사실·창번호를
            // 남겨 "인디케이터 안 뜸" 류 보고를 로그만으로 판별하고, 창 단독
            // 캡처(screencapture -l) 검증 훅으로도 쓴다.
            HwhisperLog.log("indicator shown: state=\(newState) number=\(panel.windowNumber)")
        }
    }

    /// Fade-in + slight rise (0.2s) on first appearance only, so the
    /// indicator's arrival is itself a noticeable event rather than an
    /// object that's suddenly just there (real-device check: silent
    /// appearance with no motion was easy to miss).
    private func animateIn(_ panel: NSPanel, to targetOrigin: NSPoint) {
        let size = panel.frame.size
        panel.alphaValue = 0
        panel.setFrameOrigin(NSPoint(x: targetOrigin.x, y: targetOrigin.y - 10))
        orderFrontOnActiveSpace(panel)
        verifyOnActiveSpace(panel)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            panel.animator().setFrame(NSRect(origin: targetOrigin, size: size), display: true)
        }
    }

    /// The pill auto-sizes to its content (no fixed frame — a fixed frame
    /// is what clipped the helper text in a previous design). Re-measures
    /// the hosting view's ideal size and resizes/repositions the panel to
    /// match, keeping the bottom edge pinned at the same anchor so the pill
    /// grows upward (not off-screen) when a state needs a second line
    /// (failure/clipboard reason). Only called on state/text changes (see
    /// `updateLevel`, which deliberately skips this) — animated when the
    /// panel is already visible so the resize reads as a smooth reflow
    /// instead of a snap.
    private func resizePanelToFitContent(animated: Bool) {
        guard let panel, let hostingView else { return }
        let fitting = hostingView.fittingSize
        let size = NSSize(width: max(fitting.width, 120), height: max(fitting.height, 40))
        let origin = bottomCenterOrigin(for: size)
        let newFrame = NSRect(origin: origin, size: size)

        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                hostingView.animator().setFrameSize(size)
                panel.animator().setFrame(newFrame, display: true)
            }
        } else {
            hostingView.frame = NSRect(origin: .zero, size: size)
            panel.setFrame(newFrame, display: panel.isVisible)
        }
    }

    /// Plays a short, quiet system sound so the user gets a non-visual cue
    /// they don't need to look at the screen to notice (respects the
    /// "사운드 피드백" setting, default ON).
    private func playSound(named name: NSSound.Name) {
        guard SoundFeedbackSettings.isEnabled else { return }
        guard let sound = NSSound(named: name) else { return }
        sound.volume = 0.35
        sound.play()
    }

    private func scheduleAutoHide(after interval: TimeInterval) {
        autoHideWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in self?.hide() }
        autoHideWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
    }


    /// 패널을 **현재 Space에** 띄운다.
    ///
    /// `collectionBehavior`는 생성 시 `.canJoinAllSpaces`로 지정하지만, 그 값이
    /// 살아 있다고 해서 WindowServer 쪽 Space 소속까지 맞다는 보장이 없다 —
    /// 실측: 값은 `orderOut`·`setActivationPolicy(.regular↔.accessory)` 전이를
    /// 모두 그대로 통과했는데도(rawValue=337 유지), 실사용 인디케이터는 다른
    /// 데스크탑에서 열린 녹음에서 현재 Space에 나타나지 않았다(로그에는
    /// `indicator shown`이 찍힘). 이 앱은 메인 창을 열고 닫을 때마다 활성화
    /// 정책을 오가므로(한 세션에 11회 관측) 그 사이 등록이 어긋난 것으로 본다.
    ///
    /// 그래서 **띄우기 직전에 값을 다시 대입**한다. 같은 값이라도 재대입은
    /// AppKit이 WindowServer에 태그를 다시 밀어 넣게 만든다.
    private func orderFrontOnActiveSpace(_ panel: NSPanel) {
        panel.collectionBehavior = Self.indicatorCollectionBehavior
        panel.orderFrontRegardless()
    }

    /// 인디케이터가 지금 사용자가 보고 있는 Space에 실제로 올라왔는지 확인해
    /// 어긋난 경우에만 남긴다. 화면을 캡처할 수 없는 환경에서도 "다른 데스크탑에
    /// 떴다"를 로그만으로 판별하기 위한 것(함정 7: 무음 실패 금지).
    /// `.optionOnScreenOnly`는 **현재 Space에 보이는 창만** 돌려주므로, 우리
    /// 창번호가 그 목록에 없으면 다른 Space에 떠 있다는 뜻이다.
    private func verifyOnActiveSpace(_ panel: NSPanel) {
        let number = panel.windowNumber
        guard number > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            let onActiveSpace = info.contains { ($0[kCGWindowNumber as String] as? Int) == number }
            if !onActiveSpace {
                HwhisperLog.log("indicator NOT on the active space (number=\(number)) — 다른 데스크탑에 떠 있음")
            }
        }
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let frame = NSRect(x: 0, y: 0, width: 200, height: 48)
        let hosting = NSHostingView(rootView: makeRootView())
        hosting.frame = frame
        self.hostingView = hosting

        let newPanel = NSPanel(
            contentRect: frame,
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        newPanel.isFloatingPanel = true
        // .statusBar keeps this visible above fullscreen apps' windows
        // without joining the menu bar/Dock auto-hide dance.
        newPanel.level = .statusBar
        newPanel.collectionBehavior = Self.indicatorCollectionBehavior
        // The window server draws this shadow outside the content view's
        // bounds, so unlike a SwiftUI `.shadow()` (which would get clipped
        // by the tightly-fitted hosting view) it's free to be large and
        // soft without needing extra padding reserved around the capsule.
        newPanel.hasShadow = true
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        // Default to click-through; `present(_:)` flips this to interactive
        // only while listening so the inline X is clickable. The panel is
        // `.nonactivatingPanel`, so even an intercepted click can't steal
        // focus from the insertion target.
        newPanel.ignoresMouseEvents = true
        newPanel.hidesOnDeactivate = false
        newPanel.contentView = hosting

        self.panel = newPanel
        return newPanel
    }

    /// Target origin for a pill of `size`, centered horizontally and raised
    /// well above the screen bottom (real-device check: the old 56pt offset
    /// sat right on top of the Dock and app input fields/composer bars,
    /// which is exactly where the user's attention already is — 140pt
    /// clears that zone). The bottom edge stays pinned at this y regardless
    /// of content height, so taller states (failure reason) grow upward.
    private func bottomCenterOrigin(for size: NSSize) -> NSPoint {
        // `NSScreen.main`은 "키보드 포커스를 가진 창이 있는 화면"이라, 창이 없는
        // 액세서리 앱에서는 사용자가 실제로 보고 있는 화면을 가리키지 못하고
        // 주 디스플레이로 굳는다. 딕테이션 중에는 포커스가 항상 *다른* 앱에
        // 있으므로 이 앱에는 키 창이 없다 → 커서가 있는 화면을 기준으로 삼는다.
        // (디스플레이가 하나면 결과는 동일하고, 여러 대면 보고 있는 쪽에 뜬다.)
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        guard let screen else { return .zero }
        let screenFrame = screen.visibleFrame
        let x = screenFrame.midX - size.width / 2
        let y = screenFrame.minY + 140
        return NSPoint(x: x, y: y)
    }
}
