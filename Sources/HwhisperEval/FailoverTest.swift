import Foundation
import HwhisperCore

/// `--refine-failover-test`: drives `RefinementFailover` (the app's real retry
/// policy) with scripted fake refiners — 503s, stalls, key rejection — since
/// the real failures it handles can't be summoned on demand. Timeouts are
/// scaled down to sub-second so the whole run takes a few seconds. No network.
/// Exits 0 only if every scenario passes.
func runFailoverTest() async {
    final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var models: [String] = []
        func add(_ m: String) { lock.lock(); models.append(m); lock.unlock() }
        var list: [String] { lock.lock(); defer { lock.unlock() }; return models }
    }
    final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
        var list: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }
    enum Step: Sendable { case ok, http(Int), error(String), stall(Double), slowOK(Double) }

    struct Scenario {
        let name: String
        let candidates: [String]
        let script: [String: [Step]]   // per-model steps, consumed in order
        var stall: Double = 0.3
        var full: Double = 2.0
        var budget: Double = 45
        let check: (RefinementFailover.Outcome, [String], Double, [String]) -> String?   // nil = pass
    }

    let scenarios: [Scenario] = [
        Scenario(name: "주 모델 정상 → 1회로 끝, 재시도 로그 없음",
                 candidates: ["A", "B"], script: ["A": [.ok]]) { o, calls, _, lines in
            o.refined != nil && o.model == "A" && calls == ["A"] && lines.isEmpty ? nil : "\(o.model) \(calls) \(lines.count)"
        },
        Scenario(name: "주 모델 503 → 즉시 다른 모델로 성공",
                 candidates: ["A", "B"], script: ["A": [.http(503)], "B": [.ok]]) { o, calls, t, _ in
            o.refined != nil && o.model == "B" && calls == ["A", "B"] && t < 0.5 ? nil : "\(o.model) \(calls) t=\(t)"
        },
        Scenario(name: "주 모델 응답 없음(멈춤) → 정체 한도에서 끊고 다른 모델",
                 candidates: ["A", "B"], script: ["A": [.stall(30)], "B": [.ok]]) { o, calls, t, _ in
            o.refined != nil && o.model == "B" && t >= 0.3 && t < 0.8 ? nil : "\(o.model) \(calls) t=\(t)"
        },
        Scenario(name: "키 거부(403) → 재시도 없이 즉시 원문",
                 candidates: ["A", "B"], script: ["A": [.http(403)]]) { o, calls, _, lines in
            o.refined == nil && calls == ["A"] && lines.count == 1 && lines[0].contains("rejected the API key") ? nil : "\(calls) \(lines)"
        },
        Scenario(name: "모델 없음(404) → 다른 모델로 성공",
                 candidates: ["A", "B"], script: ["A": [.http(404)], "B": [.ok]]) { o, calls, _, _ in
            o.refined != nil && o.model == "B" ? nil : "\(o.model) \(calls)"
        },
        Scenario(name: "전부 실패 → 3회, A·B·A 순환 후 원문",
                 candidates: ["A", "B"], script: ["A": [.http(503), .http(503)], "B": [.http(503)]]) { o, calls, _, lines in
            o.refined == nil && o.attempts == 3 && calls == ["A", "B", "A"] && lines.last?.contains("failed after 3 attempts") == true ? nil : "\(calls) \(lines)"
        },
        Scenario(name: "대체 모델 없음 → 같은 모델 재시도 전 백오프",
                 candidates: ["A"], script: ["A": [.http(503), .ok]]) { o, calls, t, _ in
            o.refined != nil && calls == ["A", "A"] && t >= 0.2 ? nil : "\(calls) t=\(t)"
        },
        Scenario(name: "마지막 시도는 정체 한도가 아니라 전체 한도",
                 candidates: ["A", "B"], script: ["A": [.http(503), .slowOK(0.6)], "B": [.http(503)]]) { o, calls, _, _ in
            o.refined != nil && o.attempts == 3 && calls == ["A", "B", "A"] ? nil : "\(o.attempts) \(calls)"
        },
        Scenario(name: "대체 모델 없으면 첫 시도부터 전체 한도(느린 정상 응답 안 끊음)",
                 candidates: ["A"], script: ["A": [.slowOK(0.6)]]) { o, calls, _, _ in
            o.refined != nil && calls == ["A"] ? nil : "\(calls)"
        },
        Scenario(name: "전체 예산 소진 → 3회 전에 원문",
                 candidates: ["A", "B"], script: ["A": [.stall(30), .stall(30)], "B": [.stall(30)]],
                 stall: 1.0, full: 1.0, budget: 1.5) { o, calls, t, lines in
            o.refined == nil && calls.count < 3 && t < 2.5 && lines.last?.contains("budget exhausted") == true ? nil : "\(calls) t=\(t) \(lines)"
        },
        // Provider-level failures (2026-12-08): the account, not the model, is
        // the problem, so the same provider's other models are skipped.
        Scenario(name: "OpenAI 크레딧 소진(429 insufficient_quota) → OpenAI 다른 모델 건너뛰고 Gemini",
                 candidates: ["openai:t", "openai:m", "gemini:g"],
                 script: ["openai:t": [.error("HTTP 429: code insufficient_quota · You exceeded your current quota")], "gemini:g": [.ok]]) { o, calls, _, lines in
            o.refined != nil && o.model == "gemini:g" && calls == ["openai:t", "gemini:g"] && lines.first?.contains("out of credit") == true ? nil : "\(o.model) \(calls) \(lines)"
        },
        // 2026-12-18 실사용: 선불 크레딧이 바닥나면 OpenAI가 이 코드를 보냄 —
        // insufficient_quota만 보던 판별이 놓쳐 mini까지 헛시도(1~3초)한 뒤 Gemini로 갔다.
        Scenario(name: "OpenAI 선불 크레딧 소진(429 credit_balance_exhausted) → 곧장 Gemini",
                 candidates: ["openai:t", "openai:m", "gemini:g"],
                 script: ["openai:t": [.error("HTTP 429: code credit_balance_exhausted — You have no credits remaining.")], "gemini:g": [.ok]]) { o, calls, _, lines in
            o.refined != nil && o.model == "gemini:g" && calls == ["openai:t", "gemini:g"] && lines.first?.contains("out of credit") == true ? nil : "\(o.model) \(calls) \(lines)"
        },
        Scenario(name: "OpenAI 키 거부(401) → Gemini로 성공",
                 candidates: ["openai:t", "openai:m", "gemini:g"],
                 script: ["openai:t": [.http(401)], "gemini:g": [.ok]]) { o, calls, _, _ in
            o.refined != nil && calls == ["openai:t", "gemini:g"] ? nil : "\(o.model) \(calls)"
        },
        Scenario(name: "크레딧 소진인데 다른 공급자 없음 → 같은 키 재시도 없이 원문",
                 candidates: ["openai:t", "openai:m"],
                 script: ["openai:t": [.error("HTTP 429: code insufficient_quota")]]) { o, calls, _, lines in
            o.refined == nil && calls == ["openai:t"] && lines.count == 1 && lines[0].contains("out of credit") ? nil : "\(calls) \(lines)"
        },
        Scenario(name: "일반 요율 429 → 공급자 유지, 같은 공급자 다음 모델",
                 candidates: ["openai:t", "openai:m", "gemini:g"],
                 script: ["openai:t": [.http(429)], "openai:m": [.ok]]) { o, calls, _, _ in
            o.refined != nil && calls == ["openai:t", "openai:m"] ? nil : "\(o.model) \(calls)"
        },
        Scenario(name: "남은 공급자가 하나면 그 모델은 정체 한도 아닌 전체 한도",
                 candidates: ["openai:t", "gemini:g"],
                 script: ["openai:t": [.error("HTTP 429: code insufficient_quota")], "gemini:g": [.slowOK(0.6)]]) { o, calls, _, _ in
            o.refined != nil && calls == ["openai:t", "gemini:g"] ? nil : "\(o.model) \(calls)"
        },
        // 2026-12-18: the caller remembers account-level failures across
        // dictations (`ProviderHealth`) and explains a raw fallback, so the
        // outcome must say which provider failed how, and why it ended raw.
        Scenario(name: "결과에 공급자 단위 실패 보고(OpenAI 크레딧 없음 → Gemini 성공)",
                 candidates: ["openai:t", "openai:m", "gemini:g"],
                 script: ["openai:t": [.error("HTTP 429: code credit_balance_exhausted")], "gemini:g": [.ok]]) { o, _, _, _ in
            o.refined != nil && o.providerFailures == ["openai": .outOfCredit] ? nil : "\(o.providerFailures)"
        },
        Scenario(name: "키 거부는 keyRejected로 보고, 원문 사유도 keyRejected",
                 candidates: ["openai:t", "openai:m"],
                 script: ["openai:t": [.http(401)]]) { o, _, _, _ in
            o.refined == nil && o.providerFailures == ["openai": .keyRejected] && o.lastFailureKind == .keyRejected ? nil : "\(o.providerFailures) \(String(describing: o.lastFailureKind))"
        },
        Scenario(name: "일반 503은 공급자 실패로 보고 안 함, 원문 사유 = overloaded",
                 candidates: ["A", "B"], script: ["A": [.http(503), .http(503)], "B": [.http(503)]]) { o, _, _, _ in
            o.refined == nil && o.providerFailures.isEmpty && o.lastFailureKind == .overloaded ? nil : "\(o.providerFailures) \(String(describing: o.lastFailureKind))"
        },
        Scenario(name: "OpenAI 크레딧 없음 + Gemini 타임아웃 → 원문 사유 = 마지막 실패(timedOut)",
                 candidates: ["openai:t", "gemini:g"],
                 script: ["openai:t": [.error("HTTP 429: code insufficient_quota")], "gemini:g": [.stall(30), .stall(30)]],
                 full: 0.4) { o, _, _, _ in
            o.refined == nil && o.providerFailures == ["openai": .outOfCredit] && o.lastFailureKind == .timedOut ? nil : "\(o.providerFailures) \(String(describing: o.lastFailureKind))"
        },
    ]

    print("╔══════ REFINEMENT FAILOVER TEST (\(scenarios.count) scenarios, fake refiners, no network) ══════╗")
    var passed = 0
    for s in scenarios {
        let calls = Calls()
        let lines = Lines()
        let counters = Calls()   // reuse as per-model consumption record
        let script = s.script
        let failover = RefinementFailover(
            candidates: s.candidates, overallBudget: s.budget,
            stallTimeout: s.stall, fullTimeout: s.full, sameModelBackoff: 0.2
        )
        let start = Date()
        let outcome = await failover.run(
            refine: { model in
                calls.add(model)
                counters.add(model)
                let index = counters.list.filter { $0 == model }.count - 1
                let steps = script[model] ?? []
                let step = index < steps.count ? steps[index] : .http(500)
                switch step {
                case .ok: return "refined by \(model)"
                case .http(let code): throw TextRefinerError.requestFailed("HTTP \(code)")
                case .error(let detail): throw TextRefinerError.requestFailed(detail)
                case .stall(let sec), .slowOK(let sec):
                    try await Task.sleep(nanoseconds: UInt64(sec * 1_000_000_000))
                    if case .stall = step { throw TextRefinerError.timedOut }
                    return "refined by \(model)"
                }
            },
            log: { lines.add($0) }
        )
        let t = Date().timeIntervalSince(start)
        if let why = s.check(outcome, calls.list, t, lines.list) {
            print("[❌] \(s.name) — \(why)")
        } else {
            passed += 1
            print("[✅] \(s.name) — 호출 \(calls.list.joined(separator: "→")) · \(String(format: "%.2f", t))s")
        }
    }

    // Error parsing the policy depends on.
    let parse: [(TextRefinerError, Int?, Bool)] = [
        (.requestFailed("HTTP 503"), 503, false),
        (.requestFailed("HTTP 403: PERMISSION_DENIED"), 403, true),
        (.requestFailed("HTTP 401"), 401, true),
        (.requestFailed("URLError -1009 contacting host"), nil, false),
        (.timedOut, nil, false),
    ]
    let quota: [(TextRefinerError, Bool)] = [
        (.requestFailed("HTTP 429: code insufficient_quota · You exceeded your current quota"), true),
        (.requestFailed("HTTP 402"), true),
        (.requestFailed("HTTP 429: code rate_limit_exceeded"), false),
        (.requestFailed("HTTP 429: RESOURCE_EXHAUSTED"), false),
        (.requestFailed("HTTP 503"), false),
    ]
    var parseOK = true
    for (e, status, auth) in parse where e.httpStatus != status || e.isAuthFailure != auth {
        parseOK = false
        print("[❌] 오류 파싱 — \(e): status=\(String(describing: e.httpStatus)) auth=\(e.isAuthFailure)")
    }
    for (e, q) in quota where e.isQuotaExhausted != q {
        parseOK = false
        print("[❌] 크레딧 소진 판별 — \(e): \(e.isQuotaExhausted)")
    }
    if parseOK { passed += 1; print("[✅] 오류 파싱 — HTTP 상태·키 거부·크레딧 소진 판별 \(parse.count + quota.count)종") }

    // Failure kinds the user-facing raw-fallback message is chosen by.
    let kinds: [(TextRefinerError, RefinementFailureKind)] = [
        (.requestFailed("HTTP 429: code credit_balance_exhausted — You have no credits remaining."), .outOfCredit),
        (.requestFailed("HTTP 402"), .outOfCredit),
        (.requestFailed("HTTP 401"), .keyRejected),
        (.requestFailed("HTTP 403: PERMISSION_DENIED"), .keyRejected),
        (.requestFailed("HTTP 429: code rate_limit_exceeded"), .rateLimited),
        (.requestFailed("HTTP 503"), .overloaded),
        (.requestFailed("HTTP 500"), .overloaded),
        (.timedOut, .timedOut),
        (.requestFailed("URLError -1009 contacting api.openai.com"), .network),
        (.requestFailed("transport error (Foo)"), .network),
        (.requestFailed("HTTP 404"), .other),
        (.requestFailed("empty completion"), .other),
        (.unavailable, .other),
    ]
    var kindsOK = true
    for (e, k) in kinds where e.failureKind != k {
        kindsOK = false
        print("[❌] 실패 종류 분류 — \(e): \(e.failureKind) (기대 \(k))")
    }
    if TextRefinerError.failureKind(of: CancellationError()) != .other { kindsOK = false; print("[❌] 실패 종류 분류 — 비정제 오류") }
    if kindsOK { passed += 1; print("[✅] 실패 종류 분류 \(kinds.count + 1)종") }

    // ProviderHealth cooldown, driven by an injected clock (no sleeping).
    var healthFails: [String] = []
    do {
        let h = ProviderHealth(cooldown: 600)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let chain = ["openai:t", "openai:m", "gemini:g"]
        if h.filter(candidates: chain, now: t0).kept != chain { healthFails.append("상태 없음인데 건너뜀") }
        h.recordFailure(provider: "gemini", kind: .overloaded, at: t0)
        if h.state(for: "gemini") != nil { healthFails.append("503을 공급자 실패로 기억함") }
        h.recordFailure(provider: "openai", kind: .outOfCredit, at: t0)
        let f1 = h.filter(candidates: chain, now: t0.addingTimeInterval(60))
        if f1.kept != ["gemini:g"] || f1.skipped.map(\.provider) != ["openai"] { healthFails.append("쿨다운 중 건너뛰기: \(f1.kept)") }
        if h.filter(candidates: ["openai:t", "openai:m"], now: t0.addingTimeInterval(60)).kept != ["openai:t", "openai:m"] {
            healthFails.append("전부 쿨다운이면 원래 목록 유지 안 됨")
        }
        let f2 = h.filter(candidates: chain, now: t0.addingTimeInterval(601))
        if f2.kept != chain { healthFails.append("10분 뒤 재시도(탐침) 안 함: \(f2.kept)") }
        // Probe fails again → cooldown restarts from the new failure, `since` kept.
        let t1 = t0.addingTimeInterval(601)
        h.recordFailure(provider: "openai", kind: .outOfCredit, at: t1)
        if h.state(for: "openai")?.since != t0 { healthFails.append("재실패 시 since가 바뀜") }
        if !h.isCoolingDown("openai", now: t1.addingTimeInterval(599)) { healthFails.append("재실패 후 쿨다운 재시작 안 됨") }
        if h.isCoolingDown("openai", now: t1.addingTimeInterval(600)) { healthFails.append("재실패 후 10분 지나도 쿨다운") }
        // Probe succeeds → cleared, returned once for the recovery log.
        if h.recordSuccess(provider: "openai")?.since != t0 { healthFails.append("회복 시 이전 상태 반환 안 함") }
        if h.recordSuccess(provider: "openai") != nil || h.state(for: "openai") != nil { healthFails.append("회복 후 상태 남음") }
        // Clearing (new key saved / connection test passed).
        h.recordFailure(provider: "openai", kind: .keyRejected, at: t0)
        if !h.clear(provider: "openai") || h.isCoolingDown("openai", now: t0) { healthFails.append("키 변경 시 해제 안 됨") }
    }
    if healthFails.isEmpty {
        passed += 1
        print("[✅] 공급자 쿨다운 — 건너뛰기·전부면 유지·10분 뒤 탐침·재실패 시 since 유지·회복·키 변경 해제")
    } else {
        print("[❌] 공급자 쿨다운 — \(healthFails.joined(separator: " / "))")
    }

    let total = scenarios.count + 3
    print("╠════════════════════════════════════════════════════════════════╣")
    print("  \(passed)/\(total) \(passed == total ? "PASS ✅" : "FAIL ❌")")
    exit(passed == total ? 0 : 1)
}

