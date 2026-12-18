import AppKit
import Foundation
import HwhisperCore

/// One provider line in the usage views (Settings card, main-window footer,
/// menu-bar menu) — modelled on Orca's per-account rows: a bar against the
/// provider's own limit plus when that limit resets.
struct UsageRow: Identifiable, Equatable {
    let id: String
    let title: String
    let subtitle: String
    /// 0…1 against the provider's limit; nil when there's no limit to show.
    let fraction: Double?
    let valueText: String
    let resetText: String
    let shortResetText: String
    let details: [String]
    /// Account-level problem to show prominently (amber), e.g. "크레딧 없음 ·
    /// 11:34부터 Gemini로 정제 중"; nil when the provider is healthy.
    var alert: String? = nil
    /// Where to fix `alert` (the OpenAI billing page when out of credit).
    var alertURL: URL? = nil
}

/// Pure row construction, kept apart from I/O so `--test-usage` can pin it.
enum UsageRowBuilder {
    static let budgetKey = "usageMonthlyBudgetUSD"
    static let defaultBudgetUSD = 10.0
    static let openAIBillingURL = URL(string: "https://platform.openai.com/settings/organization/billing/overview")!

    static func rows(
        month: [ModelUsageTotals],
        today: [ModelUsageTotals],
        now: Date,
        budgetUSD: Double,
        hasKey: (RefinerProvider) -> Bool,
        organizationSpend: Result<Double, OpenAIOrganizationCosts.FetchError>?,
        providerHealth: (RefinerProvider) -> ProviderHealth.State? = { _ in nil },
        timeZone: TimeZone = .current
    ) -> [UsageRow] {
        var rows: [UsageRow] = []
        // "크레딧 없음 · 11:34부터 Gemini로 정제 중" while a provider is in an
        // account-level failure (`ProviderHealth`), so the bar ("$0.34 /
        // $10.00", this app's estimate) isn't the only thing the user sees.
        func alert(for provider: RefinerProvider, otherProvider: RefinerProvider) -> (String, URL?)? {
            guard let state = providerHealth(provider), let label = state.kind.accountStateLabel else { return nil }
            let f = DateFormatter()
            f.locale = Locale(identifier: "ko_KR")
            f.timeZone = timeZone
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            f.dateFormat = calendar.isDate(state.since, inSameDayAs: now) ? "HH:mm" : "M/d HH:mm"
            let fallback = hasKey(otherProvider) && providerHealth(otherProvider) == nil
                ? "\(RefinementFailureText.withRo(otherProvider.displayName)) 정제 중"
                : "정제 없이 원문 입력 중"
            let url = state.kind == .outOfCredit && provider == .openai ? openAIBillingURL : nil
            return ("\(label) · \(f.string(from: state.since))부터 \(fallback)", url)
        }

        let openaiMonth = month.filter { $0.provider == RefinerProvider.openai.rawValue }
        if hasKey(.openai) || !openaiMonth.isEmpty {
            let cost = openaiMonth.compactMap(\.estimatedCostUSD).reduce(0, +)
            let unpriced = openaiMonth.contains { $0.estimatedCostUSD == nil && $0.dictations > 0 }
            let count = openaiMonth.reduce(0) { $0 + $1.dictations }
            let reset = UsageWindows.nextUTCMonthStart(after: now)
            var details = ["이번 달 \(count)회 정제" + average(openaiMonth)]
            let failovers = openaiMonth.reduce(0) { $0 + $1.failovers }
            if failovers > 0 { details.append("다른 모델이 실패해 대신 처리 \(failovers)회") }
            switch organizationSpend {
            case .success(let usd)?: details.append("조직 전체 이번 달 \(dollars(usd)) (OpenAI 집계)")
            case .failure(.unauthorized)?: details.append("관리자 키가 거부됨 — 키를 확인하세요")
            case .failure?: details.append("조직 사용액을 불러오지 못함")
            case nil: break
            }
            let openaiAlert = alert(for: .openai, otherProvider: .gemini)
            rows.append(UsageRow(
                id: "openai", title: "OpenAI", subtitle: modelNames(openaiMonth, fallback: RefinementSettings.model(for: .openai)),
                fraction: budgetUSD > 0 ? min(1, cost / budgetUSD) : nil,
                valueText: "\(dollars(cost))\(unpriced ? "+" : "") / \(dollars(budgetUSD))",
                resetText: "\(remaining(until: reset, from: now)) 후 초기화",
                shortResetText: shortRemaining(until: reset, from: now),
                details: details,
                alert: openaiAlert?.0,
                alertURL: openaiAlert?.1
            ))
        }

        let geminiToday = today.filter { $0.provider == RefinerProvider.gemini.rawValue }
        let geminiMonth = month.filter { $0.provider == RefinerProvider.gemini.rawValue }
        if hasKey(.gemini) || !geminiMonth.isEmpty {
            // The free tier caps each model separately; the busiest one is the
            // one that runs out first.
            let busiest = geminiToday.max { $0.requests < $1.requests }
            let used = busiest?.requests ?? 0
            let limit = UsageWindows.geminiFreeRequestsPerDay
            let reset = UsageWindows.nextPacificMidnight(after: now)
            let monthCount = geminiMonth.reduce(0) { $0 + $1.dictations }
            rows.append(UsageRow(
                id: "gemini", title: "Gemini", subtitle: busiest?.model ?? RefinementSettings.model(for: .gemini),
                fraction: min(1, Double(used) / Double(limit)),
                valueText: "\(used) / \(limit)회",
                resetText: "\(remaining(until: reset, from: now)) 후 초기화 (무료 등급, 모델별 하루 \(limit)회)",
                shortResetText: shortRemaining(until: reset, from: now),
                details: ["오늘 \(geminiToday.reduce(0) { $0 + $1.dictations })회 · 이번 달 \(monthCount)회 정제" + average(geminiMonth)],
                alert: alert(for: .gemini, otherProvider: .openai)?.0
            ))
        }

        for provider in [RefinerProvider.groq, .ollama, .custom] {
            let m = month.filter { $0.provider == provider.rawValue }
            guard !m.isEmpty else { continue }
            rows.append(UsageRow(
                id: provider.rawValue, title: provider.displayName, subtitle: modelNames(m, fallback: ""),
                fraction: nil, valueText: "이번 달 \(m.reduce(0) { $0 + $1.dictations })회",
                resetText: "", shortResetText: "", details: [average(m).trimmingCharacters(in: CharacterSet(charactersIn: " ·"))]
            ))
        }
        return rows
    }

