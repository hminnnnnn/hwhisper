import Foundation
import HwhisperCore

/// `--test-usage`: pins the usage meter's arithmetic — ledger totals and
/// window filtering, list-price cost (dated snapshots included), the Gemini
/// (Pacific midnight) and OpenAI (UTC month) reset points, and the rows the
/// views draw. Uses a throwaway database; no network, keys, or UI. Exit 0 = pass.
@MainActor
enum UsageSelfTest {
    static func run() async -> Never {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "✅" : "❌") \(name)\(detail.isEmpty ? "" : " — \(detail)")")
            if !ok { failures += 1 }
        }
        func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int = 0) -> Date {
            var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = min
            var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
            return cal.date(from: c)!
        }

        // Reset windows. 2026-12-04 02:00 UTC = 12-03 18:00 PST = 12-04 11:00 KST.
        let now = utc(2026, 12, 4, 2)
        check("Gemini 일일 창 시작 = 12-03 00:00 PST", UsageWindows.pacificDayStart(containing: now) == utc(2026, 12, 3, 8))
        check("Gemini 초기화 = 12-04 08:00 UTC (KST 17:00)", UsageWindows.nextPacificMidnight(after: now) == utc(2026, 12, 4, 8))
        let summer = utc(2026, 7, 1, 2)
        check("여름(PDT) 초기화 = 07:00 UTC (KST 16:00)", UsageWindows.nextPacificMidnight(after: summer) == utc(2026, 7, 1, 7))
        check("OpenAI 월 창 = UTC 12-01", UsageWindows.utcMonthStart(containing: now) == utc(2026, 12, 1, 0))
        check("OpenAI 초기화 = UTC 01-01", UsageWindows.nextUTCMonthStart(after: now) == utc(2027, 1, 1, 0))

        // Pricing.
        check("gpt-5.4-mini 단가", ModelPricing.perMillionTokens("gpt-5.4-mini")! == (0.75, 4.50))
        check("날짜 붙은 스냅샷도 같은 단가", ModelPricing.perMillionTokens("gpt-5.4-mini-2026-03-17")! == (0.75, 4.50))
        check("모르는 모델은 nil", ModelPricing.perMillionTokens("mystery-model") == nil)

        // Ledger.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hwhisper-usage-test-\(UUID().uuidString).sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = RefinementUsageStore(databaseURL: url)
        func rec(_ at: Date, _ p: String, _ m: String, _ pt: Int, _ ct: Int, ok: Bool = true, fo: Bool = false, req: Int = 1) async {
            try? await store.record(RefinementUsageRecord(date: at, provider: p, model: m, promptTokens: pt, completionTokens: ct,
                                                          succeeded: ok, usedFailover: fo, seconds: 1.5, requests: req))
        }
        await rec(utc(2026, 11, 30, 23), "openai", "gpt-5.4-mini", 999_999, 999_999)          // last month — excluded
        await rec(utc(2026, 12, 2, 10), "openai", "gpt-5.4-mini", 1_000_000, 0)               // $0.75
        await rec(utc(2026, 12, 3, 10), "openai", "gpt-5.4-mini", 0, 1_000_000, fo: true)     // $4.50, a failover
        await rec(utc(2026, 12, 3, 9), "gemini", "gemini-3.5-flash-lite", 100, 50, req: 3)    // today (Pacific)
        await rec(utc(2026, 12, 3, 7), "gemini", "gemini-3.5-flash-lite", 100, 50, req: 9)    // yesterday (Pacific)
        await rec(utc(2026, 12, 4, 1), "gemini", "gemini-3-flash-preview", 10, 10, ok: false, req: 2)
        let month = (try? await store.totals(since: UsageWindows.utcMonthStart(containing: now))) ?? []
        let today = (try? await store.totals(since: UsageWindows.pacificDayStart(containing: now))) ?? []
        let mini = month.first { $0.model == "gpt-5.4-mini" }
        check("월 합계: 지난달 행 제외", mini?.dictations == 2, "\(mini?.dictations ?? -1)회")
        check("월 비용 = $5.25", abs((mini?.estimatedCostUSD ?? 0) - 5.25) < 1e-9, String(format: "$%.4f", mini?.estimatedCostUSD ?? -1))
        check("대체 처리 집계", mini?.failovers == 1)
        let lite = today.first { $0.model == "gemini-3.5-flash-lite" }
        check("오늘(태평양) 요청 수 = 3 (어제 9 제외)", lite?.requests == 3, "\(lite?.requests ?? -1)")
        check("실패 정제 집계", today.first { $0.model == "gemini-3-flash-preview" }?.failed == 1)

        // Rows.
        let rows = UsageRowBuilder.rows(month: month, today: today, now: now, budgetUSD: 10,
                                        hasKey: { _ in false }, organizationSpend: .success(7.23))
        let openai = rows.first { $0.id == "openai" }
        check("OpenAI 막대 = $5.25 / $10", abs((openai?.fraction ?? 0) - 0.525) < 1e-9 && openai?.valueText == "$5.25 / $10.00", openai?.valueText ?? "없음")
        check("OpenAI 초기화 문구", openai?.resetText == "27일 22시간 후 초기화", openai?.resetText ?? "")
        check("조직 사용액 줄", openai?.details.contains("조직 전체 이번 달 $7.23 (OpenAI 집계)") == true)
        check("대체 처리 줄", openai?.details.contains("다른 모델이 실패해 대신 처리 1회") == true)
        let gemini = rows.first { $0.id == "gemini" }
        check("Gemini = 가장 많이 쓴 모델 기준 3/500", gemini?.valueText == "3 / 500회" && gemini?.subtitle == "gemini-3.5-flash-lite", "\(gemini?.valueText ?? "") \(gemini?.subtitle ?? "")")
        check("Gemini 초기화 6시간 후", gemini?.shortResetText == "6h 0m", gemini?.shortResetText ?? "")
        let empty = UsageRowBuilder.rows(month: [], today: [], now: now, budgetUSD: 10, hasKey: { _ in false }, organizationSpend: nil)
        check("키도 기록도 없으면 줄 없음", empty.isEmpty)
        let keyOnly = UsageRowBuilder.rows(month: [], today: [], now: now, budgetUSD: 10, hasKey: { $0 == .openai }, organizationSpend: nil)
        check("키만 있으면 $0 줄 표시", keyOnly.map(\.id) == ["openai"] && keyOnly.first?.valueText == "$0.00 / $10.00")

        // Account-level failure line (ProviderHealth): absent when healthy,
        // present with the streak's start time (local HH:mm) when failing.
        check("공급자 정상이면 경고 줄 없음", openai?.alert == nil && openai?.alertURL == nil && gemini?.alert == nil)
        let since = utc(2026, 12, 4, 1, 34)
        let failing = ProviderHealth.State(kind: .outOfCredit, since: since, lastFailure: utc(2026, 12, 4, 1, 50))
        let utcZone = TimeZone(identifier: "UTC")!
        let outRows = UsageRowBuilder.rows(month: month, today: today, now: now, budgetUSD: 10,
                                           hasKey: { _ in true }, organizationSpend: nil,
                                           providerHealth: { $0 == .openai ? failing : nil }, timeZone: utcZone)
        let outOpenAI = outRows.first { $0.id == "openai" }
        check("크레딧 없음 → 시각과 대체 공급자 표시", outOpenAI?.alert == "크레딧 없음 · 01:34부터 Gemini로 정제 중", outOpenAI?.alert ?? "없음")
        check("크레딧 없음 → 결제 페이지 링크", outOpenAI?.alertURL == UsageRowBuilder.openAIBillingURL)
        check("다른 공급자 줄은 영향 없음", outRows.first { $0.id == "gemini" }?.alert == nil)
        let rejected = ProviderHealth.State(kind: .keyRejected, since: since, lastFailure: since)
        let keyRows = UsageRowBuilder.rows(month: month, today: today, now: now, budgetUSD: 10,
                                           hasKey: { $0 == .openai }, organizationSpend: nil,
                                           providerHealth: { $0 == .openai ? rejected : nil }, timeZone: utcZone)
        let keyOpenAI = keyRows.first { $0.id == "openai" }
        check("키 거부 + 대체 키 없음 → 원문 입력 안내, 결제 링크 없음",
              keyOpenAI?.alert == "API 키 거부 · 01:34부터 정제 없이 원문 입력 중" && keyOpenAI?.alertURL == nil, keyOpenAI?.alert ?? "없음")

        print(failures == 0 ? "PASS ✅ usage self-test" : "FAIL ❌ \(failures)건")
        exit(failures == 0 ? 0 : 1)
    }
}
