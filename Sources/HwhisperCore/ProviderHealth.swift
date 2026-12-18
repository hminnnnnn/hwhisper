import Foundation

/// Why a refinement attempt failed, coarse enough to tell the user what to do
/// about it. Derived from `TextRefinerError` (never from a raw response body).
public enum RefinementFailureKind: String, Sendable {
    /// The account has no credit left (OpenAI 429 `insufficient_quota` /
    /// `credit_balance_exhausted`, 402).
    case outOfCredit
    /// The API key was refused (401/403).
    case keyRejected
    /// A plain rate limit (429 that isn't a quota/credit problem).
    case rateLimited
    /// The provider's servers answered 5xx.
    case overloaded
    case timedOut
    /// The request never got an HTTP answer (URLError / transport error).
    case network
    case other

    /// Failures that belong to the provider account rather than one model —
    /// every model behind the same key fails the same way until the user (or
    /// the billing cycle) fixes it.
    public var isProviderLevel: Bool { self == .outOfCredit || self == .keyRejected }
}

extension TextRefinerError {
    public var failureKind: RefinementFailureKind {
        switch self {
        case .timedOut: return .timedOut
        case .unavailable: return .other
        case .requestFailed(let detail):
            if isQuotaExhausted { return .outOfCredit }
            if isAuthFailure { return .keyRejected }
            if let status = httpStatus {
                if status == 429 { return .rateLimited }
                if (500..<600).contains(status) { return .overloaded }
                return .other
            }
            if detail.hasPrefix("URLError") || detail.hasPrefix("transport error") { return .network }
            return .other
        }
    }

    /// Kind for any error a refine attempt can throw (non-refiner errors,
    /// e.g. cancellation, are `.other`).
    public static func failureKind(of error: Error) -> RefinementFailureKind {
        (error as? TextRefinerError)?.failureKind ?? .other
    }
}

/// Provider-level failure memory shared across dictations, so a provider that
/// is out of credit or rejecting its key isn't asked first on every dictation
/// (2026-12-18: an OpenAI credit grant lapsed between billing periods and
/// every dictation paid +0.5–1.4s for a guaranteed 429 before reaching Gemini).
///
/// Policy: after a provider-level failure the provider is skipped for
/// `cooldown` (10 min). Once that passes, the next dictation tries it again
/// (one probe): success clears the state, another failure restarts the
/// cooldown but keeps `since` (start of the streak), which the UI shows.
/// In-memory only — an app restart forgets it, which costs one refused call.
/// Keys are provider labels (`RefinerProvider.rawValue`, the prefix of a
/// `RefinerTarget.label`). Thread-safe; `now` is injectable for tests.
public final class ProviderHealth: @unchecked Sendable {
    public struct State: Sendable, Equatable {
        public let kind: RefinementFailureKind
        /// First failure of the current streak.
        public let since: Date
        /// Most recent failure; the cooldown runs from here.
        public let lastFailure: Date

        public init(kind: RefinementFailureKind, since: Date, lastFailure: Date) {
            self.kind = kind
            self.since = since
            self.lastFailure = lastFailure
        }
    }

    /// How long a provider is skipped after a provider-level failure. Long
    /// enough that a dictation burst doesn't re-probe a dead account each
    /// time, short enough that a refilled credit is picked up within minutes
    /// without any user action.
    public static let defaultCooldown: TimeInterval = 600

    public static let shared = ProviderHealth()

    public let cooldown: TimeInterval
    private let lock = NSLock()
    private var states: [String: State] = [:]

    public init(cooldown: TimeInterval = ProviderHealth.defaultCooldown) {
        self.cooldown = cooldown
    }

    public func state(for provider: String) -> State? {
        lock.lock(); defer { lock.unlock() }
        return states[provider]
    }

    /// When `provider` may be tried again, or nil when it isn't failing.
    public func retryAfter(_ provider: String) -> Date? {
        state(for: provider).map { $0.lastFailure.addingTimeInterval(cooldown) }
    }

    public func isCoolingDown(_ provider: String, now: Date = Date()) -> Bool {
        guard let state = state(for: provider) else { return false }
        // A wall clock stepped backwards (NTP fix after wake) would put the
        // failure in the future and stretch the cooldown; treat that as over.
        return now >= state.lastFailure && now < state.lastFailure.addingTimeInterval(cooldown)
    }

    /// Records a failure. Only provider-level kinds are remembered — a 503 or
    /// timeout says nothing about the next call.
    public func recordFailure(provider: String, kind: RefinementFailureKind, at now: Date = Date()) {
        guard kind.isProviderLevel else { return }
        lock.lock(); defer { lock.unlock() }
        let since = states[provider]?.since ?? now
        states[provider] = State(kind: kind, since: since, lastFailure: now)
    }

    /// The provider answered: forget its failure. Returns the cleared state
    /// (so the caller can log the recovery once), or nil if it wasn't failing.
    @discardableResult
    public func recordSuccess(provider: String) -> State? {
        lock.lock(); defer { lock.unlock() }
        return states.removeValue(forKey: provider)
    }

    /// User action that may have fixed the provider (new key, passing
    /// connection test). Returns true when something was cleared.
    @discardableResult
    public func clear(provider: String) -> Bool {
        recordSuccess(provider: provider) != nil
    }

    /// Drops candidates (failover labels) whose provider is cooling down —
    /// but never all of them: when every candidate would go, the original
    /// list is kept and tried anyway (raw insertion without even trying is
    /// worse than one refused call).
    public func filter(candidates: [String], now: Date = Date()) -> (kept: [String], skipped: [(provider: String, state: State)]) {
        var kept: [String] = []
        var skipped: [(provider: String, state: State)] = []
        for label in candidates {
            let provider = RefinementFailover.provider(of: label)
            if isCoolingDown(provider, now: now), let s = state(for: provider) {
                if !skipped.contains(where: { $0.provider == provider }) { skipped.append((provider, s)) }
            } else {
                kept.append(label)
            }
        }
        if kept.isEmpty { return (candidates, []) }
        return (kept, skipped)
    }
}