    static func dollars(_ usd: Double) -> String {
        usd >= 100 ? String(format: "$%.0f", usd) : String(format: "$%.2f", usd)
    }

    static func remaining(until date: Date, from now: Date) -> String {
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        let days = minutes / 1440, hours = (minutes % 1440) / 60, mins = minutes % 60
        if days > 0 { return hours > 0 ? "\(days)일 \(hours)시간" : "\(days)일" }
        if hours > 0 { return "\(hours)시간 \(mins)분" }
        return "\(mins)분"
    }

    static func shortRemaining(until date: Date, from now: Date) -> String {
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        let days = minutes / 1440, hours = (minutes % 1440) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        return "\(hours)h \(minutes % 60)m"
    }

    private static func average(_ totals: [ModelUsageTotals]) -> String {
        let n = totals.reduce(0) { $0 + $1.dictations }
        guard n > 0 else { return "" }
        let secs = totals.reduce(0) { $0 + $1.totalSeconds } / Double(n)
        return String(format: " · 평균 %.1f초", secs)
    }

    private static func modelNames(_ totals: [ModelUsageTotals], fallback: String) -> String {
        // One name keeps the row from truncating in the 300pt menu: the
        // model in use now when it has usage, else the busiest; the rest are
        // counted ("gpt-6.1-terra 외 1").
        var names = totals.sorted { $0.dictations > $1.dictations }.map(\.model)
        guard !names.isEmpty else { return fallback }
        if let current = names.firstIndex(of: fallback) { names.insert(names.remove(at: current), at: 0) }
        return names.count > 1 ? "\(names[0]) 외 \(names.count - 1)" : names[0]
    }
}

