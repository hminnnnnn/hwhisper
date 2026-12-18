import Foundation

/// Context passed to a refiner to protect personal-dictionary terms from being
/// re-mangled or translated (§3, N-3/N-4).
///
/// Intentionally carries NO app/frontmost-bundle identifier: refinement must
/// never adapt the transcript to whichever app is focused, and feeding the app
/// name in only ever risked leaking it into the output (removed for good).
public struct RefinementContext: Sendable, Equatable {
    /// Personal-dictionary terms passed as protected spans (N-3).
    public let protectedTerms: [String]

    public init(protectedTerms: [String] = []) {
        self.protectedTerms = protectedTerms
    }
}

public enum TextRefinerError: Error, Sendable {
    case timedOut
    case unavailable
    case requestFailed(String)

    /// HTTP status when the failure was an HTTP error response
    /// (`requestFailed("HTTP 503…")`), else nil.
    public var httpStatus: Int? {
        guard case .requestFailed(let detail) = self, detail.hasPrefix("HTTP ") else { return nil }
        return Int(detail.dropFirst(5).prefix(while: \.isNumber))
    }

    /// The API key itself was refused (401/403). Retrying — on any model —
    /// can't fix that, so the pipeline stops and inserts raw right away.
    public var isAuthFailure: Bool {
        httpStatus == 401 || httpStatus == 403
    }

    /// The account is out of credit or past its spending limit (OpenAI
    /// answers 429 `insufficient_quota`, or since 2026-12 the prepaid-credit
    /// code `credit_balance_exhausted`; some proxies use 402). Unlike a
    /// rate-limit 429 this doesn't clear in seconds, so nothing else on the
    /// same key is worth trying either.
    public var isQuotaExhausted: Bool {
        guard case .requestFailed(let detail) = self, let status = httpStatus else { return false }
        if status == 402 { return true }
        let lower = detail.lowercased()
        return status == 429 && (lower.contains("insufficient_quota") || lower.contains("credit_balance")
            || lower.contains("no credits") || lower.contains("billing"))
    }

    /// The failure belongs to the provider account, not to one model: every
    /// model behind the same key would fail the same way.
    public var isProviderLevelFailure: Bool { isAuthFailure || isQuotaExhausted }
}

/// Refinement engine abstraction (Decision d). Concrete engines:
/// `PassthroughRefiner` (guaranteed floor) and `OpenAICompatibleRefiner`
/// (one client for Gemini/Groq/Ollama/custom — the planned separate
/// `LocalLLMRefiner`/`CloudRefiner` split never became necessary).
public protocol TextRefiner: Sendable {
    func refine(_ text: String, context: RefinementContext) async throws -> String
}

/// Guaranteed-floor refiner: returns the raw transcript unmodified.
/// Used offline, on timeout, on quota-exhaustion, or when refinement is off.
public struct PassthroughRefiner: TextRefiner {
    public init() {}

    public func refine(_ text: String, context: RefinementContext) async throws -> String {
        text
    }
}
