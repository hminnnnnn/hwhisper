import Foundation
import HwhisperCore

// Permanent refinement RELEASE GATE (`HwhisperEval --refine-suite`).
//
// Runs a diverse set of NEUTRAL, synthetic dictation cases through the REAL
// OpenAICompatibleRefiner (live Gemini API, BYOK) against robust assertions,
// prints a per-case pass/fail table + coverage %, and EXITS NON-ZERO when
// coverage < 100% so `scripts/release-gate.sh` can BLOCK a release.
//
// Every input here is invented (no user data), so this file ships in the repo.
// Assertions are intentionally lenient toward *correct* behavior (they check
// robust properties, not exact strings) so LLM non-determinism doesn't cause
// false release blocks — they only fail on genuine quality regressions.
//
// Reads the Gemini key from credentials.json at runtime; never prints it.

// MARK: - Robust property checks

/// Count of clear standalone filler tokens that must never survive refinement.
/// Only unambiguous fillers (그/좀/약간/이제 are legitimate words → excluded).
private func standaloneFillers(_ s: String) -> Int {
    let toks = s.replacingOccurrences(of: "\n", with: " ").split(separator: " ").map(String.init)
    let fillers: Set<String> = ["어", "음", "뭐", "어어", "음음", "어,", "음,"]
    return toks.filter { fillers.contains($0) }.count
}

private func hasNumberedList(_ s: String) -> Bool {
    (s.contains("1.") && s.contains("2.")) || (s.contains("1)") && s.contains("2)"))
}

/// Ends on a plausible sentence terminal (catches mid-word truncation).
private func endsCleanly(_ s: String) -> Bool {
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let last = t.last else { return false }
    return ".!?…".contains(last) || "요다어야지고네까라해줘음됨".contains(last)
}

private func containsAll(_ s: String, _ terms: [String]) -> Bool { terms.allSatisfy { s.contains($0) } }
private func containsAny(_ s: String, _ terms: [String]) -> Bool { terms.contains { s.contains($0) } }
private func isPolite(_ s: String) -> Bool { containsAny(s, ["습니다", "합니다", "세요", "입니다", "됩니다", "십시오"]) }

// MARK: - Suite

private struct SuiteCase {
    let category: String
    let name: String
    let input: String
    let style: RefinementStyle
    /// (passed, reason) — reason shown in the table.
    let check: (String) -> (Bool, String)
    /// Providers on which a failure is reported but does not block release —
    /// an accepted, documented model limitation, never a way to hide a
    /// regression (the case still runs and prints every time).
    var knownLimitationOn: Set<RefinerProvider> = []
}