/// `--refine-failover-live`: one real-API pass of the same policy across
/// providers. The chosen model is a Gemini name that doesn't exist, so Gemini
/// answers a real 404 and the policy must land on the first entry of
/// `RefinerProvider.failoverChain` whose provider has a key (OpenAI when
/// credentials.json has one) — exercising the OpenAI request dialect for real.
func runFailoverLive() async {
    let credURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Hwhisper/credentials.json")
    guard let data = try? Data(contentsOf: credURL),
          let keys = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let geminiKey = keys["gemini"], !geminiKey.isEmpty else {
        print("credentials.json 에 gemini 키가 없습니다"); exit(2)
    }
    let missing = RefinerTarget(provider: .gemini, model: "gemini-does-not-exist")
    var targets = [missing.label: missing]
    var candidates = [missing.label]
    for t in RefinerProvider.failoverChain where keys[t.provider.rawValue]?.isEmpty == false {
        targets[t.label] = t; candidates.append(t.label)
    }
    let input = "음 그러니까 내일 회의는 어 세 시에 하는 걸로 하자"
    let failover = RefinementFailover(
        candidates: candidates,
        stallTimeout: RefinementFailover.stallTimeout(forCharacters: input.count, fullTimeout: 20),
        fullTimeout: 20
    )
    let start = Date()
    let frozenTargets = targets
    let outcome = await failover.run(
        refine: { label in
            let t = frozenTargets[label]!
            let config = OpenAICompatibleRefinerConfig(
                endpoint: URL(string: t.provider.defaultEndpoint)!, model: t.model,
                apiKey: keys[t.provider.rawValue], timeout: 20, style: .polish, dialect: t.provider.requestDialect)
            return try await OpenAICompatibleRefiner(config: config).refine(input, context: .init())
        },
        log: { print("  log: \($0)") }
    )
    let t = String(format: "%.2f", Date().timeIntervalSince(start))
    let expected = candidates.count > 1 ? candidates[1] : "(대체 없음)"
    let ok = outcome.refined != nil && outcome.model == expected
    print("\(ok ? "✅" : "❌") 없는 모델 → \(outcome.model) (기대 \(expected), 시도 \(outcome.attempts)회, \(t)s), 출력 \(outcome.refined?.count ?? 0)자")
    exit(ok ? 0 : 1)
}
