import Foundation
import SQLite3

/// One finished refinement (a whole dictation, all of its retries and chunks
/// summed). Holds counts only — never any transcript text.
public struct RefinementUsageRecord: Sendable, Equatable {
    public let date: Date
    public let provider: String
    public let model: String
    public let promptTokens: Int
    public let completionTokens: Int
    public let succeeded: Bool
    public let usedFailover: Bool
    public let seconds: Double
    /// API calls this dictation made (retries and chunks included) — Gemini's
    /// free tier caps calls, not tokens.
    public let requests: Int

    public init(date: Date, provider: String, model: String, promptTokens: Int, completionTokens: Int,
                succeeded: Bool, usedFailover: Bool, seconds: Double, requests: Int) {
        self.date = date
        self.provider = provider
        self.model = model
        self.promptTokens = promptTokens
        self.completionTokens = completionTokens
        self.succeeded = succeeded
        self.usedFailover = usedFailover
        self.seconds = seconds
        self.requests = requests
    }
}

/// Totals for one model over a window.
public struct ModelUsageTotals: Sendable, Equatable {
    public let provider: String
    public let model: String
    public var dictations: Int = 0
    public var failed: Int = 0
    public var failovers: Int = 0
    public var requests: Int = 0
    public var promptTokens: Int = 0
    public var completionTokens: Int = 0
    public var totalSeconds: Double = 0

    public init(provider: String, model: String) {
        self.provider = provider
        self.model = model
    }

    public var averageSeconds: Double { dictations > 0 ? totalSeconds / Double(dictations) : 0 }

    /// USD at list price, nil when the model isn't in `ModelPricing`.
    public var estimatedCostUSD: Double? {
        guard let price = ModelPricing.perMillionTokens(model) else { return nil }
        return (Double(promptTokens) * price.input + Double(completionTokens) * price.output) / 1_000_000
    }
}

/// List prices in USD per 1M tokens, checked on the providers' pricing pages
/// on 2026-12-03 (OpenAI: platform pricing page; Gemini: paid tier). A model
/// missing here shows token counts without a dollar figure. Gemini's free tier
/// costs nothing — its price only matters if the key is on a paid plan.
public enum ModelPricing {
    public static func perMillionTokens(_ model: String) -> (input: Double, output: Double)? {
        // Dated snapshots ("gpt-5.4-mini-2026-03-17") bill as their base model.
        let base = model.replacingOccurrences(of: #"-\d{4}-\d{2}-\d{2}$"#, with: "", options: .regularExpression)
        return table[base]
    }

    private static let table: [String: (input: Double, output: Double)] = [
        "gpt-5.4-mini": (0.75, 4.50),
        "gpt-5.4-nano": (0.20, 1.25),
        "gpt-6-luna": (0.10, 0.50),
        "gpt-5.6-luna": (0.20, 1.20),
        "gpt-6.1-terra": (1.00, 5.00),
        "gemini-3.5-flash-lite": (0.30, 2.50),
    ]
}

/// Where each provider's quota window starts and resets.
public enum UsageWindows {
    /// OpenAI bills by calendar month in UTC.
    public static func utcMonthStart(containing date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.dateInterval(of: .month, for: date)!.start
    }

    public static func nextUTCMonthStart(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.dateInterval(of: .month, for: date)!.end
    }

    /// Gemini's per-day request limits reset at midnight Pacific time
    /// (17:00 KST in winter, 16:00 in summer).
    public static func pacificDayStart(containing date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar.startOfDay(for: date)
    }

    public static func nextPacificMidnight(after date: Date) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return calendar.dateInterval(of: .day, for: date)!.end
    }

    /// Free-tier requests per day, per model (AI Studio, measured 2026-12-03:
    /// a 429 body reported `PerDay … limit: 500` for gemini-3.5-flash-lite).
    public static let geminiFreeRequestsPerDay = 500
}