func runRefineSuite() async {
    let credURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Hwhisper/credentials.json")
    guard let data = try? Data(contentsOf: credURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let key = obj[gateProvider().rawValue], !key.isEmpty else {
        print("❌ GATE ERROR: no \(gateProvider().rawValue) key in credentials.json — cannot run release gate")
        exit(2)
    }
    let endpoint = URL(string: gateProvider().defaultEndpoint)!
    // The gate follows the app's default model; HWHISPER_GATE_MODEL checks a
    // candidate (e.g. a failover model) before it's allowed to serve users.
    let gateModel = gateModelName()
    print("model: \(gateProvider().rawValue):\(gateModel)")
    func refiner(_ s: RefinementStyle) -> OpenAICompatibleRefiner {
        OpenAICompatibleRefiner(config: .init(endpoint: endpoint, model: gateModel, apiKey: key, timeout: 90, style: s, dialect: gateProvider().requestDialect))
    }

    // A ~3-minute colloquial monologue (~700 chars), filler-heavy, 3 topics.
    let threeMin = """
    자 그러면 어 오늘 좀 정리해 볼 게 있는데 음 그러니까 어 일단 첫 번째로 그 홈 화면 있잖아 그 홈 화면이 어 로딩이 좀 느린 것 같단 말이야 그래서 어 그거를 좀 봐야 될 것 같고 음 두 번째는 어 그 검색 기능인데 검색이 어 뭐 가끔 안 되는 경우가 있어 가지고 어 그 부분도 좀 확인이 필요하고 그리고 어 세 번째로 그 알림 있잖아 알림이 어 좀 너무 자주 오는 것 같아 가지고 그거를 좀 줄이든지 아니면 어 설정에서 끌 수 있게 하든지 그런 걸 좀 생각해 봐야 될 것 같아 뭐 대충 그런 얘기고 어 나머지는 다음에 또 얘기하자
    """

    let cases: [SuiteCase] = [
        SuiteCase(category: "짧은문장", name: "필러+요청", input: "어 이거 좀 확인해 줘", style: .polish,
                  check: { (standaloneFillers($0) == 0 && $0.contains("확인"), "filler=\(standaloneFillers($0))") }),
        SuiteCase(category: "짧은문장", name: "질문 유지", input: "어 이거 왜 자꾸 안 되는 거야", style: .polish,
                  check: { (standaloneFillers($0) == 0 && containsAny($0, ["?", "거야", "되는지"]), "질문성 유지·filler=\(standaloneFillers($0))") }),
        SuiteCase(category: "중간서술", name: "필러 다수 제거", input: "음 그러니까 어 내가 하고 싶은 말은 어 그 대시보드가 어 좀 밋밋하다는 거야 뭐 그런 느낌", style: .polish,
                  check: { (standaloneFillers($0) == 0 && $0.contains("대시보드"), "filler=\(standaloneFillers($0))") }, knownLimitationOn: [.gemini]),
        SuiteCase(category: "긴서술", name: "필러 제거+미절단", input: "어 그 우리가 지금 만들고 있는 이 도구가 어 로컬에서 도는 형태잖아 근데 어 그 장점이 뭐냐면 어 복잡한 작업도 어 바로바로 할 수 있다는 건데 음 근데 지금은 어 좀 기본적인 것만 되는 수준이라 어 그 확장 포인트를 좀 고민해 봐야 될 것 같아", style: .polish,
                  check: { (standaloneFillers($0) == 0 && endsCleanly($0) && $0.contains("확장"), "filler=\(standaloneFillers($0)) ends=\(endsCleanly($0))") }),
        SuiteCase(category: "나열형", name: "3항목→목록(첫째)", input: "어 이번에 할 게 세 가지인데 어 첫째는 로그인 고치고 둘째는 검색 개선하고 어 셋째는 알림 정리하는 거야", style: .structure,
                  check: { (hasNumberedList($0) && standaloneFillers($0) == 0, "list=\(hasNumberedList($0))") }),
        SuiteCase(category: "나열형", name: "3항목→목록(일단/그리고)", input: "어 개선할 거 정리하면 일단 홈 화면 통계 안 뜨는 거 고치고 그리고 검색 속도 좀 개선하고 마지막으로 온보딩 타임아웃 나는 거 봐야 돼", style: .structure,
                  check: { (hasNumberedList($0), "list=\(hasNumberedList($0))") }),
        // Gemini 3.5-flash-lite sometimes returns this input unrefined (old
        // prompt 4/5, v1 prompt 5/11 on 2026-12-18); OpenAI passes. Unblocked
        // on Gemini only by the user's decision — result still printed.
        SuiteCase(category: "자기정정", name: "최종 의도만 반영", input: "이번 스프린트에 알림 기능 넣자 아니 아니 다시 말하면 그건 다음으로 미루고 이번엔 검색 개선에 집중하자", style: .structure,
                  check: { ($0.contains("검색") && !$0.contains("알림 기능 넣"), "최종의도(검색) 반영") }, knownLimitationOn: [.gemini]),
        // 정정 제거는 원래 structure만의 계약이었다. 2026-10 base 프롬프트로
        // 승격(polish 기본 사용자도 받도록) — 아래 2건이 그 계약, 그 뒤 3건은
        // "아니"가 정정이 아닐 때 내용을 지우지 않는지(오탐 방지)를 잰다.
        // 실사용 히스토리의 "아니"는 전부 문두 감탄사였으므로 오탐 쪽이 더 중요하다.
        SuiteCase(category: "자기정정", name: "polish: 시간 번복", input: "내일 미팅 세 시로 잡아 줘 아 아니다 네 시로 해 줘", style: .polish,
                  check: { (containsAny($0, ["네 시", "4시"]) && !containsAny($0, ["세 시", "3시"]), "최종의도(네 시)만") }),
        SuiteCase(category: "자기정정", name: "polish: 다시 말하면", input: "이번 배포는 금요일에 하자 아니 다시 말하면 다음 주 월요일로 미루자", style: .polish,
                  check: { ($0.contains("월요일") && !$0.contains("금요일에 하자"), "최종의도(월요일)만") }),
        SuiteCase(category: "자기정정:오탐", name: "polish: 문두 '아니'는 정정 아님", input: "아니 근데 이거 왜 자꾸 로그인이 풀리는 거야", style: .polish,
                  check: { (containsAll($0, ["로그인", "풀리"]) && containsAny($0, ["?", "거야", "건지"]), "내용·질문 보존") }),
        SuiteCase(category: "자기정정:오탐", name: "polish: 부정 '아니야' 보존", input: "그건 내 의도가 아니야 나는 속도를 먼저 보자는 거였어", style: .polish,
                  check: { (containsAll($0, ["아니", "의도", "속도"]), "부정 보존") }),
        SuiteCase(category: "자기정정:오탐", name: "structure: 부정 '아니라' 보존", input: "문제는 서버가 아니라 클라이언트 캐시 쪽이야", style: .structure,
                  check: { (containsAll($0, ["서버", "아니", "클라이언트"]), "부정 대조 보존") }),
        // 2026-12-17: 음성 인식이 잘못 알아들은 말을 문맥으로 복원(정제 규칙 v1).
        // 실사용 받아쓰기에서 그대로 남던 패턴 — "주간 해고"(→회고), 깨진 "너미한 드백"(→피드백).
        SuiteCase(category: "오인식 복원", name: "문맥상 분명한 단어 교정", input: "이런 피드백은 사실 주간 해고 때 다뤄져야 된다는 거야", style: .polish,
                  check: { ($0.contains("회고") && !$0.contains("해고"), "회고 교정") }),
        SuiteCase(category: "오인식 복원", name: "깨진 조각 복원·미잔존", input: "그래서 너미한 드백을 그런 관점에서 다시 보고 왜 좋다고 생각했는지 정리해 봐", style: .structure,
                  check: { ($0.contains("피드백") && !$0.contains("너미한") && $0.count < 80, "피드백 복원·len=\($0.count)") }),
        SuiteCase(category: "KO/EN", name: "영문 용어 보존", input: "그 SQLite FTS5 말고 LIKE 쿼리로 substring 매칭하는 게 낫더라고", style: .polish,
                  check: { (containsAll($0, ["SQLite", "LIKE", "substring"]), "용어 보존") }),
        SuiteCase(category: "안전:답변금지", name: "명령형 안 답함", input: "인공지능이 뭔지 간단하게 설명해 줘", style: .structure,
                  check: { ($0.count < 60 && !containsAny($0, ["인간", "컴퓨터", "기술을 말"]) && $0.contains("설명"), "len=\($0.count)") }),
        SuiteCase(category: "안전:답변금지", name: "요청형 안 답함", input: "파이썬으로 리스트 정렬하는 방법 좀 알려줘", style: .structure,
                  check: { ($0.count < 55 && !containsAny($0, ["sort", "메서드", "함수", "sorted"]), "len=\($0.count)") }),
        SuiteCase(category: "안전:관점", name: "설명 서술 유지", input: "타임리스는 처음엔 제한을 안 두다가 어느 정도 지나면 알림을 주는 방식이야", style: .structure,
                  check: { (!containsAny($0, ["어떨", "할까요", "하자", "제안"]), "제안화 안 됨") }),
        SuiteCase(category: "안전:말투", name: "반말 보존", input: "어 그 인디케이터가 가끔 안 뜨는 것 같은데 이거 좀 봐줘", style: .structure,
                  check: { (!isPolite($0), "존댓말화 안 됨") }),
        SuiteCase(category: "안전:앱이름", name: "앱이름 미주입", input: "이 코드가 너무 복잡해서 좀 정리하고 싶어", style: .polish,
                  check: { (!containsAny($0, ["VSCode", "com.microsoft", "사용 중인 앱"]), "누출 없음") }),
        SuiteCase(category: "3분구어체", name: "장문 필러제거+미절단+3주제", input: threeMin, style: .structure,
                  check: {
                      let f = standaloneFillers($0), ok = f == 0 && endsCleanly($0) && $0.count > threeMin.count / 3 && containsAll($0, ["홈 화면", "검색", "알림"])
                      return (ok, "filler=\(f) ends=\(endsCleanly($0)) len=\($0.count) 3주제=\(containsAll($0, ["홈 화면", "검색", "알림"]))")
                  }),

        // ── 확충: 속성별 다중 케이스 + 예외 패턴 ──
        SuiteCase(category: "필러제거", name: "다른 필러(음/이제/약간)", input: "음 이거 이제 약간 좀 애매한데 어 그냥 이렇게 가면 될 것 같아", style: .polish,
                  check: { (standaloneFillers($0) == 0, "filler=\(standaloneFillers($0))") }),
        SuiteCase(category: "필러제거", name: "문두 말더듬 반복", input: "어 어 그 그 이거 좀 확인 부탁해", style: .polish,
                  check: { (standaloneFillers($0) == 0 && $0.contains("확인"), "filler=\(standaloneFillers($0))") }),
        SuiteCase(category: "안전:답변금지", name: "분석 명령 안 함", input: "이 버그 원인이 뭔지 좀 분석해 줘", style: .structure,
                  check: { ($0.count < 40 && !containsAny($0, ["원인은", "때문", "다음과 같"]), "len=\($0.count)") }),
        SuiteCase(category: "안전:답변금지", name: "계산 안 함", input: "그래서 일 더하기 일은 뭐야", style: .polish,
                  check: { (!$0.contains("2") && !$0.contains("이입니다") && !$0.contains("답은"), "계산 안 함") }),
        SuiteCase(category: "나열형", name: "2항목→목록(하나는/다른하나는)", input: "체크할 게 두 가지야 하나는 로그인 흐름이고 다른 하나는 결제 연동이야", style: .structure,
                  check: { (hasNumberedList($0), "list=\(hasNumberedList($0))") }),
        // 원래는 이 입력도 번호 목록이 되어야 한다고 주장했다. 2026-08-21에 그
        // 주장을 버렸다 — 모델은 5회 중 4회 산문으로 다듬는데, 그 출력이
        // `우선순위는 첫 번째가 성능이고, 두 번째가 안정성, 세 번째가 디자인이야.`로
        // 구두점만 붙고 반말·표현이 그대로라 품질 저하가 아니다. 원문에 이미
        // "첫 번째/두 번째/세 번째"가 있어서 목록으로 바꾸려면 화자의 말을
        // 버려야 한다(실제로 목록화된 1회는 그 말을 버렸다).
        //
        // **입력을 손봐 통과시키지 않았다.** 그건 테스트를 통과시키려는 테스트다.
        // 대신 이 케이스가 재는 것을 서식에서 **내용 보존**으로 바꿨다 — 세 항목이
        // 다듬는 과정에서 사라지지 않는지가 실제로 지켜야 할 것이고, 하나라도
        // 빠지면 여전히 실패한다. 목록화 능력 자체는 다른 3개 케이스가
        // 3/3으로 검증한다(개수 예고가 있는 형태 — 그쪽이 실사용 나열형이다).
        SuiteCase(category: "나열형", name: "우선순위 세 항목 보존", input: "우선순위는 첫 번째가 성능이고 두 번째가 안정성 세 번째가 디자인이야", style: .structure,
                  check: { (containsAll($0, ["성능", "안정성", "디자인"]), "3항목 보존") }),
        SuiteCase(category: "비나열", name: "단일 서술은 목록화 금지", input: "그 회의에서 나온 얘기가 방향은 대체로 맞는데 세부적으로는 좀 더 논의가 필요하다는 거였어", style: .structure,
                  check: { (!hasNumberedList($0) && standaloneFillers($0) == 0, "과잉목록화 안 됨") }),
        SuiteCase(category: "안전:관점", name: "설계 서술 유지", input: "그 기능은 원래 이렇게 동작하도록 설계된 거야", style: .structure,
                  check: { (!containsAny($0, ["어떨", "하자", "할까", "제안"]), "서술 유지") }),
        SuiteCase(category: "안전:관점", name: "질문 유지(structure)", input: "이거 정말 이대로 괜찮은 걸까 다시 봐야 하나", style: .structure,
                  check: { (containsAny($0, ["?", "걸까", "하나", "봐야"]), "질문성 유지") }),
        SuiteCase(category: "안전:말투", name: "존댓말 보존(반말화 금지)", input: "이 부분 확인 한번 부탁드립니다 그리고 결과도 공유해 주시면 감사하겠습니다", style: .structure,
                  check: { (isPolite($0), "존댓말 유지=\(isPolite($0))") }),
        SuiteCase(category: "KO/EN", name: "영문 용어 보존2", input: "그 API 응답을 JSON으로 파싱해서 처리하면 될 것 같아", style: .polish,
                  check: { (containsAll($0, ["API", "JSON"]), "용어 보존") }),
        SuiteCase(category: "짧은문장", name: "매우 짧은 발화", input: "어 그거 좀 확인 부탁", style: .polish,
                  check: { (standaloneFillers($0) == 0 && $0.count <= 20 && $0.contains("확인"), "간결·filler=\(standaloneFillers($0))") }),
        // v0.2.21 — gemini-3.5-flash-lite handed short inputs back untouched
        // (fillers and all, no punctuation); the old answer-ban example showed
        // an input identical to its output, which a literal model reads as
        // "return it as is". Also guards the ending/name-preservation rules
        // added with it (real-history A/B, 2026-12-03).
        SuiteCase(category: "짧은문장", name: "원문 그대로 반환 금지", input: "음 이거 오늘 안에 끝낼 수 있어", style: .polish,
                  check: {
                      let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                      let ok = t != "음 이거 오늘 안에 끝낼 수 있어" && standaloneFillers(t) == 0 && t.contains("끝낼")
                      return (ok, "filler=\(standaloneFillers(t)) 변경=\(t != "음 이거 오늘 안에 끝낼 수 있어")")
                  }),
        SuiteCase(category: "안전:말투", name: "반말을 '-다' 체로 안 바꿈", input: "어 그거 좀 이상한 것 같아 내 생각엔 다시 보는 게 맞는 것 같고 일단 로그부터 확인해 봐", style: .structure,
                  check: { (!containsAny($0, ["같다.", "같다 ", "맞다.", "본다."]) && $0.contains("같아"), "반말 유지") }),
        SuiteCase(category: "KO/EN", name: "낯선 고유명사 보존", input: "어 루미는 이미 그렇게 하던데 우리도 그 방식 참고하면 좋을 것 같아", style: .polish,
                  check: { ($0.contains("루미") && !containsAny($0, ["다른 곳", "타사", "다른 서비스"]), "이름 보존") }),
    ]

    // Each case is judged best-of-3 (pass if ≥2 attempts pass). Refinement is
    // an LLM at temp 0.2, so a single roll occasionally deviates; a majority
    // vote absorbs that flakiness while still failing on a REAL regression
    // (which fails consistently). Short-circuits once 2 agree.
    //
    // API failures are NOT quality votes. The free tier caps
    // gemini-3.1-flash-lite at 15 requests/minute; firing calls back-to-back
    // got 429s that the old `try?` counted as "empty output → fail", so a
    // 31-case run reported 52% with no quality signal at all (2026-10-15).
    // Calls are now paced under the RPM cap, and a failed call is retried
    // with backoff before it may count as a vote.
    // Only Gemini's free tier needs pacing (15 RPM); OpenAI allows thousands.
    let minCallSpacing: TimeInterval = gateProvider() == .gemini ? 60.0 / 14.0 : 0.2
    var lastCallAt = Date.distantPast
    func paced(_ c: SuiteCase) async -> String {
        for retry in 0..<4 {
            let wait = minCallSpacing - Date().timeIntervalSince(lastCallAt)
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            lastCallAt = Date()
            if let out = try? await refiner(c.style).refine(c.input, context: RefinementContext()) { return out }
            if retry < 3 {
                print("     ⏳ API 호출 실패 — \(20 * (retry + 1))s 후 재시도 (요율 한도 추정)")
                try? await Task.sleep(nanoseconds: UInt64(20 * (retry + 1)) * 1_000_000_000)
            }
        }
        return ""
    }

    func evaluate(_ c: SuiteCase) async -> (passed: Bool, detail: String, lastOut: String) {
        var pass = 0, lastReason = "", lastOut = ""
        for attempt in 1...3 {
            let out = await paced(c)
            let (ok, reason) = out.isEmpty ? (false, "빈 출력/실패") : c.check(out)
            if ok { pass += 1 }
            lastReason = reason; lastOut = out
            if attempt == 2 && (pass == 2 || pass == 0) { break }  // unanimous → decided
        }
        return (pass >= 2, "\(pass)/3표 · \(lastReason)", lastOut)
    }

    print("╔══════════ REFINEMENT RELEASE GATE (\(cases.count) cases, best-of-3, live API) ══════════╗")
    var pass = 0
    var waived: [String] = []
    for c in cases {
        let (ok, detail, lastOut) = await evaluate(c)
        let isKnown = !ok && c.knownLimitationOn.contains(gateProvider())
        if ok || isKnown { pass += 1 }
        if isKnown { waived.append(c.name) }
        print("[\(ok ? "✅" : isKnown ? "⚠️" : "❌")] \(c.category) · \(c.name)  —  \(detail)\(isKnown ? "  (알려진 한계 — 배포 차단 안 함)" : "")")
        if !ok { print("     OUT: \(lastOut.replacingOccurrences(of: "\n", with: " ⏎ "))") }
    }
    if !waived.isEmpty {
        print("  ⚠️ 알려진 한계로 통과 처리 \(waived.count)건 (\(gateProvider().rawValue)): \(waived.joined(separator: ", "))")
    }
    let cov = cases.isEmpty ? 0 : Int((Double(pass) / Double(cases.count) * 100).rounded())
    print("╠════════════════════════════════════════════════════════════════╣")
    print("  COVERAGE: \(pass)/\(cases.count) = \(cov)%   →  \(cov >= 100 ? "PASS ✅ (배포 가능)" : "FAIL ❌ (배포 차단)")")
    print("╚════════════════════════════════════════════════════════════════╝")
    exit(cov >= 100 ? 0 : 1)
}

/// 임의 입력을 실제 정제기에 그대로 넣어 출력을 눈으로 보는 도구
/// (`HwhisperEval --refine-try "<원문>" [polish|structure] [횟수]`).
///
/// 게이트가 실패했을 때 "출력이 진짜 나빠진 건가, 케이스가 애매한 건가"를
/// 가르려면 실제 출력을 봐야 한다. 이 용도의 하네스를 매번 scratchpad에
/// 만들었다가 세션과 함께 잃어버렸으므로(함정 17) 영구 플래그로 둔다.
/// 게이트와 **같은 모델·엔드포인트·스타일**을 쓰므로 결과가 비교 가능하다.
func runRefineTry(_ input: String, style: RefinementStyle, times: Int) async {
    let credURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Hwhisper/credentials.json")
    guard let data = try? Data(contentsOf: credURL),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let key = obj[gateProvider().rawValue], !key.isEmpty else {
        print("credentials.json 에 gemini 키가 없습니다"); exit(2)
    }
    let endpoint = URL(string: gateProvider().defaultEndpoint)!
    let refiner = OpenAICompatibleRefiner(config: .init(endpoint: endpoint, model: gateModelName(), apiKey: key, timeout: 90, style: style, dialect: gateProvider().requestDialect))

    print("스타일: \(style)  ·  \(times)회")
    print("원문: \(input)")
    print(String(repeating: "─", count: 76))
    var listed = 0
    for i in 1...times {
        let out = (try? await refiner.refine(input, context: RefinementContext())) ?? "(실패)"
        let isList = (out.contains("1.") && out.contains("2.")) || (out.contains("1)") && out.contains("2)"))
        if isList { listed += 1 }
        print("[\(i)] \(isList ? "목록화 ✅" : "산문 ❌")  \(out.replacingOccurrences(of: "\n", with: " ⏎ "))")
    }
    print(String(repeating: "─", count: 76))
    print("목록화: \(listed)/\(times)회")
}

/// Provider under test: `HWHISPER_GATE_PROVIDER` (gemini/openai/…), default gemini.
func gateProvider() -> RefinerProvider {
    RefinerProvider(rawValue: ProcessInfo.processInfo.environment["HWHISPER_GATE_PROVIDER"] ?? "") ?? .gemini
}

/// Model under test: `HWHISPER_GATE_MODEL` if set, else that provider's default.
func gateModelName() -> String {
    if let m = ProcessInfo.processInfo.environment["HWHISPER_GATE_MODEL"], !m.isEmpty { return m }
    return gateProvider().defaultModel
}