/// Shared, observable usage state. Refreshes after every refinement
/// (`.refinementUsageDidChange`), every minute (so reset countdowns tick), and
/// on demand; the organization-wide OpenAI spend is fetched at most every 5
/// minutes because it's a network call against the admin key.
@MainActor
final class UsageMonitor: ObservableObject {
    static let shared = UsageMonitor()

    @Published private(set) var rows: [UsageRow] = []
    @Published private(set) var lastUpdated: Date?
    @Published var budgetUSD: Double {
        didSet {
            UserDefaults.standard.set(budgetUSD, forKey: UsageRowBuilder.budgetKey)
            Task { await refresh() }
        }
    }

    static let adminKeyAccount = "openai-admin"

    private var store: RefinementUsageStore?
    private var orgSpend: Result<Double, OpenAIOrganizationCosts.FetchError>?
    private var orgFetchedAt: Date?
    /// The organization fetch in flight, so a refresh that lands meanwhile
    /// waits for it instead of drawing the rows without the figure.
    private var orgFetch: Task<Void, Never>?
    private var timer: Timer?
    private var observer: NSObjectProtocol?

    private init() {
        let stored = UserDefaults.standard.double(forKey: UsageRowBuilder.budgetKey)
        budgetUSD = stored > 0 ? stored : UsageRowBuilder.defaultBudgetUSD
    }

    func start(store: RefinementUsageStore) {
        self.store = store
        observer = NotificationCenter.default.addObserver(forName: .refinementUsageDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refresh() }
        }
        Task { await refresh(forceOrganization: true) }
    }

    var hasAdminKey: Bool { !(CredentialStore.read(account: Self.adminKeyAccount) ?? "").isEmpty }

    func setAdminKey(_ key: String) {
        CredentialStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines), account: Self.adminKeyAccount)
        orgSpend = nil
        Task { await refresh(forceOrganization: true) }
    }

    func refresh(forceOrganization: Bool = false) async {
        guard let store else { return }
        let now = Date()
        let month = (try? await store.totals(since: UsageWindows.utcMonthStart(containing: now))) ?? []
        let today = (try? await store.totals(since: UsageWindows.pacificDayStart(containing: now))) ?? []
        // Local figures paint immediately; the organization total (a network
        // call) fills in when it arrives instead of holding the rows back.
        let build = { [budgetUSD] (org: Result<Double, OpenAIOrganizationCosts.FetchError>?) in
            UsageRowBuilder.rows(
                month: month, today: today, now: now, budgetUSD: budgetUSD,
                hasKey: { !(RefinementSettings.apiKey(for: $0) ?? "").isEmpty },
                organizationSpend: org,
                // Only while the provider is actually being skipped: once the
                // cooldown lapses the next dictation probes it again, and a
                // provider that's no longer tried (e.g. only a fallback) must
                // not keep a stale "크레딧 없음" line until restart.
                providerHealth: { p in
                    ProviderHealth.shared.isCoolingDown(p.rawValue, now: now) ? ProviderHealth.shared.state(for: p.rawValue) : nil
                }
            )
        }
        rows = build(orgSpend)
        lastUpdated = now
        await refreshOrganizationSpend(force: forceOrganization, now: now)
        rows = build(orgSpend)
    }

    private func refreshOrganizationSpend(force: Bool, now: Date) async {
        if let inFlight = orgFetch { await inFlight.value; return }
        let key = CredentialStore.read(account: Self.adminKeyAccount) ?? ""
        guard !key.isEmpty else { orgSpend = nil; return }
        if !force, let at = orgFetchedAt, now.timeIntervalSince(at) < 300 { return }
        orgFetchedAt = now
        let task = Task { @MainActor [weak self] in
            do {
                let usd = try await OpenAIOrganizationCosts.spendUSD(since: UsageWindows.utcMonthStart(containing: now), adminKey: key)
                self?.orgSpend = .success(usd)
                HwhisperLog.log("usage: organization spend loaded")
            } catch let error as OpenAIOrganizationCosts.FetchError {
                self?.orgSpend = .failure(error)
                HwhisperLog.log("usage: organization cost fetch failed (\(error))")
            } catch {
                self?.orgSpend = .failure(.transport)
            }
        }
        orgFetch = task
        await task.value
        orgFetch = nil
    }
}
