import Foundation

/// Races `operation` against a hard deadline. Belt-and-suspenders on top of
/// the refiner's own `URLSessionConfiguration` timeout, so a hung request is
/// always bounded no matter how the underlying call stalls.
public func withRefinementTimeout<T: Sendable>(
    _ seconds: TimeInterval,
    operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw TextRefinerError.timedOut
        }
        guard let result = try await group.next() else {
            throw TextRefinerError.timedOut
        }
        group.cancelAll()
        return result
    }
}

/// The refinement retry policy, kept out of `AppDelegate` so it can be driven
/// with fake refiners (`HwhisperEval --refine-failover-test`) — the real
/// failures it handles (503 overload, 30s stalls) can't be summoned on demand.
///
/// Retries rotate through `candidates` (chosen model first, then the
/// provider's failover models): on 2026-12-02 every raw fallback was the
/// chosen model answering 503 or hanging past 20s, and back-to-back calls to
/// the SAME overloaded model all failed while another model answered in ~1s.
public struct RefinementFailover: Sendable {
    public struct Outcome: Sendable {
        /// nil ⇒ every attempt failed; insert the raw transcript.
        public let refined: String?
        /// Model that produced `refined` (or the last one tried).
        public let model: String
        public let attempts: Int
        /// Providers that failed at the account level during this run
        /// (out of credit / key rejected), so the caller can remember them
        /// across dictations (`ProviderHealth`).
        public var providerFailures: [String: RefinementFailureKind] = [:]
        /// Kind of the most recent failed attempt — when `refined` is nil, why
        /// the run fell back to raw text (shown to the user).
        public var lastFailureKind: RefinementFailureKind? = nil
    }

    public let candidates: [String]
    public let maxAttempts: Int
    /// Wall-clock cap for the whole loop, so stacked timeouts can't stall the
    /// pipeline while the user's caret wanders off (2026-08 audit).
    public let overallBudget: TimeInterval
    /// Per-attempt bound when another model is still left to try. A healthy
    /// refine of even 2,257 chars took ~4s, so a call silent well past that is
    /// stalled, not working.
    public let stallTimeout: TimeInterval
    /// Per-attempt bound for the final attempt, or when there's no failover.
    public let fullTimeout: TimeInterval
    /// Pause before re-hitting the SAME model (no failover available).
    public let sameModelBackoff: TimeInterval
    /// Per-candidate (stall, full) bounds, overriding the two above — models
    /// differ ~5× in speed (gpt-6.1-terra ~15s on 1,500 chars vs ~3s for the
    /// lite/mini models), so one shared bound either kills the slow model's
    /// healthy calls or waits far too long on a fast model that hung.
    public let perCandidateTimeouts: [String: (stall: TimeInterval, full: TimeInterval)]

    public init(
        candidates: [String],
        maxAttempts: Int = 3,
        overallBudget: TimeInterval = 45,
        stallTimeout: TimeInterval,
        fullTimeout: TimeInterval,
        sameModelBackoff: TimeInterval = 1.5,
        perCandidateTimeouts: [String: (stall: TimeInterval, full: TimeInterval)] = [:]
    ) {
        precondition(!candidates.isEmpty, "at least the chosen model")
        self.candidates = candidates
        self.maxAttempts = maxAttempts
        self.overallBudget = overallBudget
        self.stallTimeout = stallTimeout
        self.fullTimeout = fullTimeout
        self.sameModelBackoff = sameModelBackoff
        self.perCandidateTimeouts = perCandidateTimeouts
    }

    /// Stall bound scaled to input length: 8s + 1s per 150 chars, never above
    /// the full timeout.
    public static func stallTimeout(forCharacters count: Int, fullTimeout: TimeInterval) -> TimeInterval {
        min(fullTimeout, 8 + Double(count) / 150)
    }

    /// The provider part of a candidate label ("openai:gpt-6.1-terra" →
    /// "openai"). Bare labels share one anonymous provider.
    public static func provider(of label: String) -> String {
        label.split(separator: ":", maxSplits: 1).count == 2 ? String(label.split(separator: ":")[0]) : ""
    }

