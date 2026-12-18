import Foundation
import HwhisperCore

/// Persisted "텍스트 정제" settings (§4 M2). Mirrors `HotkeyMode`'s
/// UserDefaults-backed pattern (see `SingleKeyHotkey.swift`). The API key
/// itself is never stored here — it lives in `CredentialStore` (an
/// owner-only-permissioned file, not the Keychain — see that type's doc
/// comment for why), keyed per provider so switching providers doesn't
/// clobber a previously saved key.
enum RefinementSettings {
    private static let enabledKey = "refinementEnabled"
    private static let providerKey = "refinementProvider"
    private static let modelKey = "refinementModel"
    private static let customEndpointKey = "refinementCustomEndpoint"
    private static let timeoutKey = "refinementTimeout"
    private static let styleKey = "refinementStyle"
    // 8s was too tight: normal refines take 2–5s, but an occasional slow/long
    // Gemini call crossed 8s and fell back to RAW (unrefined, filler-laden text
    // inserted — real user complaint, confirmed by "…elapsed=8.07s: timedOut"
    // in the log). 20s waits out the slow tail so refinement actually lands;
    // normal calls are unaffected. (No Settings UI exposes this — the stored
    // `refinementTimeout` default is only overridable via defaults write.)
    static let defaultTimeout: TimeInterval = 20

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var provider: RefinerProvider {
        get {
            guard let raw = UserDefaults.standard.string(forKey: providerKey),
                  let provider = RefinerProvider(rawValue: raw) else {
                return .gemini
            }
            return provider
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: providerKey) }
    }

    /// Model name for the current provider; falls back to that provider's
    /// preset default until the user explicitly picks one. Stored PER
    /// PROVIDER: a single shared key meant switching Gemini → OpenAI kept
    /// sending "gemini-3.1-flash-lite" to OpenAI (an instant 404).
    static var model: String {
        get { model(for: provider) }
        set { UserDefaults.standard.set(newValue, forKey: modelKey(for: provider)) }
    }

    static func model(for provider: RefinerProvider) -> String {
        migrateLegacyModelIfNeeded()
        let stored = UserDefaults.standard.string(forKey: modelKey(for: provider))
        guard let stored, !stored.isEmpty, !retiredModels.contains(stored),
              !belongsToAnotherProvider(stored, provider: provider) else {
            return provider.defaultModel
        }
        return stored
    }

    /// The provider a model name obviously belongs to, by naming convention.
    /// nil for names that don't identify one (Groq/Ollama/custom models).
    private static func owner(of model: String) -> RefinerProvider? {
        if model.hasPrefix("gemini-") { return .gemini }
        if model.hasPrefix("gpt-") { return .openai }
        return nil
    }

    /// A Gemini name saved under OpenAI (or the reverse) is a leftover, never a
    /// choice — sending it is an instant 404 (seen in the v0.2.21 E2E run).
    private static func belongsToAnotherProvider(_ model: String, provider: RefinerProvider) -> Bool {
        guard let owner = owner(of: model) else { return false }
        return owner != provider && (provider == .gemini || provider == .openai)
    }

    /// Models the app no longer uses. A saved selection of one falls back to
    /// the provider default instead of being sent (gemini-3.1-flash-lite:
    /// retired 2026-12-04 — hours of 503s and unstable output, shutdown due).
    private static let retiredModels: Set<String> = ["gemini-3.1-flash-lite", "gemini-2.5-flash"]

    private static func modelKey(for provider: RefinerProvider) -> String {
        "\(modelKey).\(provider.rawValue)"
    }

    /// One-time move of the old shared `refinementModel` value onto the
    /// provider that was selected when it was written.
    private static func migrateLegacyModelIfNeeded() {
        let defaults = UserDefaults.standard
        guard let legacy = defaults.string(forKey: modelKey) else { return }
        // Move the value to the provider it names, not whichever provider
        // happens to be selected at first launch (the v0.2.21 E2E run copied
        // "gemini-3.5-flash-lite" onto OpenAI that way).
        let target = owner(of: legacy) ?? provider
        if !legacy.isEmpty, defaults.string(forKey: modelKey(for: target)) == nil {
            defaults.set(legacy, forKey: modelKey(for: target))
        }
        defaults.removeObject(forKey: modelKey)
    }

    /// Only consulted when `provider == .custom`.
    static var customEndpoint: String {
        get { UserDefaults.standard.string(forKey: customEndpointKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: customEndpointKey) }
    }

    /// Refinement timeout in seconds; falls back to `defaultTimeout` (AC2:
    /// timeout → raw fallback, default 20s).
    static var timeout: TimeInterval {
        get {
            let stored = UserDefaults.standard.double(forKey: timeoutKey)
            return stored > 0 ? stored : defaultTimeout
        }
        set { UserDefaults.standard.set(newValue, forKey: timeoutKey) }
    }

    /// 정제 강도: 기본 다듬기(필러 제거/문장부호) 대비, 구조화는 나열·화제
    /// 전환을 목록/단락으로 재구성한다. 기본값은 `.polish` (기존 동작 유지).
    static var refinementStyle: RefinementStyle {
        get {
            guard let raw = UserDefaults.standard.string(forKey: styleKey),
                  let style = RefinementStyle(rawValue: raw) else {
                return .polish
            }
            return style
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: styleKey) }
    }

    /// Resolved chat-completions endpoint for `provider` (custom providers
    /// use the user-entered `customEndpoint`).
    static func endpoint(for provider: RefinerProvider) -> String {
        provider == .custom ? customEndpoint : provider.defaultEndpoint
    }

    /// API key access, delegated to `CredentialStore` (never UserDefaults,
    /// never the Keychain), scoped per provider.
    static func apiKey(for provider: RefinerProvider) -> String? {
        CredentialStore.read(account: provider.rawValue)
    }

    static func setAPIKey(_ value: String, for provider: RefinerProvider) {
        CredentialStore.save(value, account: provider.rawValue)
        NotificationCenter.default.post(name: .refinementAPIKeyDidChange, object: nil)
        // A new key may fix a rejected key or an empty account: stop skipping
        // the provider so the next dictation tries it right away.
        clearProviderFailure(provider)
    }

    /// Forgets `provider`'s account-level failure (`ProviderHealth`) and
    /// refreshes the usage views that show it. Called when the user saves a
    /// key or a connection test for that provider passes.
    static func clearProviderFailure(_ provider: RefinerProvider) {
        if ProviderHealth.shared.clear(provider: provider.rawValue) {
            HwhisperLog.log("refinement: \(provider.rawValue) failure state cleared by user action")
            NotificationCenter.default.post(name: .refinementUsageDidChange, object: nil)
        }
    }
}