/// Local ledger of refinements in its own owner-only database (separate from
/// history so the dictation store's schema and backups stay untouched).
public actor RefinementUsageStore {
    private final class Connection: @unchecked Sendable {
        let handle: OpaquePointer
        init(handle: OpaquePointer) { self.handle = handle }
        deinit { sqlite3_close_v2(handle) }
    }

    private let databaseURL: URL
    private var db: Connection?

    public init(databaseURL: URL) {
        self.databaseURL = databaseURL
    }

    private func connection() throws -> OpaquePointer {
        if let db { return db.handle }
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var handle: OpaquePointer?
        guard sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw TextRefinerError.unavailable
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: databaseURL.path)
        let schema = """
        CREATE TABLE IF NOT EXISTS refinements (
            at REAL NOT NULL,
            provider TEXT NOT NULL,
            model TEXT NOT NULL,
            prompt_tokens INTEGER NOT NULL,
            completion_tokens INTEGER NOT NULL,
            succeeded INTEGER NOT NULL,
            used_failover INTEGER NOT NULL,
            seconds REAL NOT NULL,
            requests INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS refinements_at ON refinements(at);
        """
        sqlite3_exec(handle, schema, nil, nil, nil)
        db = Connection(handle: handle)
        return handle
    }

    public func record(_ r: RefinementUsageRecord) throws {
        let db = try connection()
        let sql = "INSERT INTO refinements VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)"
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw TextRefinerError.unavailable }
        defer { sqlite3_finalize(st) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_double(st, 1, r.date.timeIntervalSince1970)
        sqlite3_bind_text(st, 2, r.provider, -1, transient)
        sqlite3_bind_text(st, 3, r.model, -1, transient)
        sqlite3_bind_int64(st, 4, Int64(r.promptTokens))
        sqlite3_bind_int64(st, 5, Int64(r.completionTokens))
        sqlite3_bind_int(st, 6, r.succeeded ? 1 : 0)
        sqlite3_bind_int(st, 7, r.usedFailover ? 1 : 0)
        sqlite3_bind_double(st, 8, r.seconds)
        sqlite3_bind_int64(st, 9, Int64(r.requests))
        guard sqlite3_step(st) == SQLITE_DONE else { throw TextRefinerError.unavailable }
    }

    /// Per-model totals for refinements at or after `since`.
    public func totals(since: Date) throws -> [ModelUsageTotals] {
        let db = try connection()
        let sql = """
        SELECT provider, model, COUNT(*), SUM(1 - succeeded), SUM(used_failover), SUM(requests),
               SUM(prompt_tokens), SUM(completion_tokens), SUM(seconds)
        FROM refinements WHERE at >= ? GROUP BY provider, model
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw TextRefinerError.unavailable }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_double(st, 1, since.timeIntervalSince1970)
        var out: [ModelUsageTotals] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var t = ModelUsageTotals(provider: String(cString: sqlite3_column_text(st, 0)),
                                     model: String(cString: sqlite3_column_text(st, 1)))
            t.dictations = Int(sqlite3_column_int64(st, 2))
            t.failed = Int(sqlite3_column_int64(st, 3))
            t.failovers = Int(sqlite3_column_int64(st, 4))
            t.requests = Int(sqlite3_column_int64(st, 5))
            t.promptTokens = Int(sqlite3_column_int64(st, 6))
            t.completionTokens = Int(sqlite3_column_int64(st, 7))
            t.totalSeconds = sqlite3_column_double(st, 8)
            out.append(t)
        }
        return out
    }
}

/// Organization-wide spend through the OpenAI Costs API. Needs an Admin key
/// (read-only is enough); a normal project key gets 403 "Missing scopes:
/// api.usage.read". Credit *balance* isn't readable by any API key — only the
/// browser dashboard session can see it.
public enum OpenAIOrganizationCosts {
    public enum FetchError: Error, Sendable, Equatable {
        case unauthorized
        case http(Int)
        case transport
        case decode
    }

    /// Sum of daily cost buckets from `since` to now, in USD.
    public static func spendUSD(since: Date, adminKey: String, session: URLSession = .shared) async throws -> Double {
        var total = 0.0
        var page: String?
        repeat {
            var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")!
            var items = [URLQueryItem(name: "start_time", value: String(Int(since.timeIntervalSince1970))),
                         URLQueryItem(name: "bucket_width", value: "1d"),
                         URLQueryItem(name: "limit", value: "31")]
            if let page { items.append(URLQueryItem(name: "page", value: page)) }
            components.queryItems = items
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(adminKey)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 15
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                throw FetchError.transport   // never carries the URL or key
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            if status == 401 || status == 403 { throw FetchError.unauthorized }
            guard (200..<300).contains(status) else { throw FetchError.http(status) }
            guard let decoded = try? JSONDecoder().decode(CostsPage.self, from: data) else { throw FetchError.decode }
            total += decoded.data.flatMap(\.results).reduce(0) { $0 + $1.amount.value }
            page = decoded.has_more == true ? decoded.next_page : nil
        } while page != nil
        return total
    }

    private struct CostsPage: Decodable {
        struct Bucket: Decodable { let results: [Result] }
        struct Result: Decodable { let amount: Amount }
        struct Amount: Decodable { let value: Double }
        let data: [Bucket]
        let has_more: Bool?
        let next_page: String?
    }
}
