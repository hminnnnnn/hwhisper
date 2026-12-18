import Foundation
import HwhisperCore

/// User-facing Korean wording for refinement failures. Built only from the
/// failure kind and the provider's display name — never from an error string
/// or response body (함정 29).
extension RefinementFailureKind {
    /// Short label for an account-level state ("크레딧 없음"), nil otherwise.
    var accountStateLabel: String? {
        switch self {
        case .outOfCredit: "크레딧 없음"
        case .keyRejected: "API 키 거부"
        default: nil
        }
    }

    /// Why the raw transcript was inserted instead of a refined one.
    func rawFallbackMessage(provider: String) -> String {
        switch self {
        case .outOfCredit: "\(provider) 크레딧이 없어 원문을 그대로 썼습니다. 콘솔에서 결제 상태를 확인하세요."
        case .keyRejected: "\(provider) API 키가 거부되어 원문을 그대로 썼습니다. 설정에서 키를 확인하세요."
        case .rateLimited: "\(provider) 요청 한도에 걸려 원문을 그대로 썼습니다. 잠시 후 다시 시도하세요."
        case .overloaded: "\(provider) 서버가 과부하라 원문을 그대로 썼습니다."
        case .timedOut: "정제가 너무 오래 걸려 원문을 그대로 썼습니다."
        case .network: "네트워크 연결 문제로 원문을 그대로 썼습니다."
        case .other: "정제에 실패해 원문을 그대로 썼습니다."
        }
    }
}

enum RefinementFailureText {
    /// Display name for a provider label ("openai" → "OpenAI").
    static func providerName(_ label: String) -> String {
        RefinerProvider(rawValue: label)?.displayName ?? label
    }

    /// `name` + 로/으로, by the final sound: Hangul by its final consonant
    /// (none or ㄹ → 로), Latin by its last letter ("Gemini로", "Groq으로").
    static func withRo(_ name: String) -> String {
        guard let last = name.trimmingCharacters(in: CharacterSet(charactersIn: " )")).last else { return name }
        if let scalar = last.unicodeScalars.first, (0xAC00...0xD7A3).contains(scalar.value) {
            let jong = (scalar.value - 0xAC00) % 28
            return name + (jong == 0 || jong == 8 ? "로" : "으로")
        }
        return name + ("aeiouylAEIOUYL".contains(last) ? "로" : "으로")
    }
}