    /// `refine(model)` performs one attempt. `log` receives one line per
    /// failed attempt (never the transcript — only model, timing, error).
    /// `onRetry(nextAttempt, nextLabel)` fires before each retry (UI feedback).
    /// `onProviderSwitch(nextAttempt, nextLabel, failedProvider, kind)`, when
    /// given, fires INSTEAD of `onRetry` for a provider-level failure so the UI
    /// can say why ("OpenAI 크레딧 없음 — Gemini로 다듬는 중").
    ///
    /// A refused key (401/403) or an exhausted account (out of credit,
    /// `TextRefinerError.isQuotaExhausted`) rules out every candidate of that
    /// provider, so the loop jumps straight to the next provider in the
    /// chain — e.g. OpenAI out of credit → Gemini — and falls back to raw only
    /// when no other provider is left.
    public func run(
        refine: @escaping @Sendable (String) async throws -> String,
        log: @escaping @Sendable (String) -> Void,
        onRetry: @escaping @Sendable (Int, String) -> Void = { _, _ in },
        onProviderSwitch: (@Sendable (Int, String, String, RefinementFailureKind) -> Void)? = nil
    ) async -> Outcome {
        let clock = ContinuousClock.now
        func elapsed() -> Double {
            let d = clock.duration(to: .now).components
            return Double(d.seconds) + Double(d.attoseconds) / 1e18
        }
        func fmt(_ t: Double) -> String { String(format: "%.2f", t) }

        var deadProviders: Set<String> = []
        func isLive(_ label: String) -> Bool { !deadProviders.contains(Self.provider(of: label)) }
        // Next live candidate in rotation order after `index`, or nil.
        func nextLive(after index: Int) -> Int? {
            for step in 1...candidates.count {
                let i = (index + step) % candidates.count
                if isLive(candidates[i]) { return i }
            }
            return nil
        }

        var index = 0
        var lastModel = candidates[0]
        var providerFailures: [String: RefinementFailureKind] = [:]
        var lastKind: RefinementFailureKind?
        func outcome(_ refined: String?, _ model: String, _ attempts: Int) -> Outcome {
            var o = Outcome(refined: refined, model: model, attempts: attempts)
            o.providerFailures = providerFailures
            o.lastFailureKind = lastKind
            return o
        }
        for attempt in 1...maxAttempts {
            let remaining = overallBudget - elapsed()
            if attempt > 1 && remaining < 2 {
                log("refinement retry budget exhausted (\(Int(overallBudget))s) — falling back to raw text")
                return outcome(nil, lastModel, attempt - 1)
            }
            let model = candidates[index]
            lastModel = model
            let isLast = attempt == maxAttempts
            let hasAlternative = candidates.contains { $0 != model && isLive($0) }
            let stall = perCandidateTimeouts[model]?.stall ?? stallTimeout
            let full = perCandidateTimeouts[model]?.full ?? fullTimeout
            let bound = (hasAlternative && !isLast) ? stall : full
            do {
                let refined = try await withRefinementTimeout(min(bound, max(2, remaining))) {
                    try await refine(model)
                }
                return outcome(refined, model, attempt)
            } catch {
                let refinerError = error as? TextRefinerError
                let kind = TextRefinerError.failureKind(of: error)
                lastKind = kind
                if refinerError?.isProviderLevelFailure == true {
                    let failedProvider = Self.provider(of: model)
                    deadProviders.insert(failedProvider)
                    providerFailures[failedProvider] = kind
                    let why = refinerError?.isAuthFailure == true ? "rejected the API key" : "is out of credit"
                    guard !isLast, let next = nextLive(after: index) else {
                        log("refinement \(why), falling back to raw text (model=\(model), kind=\(kind.rawValue), elapsed=\(fmt(elapsed()))s): \(error)")
                        return outcome(nil, model, attempt)
                    }
                    log("refinement \(why) (model=\(model), kind=\(kind.rawValue), elapsed=\(fmt(elapsed()))s): \(error) — switching provider to \(candidates[next])")
                    index = next
                    if let onProviderSwitch {
                        onProviderSwitch(attempt + 1, candidates[next], failedProvider, kind)
                    } else {
                        onRetry(attempt + 1, candidates[next])
                    }
                    continue
                }
                if isLast {
                    log("refinement failed after \(maxAttempts) attempts, falling back to raw text (model=\(model), kind=\(kind.rawValue), elapsed=\(fmt(elapsed()))s): \(error)")
                    return outcome(nil, model, attempt)
                }
                let nextIndex = nextLive(after: index) ?? index
                let next = candidates[nextIndex]
                log("refinement attempt \(attempt)/\(maxAttempts) failed (model=\(model), kind=\(kind.rawValue), elapsed=\(fmt(elapsed()))s): \(error) — retrying with \(next)")
                onRetry(attempt + 1, next)
                if next == model && sameModelBackoff > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(sameModelBackoff * 1_000_000_000))
                }
                index = nextIndex
            }
        }
        return outcome(nil, lastModel, maxAttempts)
    }
}

/// How long a healthy refinement takes, per model, by input length — fitted
/// to the 2026-12-03 measurements (92 real-shaped cases, sequential calls).
/// Timeouts and the progress indicator are derived from this instead of one
/// fixed number tuned for the Gemini lite models.
public enum RefinementLatency {
    /// Median seconds for a healthy call.
    public static func expectedSeconds(model: String, characters: Int) -> TimeInterval {
        let n = Double(characters)
        switch model {
        // gpt-6.1-terra: <60 chars ~4.0s, 500-999 ~9.1s, 1000+ ~14.6s.
        case let m where m.hasPrefix("gpt-6.1-terra"): return 4 + n * 0.0075
        // gpt-5.4-mini / Gemini lite: ~0.8s short, ~2.7s at 1,500 chars.
        case let m where m.hasPrefix("gpt-5.4-mini") || m.contains("flash-lite"): return 1 + n * 0.0015
        default: return 3 + n / 150
        }
    }

    /// (stall, full) bounds for one attempt: a call quiet for twice its
    /// expected time is presumed hung when another model is left to try; the
    /// last attempt gets three times expected. `floor` is the user-facing
    /// minimum (Settings' stored timeout).
    public static func bounds(model: String, characters: Int, floor: TimeInterval) -> (stall: TimeInterval, full: TimeInterval) {
        let expected = expectedSeconds(model: model, characters: characters)
        let full = max(floor, expected * 3 + 5)
        let stall = min(full, max(8, expected * 2 + 4))
        return (stall, full)
    }
}