extension Notification.Name {
    /// Posted after an API key is (re)saved so `AppDelegate` can drop its
    /// in-memory key cache and pick up the new value on the next refinement.
    static let refinementAPIKeyDidChange = Notification.Name("refinementAPIKeyDidChange")
}

/// "인식 언어" setting (§4 M2 — English-utterance breakage pain point).
/// `RecognitionLanguageMode` itself lives in `HwhisperCore` (platform
/// agnostic); this Mac-only extension adds UserDefaults persistence and
/// display strings for the Settings picker.
extension RecognitionLanguageMode: CaseIterable {
    public static var allCases: [RecognitionLanguageMode] { [.korean, .english, .auto] }

    private static let defaultsKey = "recognitionLanguageMode"

    /// Persisted selection, defaulting to Korean (§4: matches the app's
    /// primary audience and the engine's current locale-scoped behavior).
    static var current: RecognitionLanguageMode {
        get {
            switch UserDefaults.standard.string(forKey: defaultsKey) {
            case "english": .english
            case "auto": .auto
            default: .korean
            }
        }
        set {
            let raw: String
            switch newValue {
            case .korean: raw = "korean"
            case .english: raw = "english"
            case .auto: raw = "auto"
            }
            UserDefaults.standard.set(raw, forKey: defaultsKey)
        }
    }

    var displayName: String {
        switch self {
        case .korean: "한국어"
        case .english: "영어"
        case .auto: "자동 (현재 한국어 우선)"
        }
    }
}

extension Notification.Name {
    /// Posted after a refinement's usage row is written.
    static let refinementUsageDidChange = Notification.Name("refinementUsageDidChange")
}
