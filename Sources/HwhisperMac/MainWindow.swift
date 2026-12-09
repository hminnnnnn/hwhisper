import AppKit
import SwiftUI
import HwhisperCore

/// Whether completed dictations are recorded to the local history store.
/// On by default; the store is local-only (0600 SQLite file), but the user
/// can still opt out entirely from Settings.
enum HistorySettings {
    private static let enabledKey = "historyEnabled"

    static var isEnabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }
}

extension Notification.Name {
    /// Posted by `AppDelegate` after a dictation is saved to history so an
    /// open history view refreshes live instead of requiring a reopen.
    static let hwhisperHistoryDidRecord = Notification.Name("hwhisperHistoryDidRecord")
    /// Posted after the history tab deletes rows, so the status menu's
    /// "최근 받아쓰기" row never offers to copy a deleted dictation.
    static let hwhisperHistoryDidDelete = Notification.Name("hwhisperHistoryDidDelete")
}

// MARK: - Main window content

private enum MainSection: String, CaseIterable, Identifiable {
    case home
    case history
    case dictionary
    case settings

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "홈"
        case .history: "히스토리"
        case .dictionary: "개인 사전"
        case .settings: "설정"
        }
    }

    var symbol: String {
        switch self {
        case .home: "house"
        case .history: "clock.arrow.circlepath"
        case .dictionary: "character.book.closed"
        case .settings: "gearshape"
        }
    }
}

/// The app's main window (§BACKLOG v0.2-1 "독립 앱 형태"): a sidebar shell
/// that hosts history today and is the future home of 개인 사전 etc. The
/// dictation pipeline itself never depends on this window being open.
struct MainView: View {
    let historyStore: SQLiteHistoryStore
    let personalDictionary: FilePersonalDictionary
    /// 홈이 기본 진입 탭 — "열자마자 히스토리가 나와 사용성이 떨어진다"는
    /// 피드백 반영. 히스토리는 사이드바/메뉴(⌘Y)로 한 단계 뒤에 둔다.
    @State private var selection: MainSection = .home

    init(
        historyStore: SQLiteHistoryStore,
        personalDictionary: FilePersonalDictionary,
        initialSection: String? = nil
    ) {
        self.historyStore = historyStore
        self.personalDictionary = personalDictionary
        if let initialSection, let section = MainSection(rawValue: initialSection) {
            _selection = State(initialValue: section)
        }
    }

    var body: some View {
        NavigationSplitView {
            // 브랜드 그라운드: 시스템 사이드바 머티리얼 대신 먹(ink) 고정 —
            // "일반 맥 앱처럼 보인다"는 피드백에 따라 브랜드 보드의 단일
            // 잉크 세계를 창 자체에 입힌다 (창 외형은 컨트롤러에서 darkAqua
            // 고정).
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 9) {
                    BrandGlyph(height: 17)
                    Text("hwhisper")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Brand.inkText.opacity(0.92))
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 12)

                List(MainSection.allCases, selection: Binding(get: { selection }, set: { selection = $0 ?? .history })) { section in
                    Label(section.title, systemImage: section.symbol)
                        .tag(section)
                }
                .scrollContentBackground(.hidden)
            }
            .background(Brand.ink)
            .navigationSplitViewColumnWidth(min: 160, ideal: 180, max: 230)
        } detail: {
            switch selection {
            case .home:
                HomeView(
                    store: historyStore,
                    onOpenSettings: { selection = .settings },
                    onOpenHistory: { selection = .history }
                )
            case .history:
                HistoryListView(store: historyStore)
            case .dictionary:
                DictionaryView(dictionary: personalDictionary)
            case .settings:
                ScrollView {
                    SettingsView(embedded: true)
                        .frame(maxWidth: 560)
                        .padding(.vertical, 12)
                }
                .background(Brand.inkDeep)
                .navigationTitle("설정")
            }
        }
        // The window's titlebar is transparent over full-size content, so
        // scrolled content kept drawing behind the title, the toolbar buttons
        // and the search field (history tab, user report 2026-12-09). Every
        // section's scroll view stops at the toolbar instead.
        .modifier(HardTopScrollEdge())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            UsageFooterBar()
        }
        .frame(minWidth: 640, minHeight: 420)
        .tint(Brand.accent)
    }
}

// MARK: - History

private struct HistoryListView: View {
    let store: SQLiteHistoryStore
    @State private var items: [HistoryItem] = []
    @State private var query = ""
    @State private var loadError: String?
    @State private var confirmingDeleteAll = false
    /// Row IDs whose "복사됨" feedback is currently showing.
    @State private var copiedIDs: Set<UUID> = []
    /// Shows every card's pre-refinement transcript at once (persisted).
    @AppStorage("historyShowsRaw") private var showsRawEverywhere = false

    private static let searchLimit = 300

    var body: some View {
        Group {
            if let loadError {
                ContentUnavailableView("히스토리를 불러올 수 없습니다", systemImage: "exclamationmark.triangle", description: Text(loadError))
            } else if items.isEmpty {
                if query.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("아직 기록이 없습니다")
                        } icon: {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(Brand.accent)
                        }
                    } description: {
                        Text(HistorySettings.isEnabled
                            ? "딕테이션을 마치면 결과가 여기에 쌓입니다."
                            : "설정에서 '히스토리 저장'이 꺼져 있습니다.")
                    }
                } else {
                    ContentUnavailableView.search(text: query)
                }
            } else {
                ScrollViewReader { scroller in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10, pinnedViews: [.sectionHeaders]) {
                        ForEach(daySections, id: \.day) { section in
                            Section {
                                ForEach(section.items) { item in
                                    HistoryCard(
                                        item: item,
                                        query: query,
                                        showsRawEverywhere: showsRawEverywhere,
                                        copied: copiedKinds(item.id),
                                        onCopy: { copy(item.insertedText, id: item.id, kind: .final) },
                                        onCopyRaw: { copy(item.rawText, id: item.id, kind: .raw) },
                                        onDelete: { delete(item) }
                                    )
                                }
                            } header: {
                                HistoryDayHeader(day: section.day, count: section.items.count)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                // Test/capture: start scrolled so cards sit under the toolbar —
                // the state the overlap bug shows in — without anyone scrolling.
                .onAppear {
                    guard ProcessInfo.processInfo.arguments.contains("--test-history-scrolled"), items.count > 3 else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        scroller.scrollTo(items[2].id, anchor: .top)
                        HwhisperLog.log("history: scrolled for capture (test)")
                    }
                }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Brand.inkDeep)
        .searchable(text: $query, placement: .toolbar, prompt: "히스토리 검색")
        .navigationTitle("히스토리")
        .toolbar {
            ToolbarItem {
                Toggle(isOn: $showsRawEverywhere) {
                    Label(showsRawEverywhere ? "원본 함께 보는 중" : "원본 함께 보기", systemImage: showsRawEverywhere ? "eye.fill" : "eye")
                        .labelStyle(.titleAndIcon)
                }
                .toggleStyle(.button)
                .help("모든 기록에 정제 전 원본(받아쓴 그대로)을 함께 표시")
                .disabled(items.isEmpty)
            }
            ToolbarItem {
                Button(role: .destructive) {
                    confirmingDeleteAll = true
                } label: {
                    Label("전체 삭제", systemImage: "trash")
                }
                .disabled(items.isEmpty && query.isEmpty)
                .help("모든 히스토리 삭제")
            }
        }
        .confirmationDialog("모든 히스토리를 삭제할까요?", isPresented: $confirmingDeleteAll) {
            Button("전체 삭제", role: .destructive) { deleteAll() }
        } message: {
            Text("삭제된 기록은 되돌릴 수 없습니다.")
        }
        .task { await reload() }
        .onChange(of: query) { _, _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .hwhisperHistoryDidRecord)) { _ in
            Task { await reload() }
        }
    }

    private func reload() async {
        do {
            items = try await store.search(query: query, limit: Self.searchLimit)
            loadError = nil
        } catch {
            HwhisperLog.log("history: load failed: \(error)")
            loadError = String(describing: error)
        }
    }

    /// Items grouped by local calendar day, newest first (the store already
    /// returns them newest first).
    private var daySections: [(day: Date, items: [HistoryItem])] {
        let calendar = Calendar.current
        var sections: [(day: Date, items: [HistoryItem])] = []
        for item in items {
            let day = calendar.startOfDay(for: item.createdAt)
            if let last = sections.indices.last, sections[last].day == day {
                sections[last].items.append(item)
            } else {
                sections.append((day: day, items: [item]))
            }
        }
        return sections
    }

    /// Copy feedback is per card AND per text, so "원본 복사" never lights up
    /// the final text's button.
    private func copiedKinds(_ id: UUID) -> Set<HistoryCopyKind> {
        Set(HistoryCopyKind.allCases.filter { copiedIDs.contains(copyKey(id, $0)) })
    }

    private func copyKey(_ id: UUID, _ kind: HistoryCopyKind) -> UUID {
        // Stable derived key: flip the last byte for the raw variant.
        guard kind == .raw else { return id }
        var bytes = id.uuid
        bytes.15 ^= 0xFF
        return UUID(uuid: bytes)
    }

    private func copy(_ text: String, id: UUID, kind: HistoryCopyKind) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        let key = copyKey(id, kind)
        copiedIDs.insert(key)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            copiedIDs.remove(key)
        }
    }

    private func delete(_ item: HistoryItem) {
        Task {
            do {
                try await store.delete(id: item.id)
                NotificationCenter.default.post(name: .hwhisperHistoryDidDelete, object: nil)
                await reload()
            } catch {
                HwhisperLog.log("history: delete failed: \(error)")
            }
        }
    }

    private func deleteAll() {
        Task {
            do {
                try await store.deleteAll()
                NotificationCenter.default.post(name: .hwhisperHistoryDidDelete, object: nil)
                await reload()
            } catch {
                HwhisperLog.log("history: deleteAll failed: \(error)")
            }
        }
    }
}

enum HistoryCopyKind: CaseIterable { case final, raw }

/// Content that scrolls up stops at the toolbar instead of showing through
/// the transparent titlebar.
struct HardTopScrollEdge: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

/// Sticky day divider ("오늘", "어제", "12월 7일 (일)") so each card only
/// needs its time, not the full date repeated on every row.
private struct HistoryDayHeader: View {
    let day: Date
    let count: Int

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "M월 d일 (E)"
        return formatter
    }()

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: title).font(.subheadline.weight(.semibold))
            Text(verbatim: "\(count)건").font(.caption).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.top, 14)
        .padding(.bottom, 6)
        .background(Brand.inkDeep)
    }

    private var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "오늘 · " + Self.formatter.string(from: day) }
        if calendar.isDateInYesterday(day) { return "어제 · " + Self.formatter.string(from: day) }
        return Self.formatter.string(from: day)
    }
}

/// One dictation. The final text (what was pasted) is the card; the
/// pre-refinement transcript is hidden unless asked for, and when shown it
/// sits in its own labelled, differently-toned box with its own copy button
/// — the two never share a truncation or a "복사" (user feedback 2026-12-09:
/// the raw text read as a clipped continuation of the final text, and only
/// the final text had a visible copy button).
struct HistoryCard: View {
    let item: HistoryItem
    var query: String = ""
    let showsRawEverywhere: Bool
    let copied: Set<HistoryCopyKind>
    let onCopy: () -> Void
    let onCopyRaw: () -> Void
    let onDelete: () -> Void

    @State private var expanded: Bool
    @State private var showsRawHere: Bool
    @State private var hovering = false
    /// Measured, not guessed: the collapsed text's height vs. the same text
    /// laid out in full at the same width. A character-count heuristic put
    /// "전체 보기" under short-but-wide text that wasn't cut at all.
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    init(item: HistoryItem, query: String = "", showsRawEverywhere: Bool, copied: Set<HistoryCopyKind>,
         onCopy: @escaping () -> Void, onCopyRaw: @escaping () -> Void, onDelete: @escaping () -> Void,
         initiallyExpanded: Bool = false, initiallyShowsRaw: Bool = false) {
        self.item = item
        self.query = query
        self.showsRawEverywhere = showsRawEverywhere
        self.copied = copied
        self.onCopy = onCopy
        self.onCopyRaw = onCopyRaw
        self.onDelete = onDelete
        _expanded = State(initialValue: initiallyExpanded)
        _showsRawHere = State(initialValue: initiallyShowsRaw)
    }

    private static let collapsedLines = 6

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "a h:mm"
        return formatter
    }()

    private var wasRefined: Bool { item.refinedText != nil }
    /// The search hit is only in the pre-refinement text (refinement fixed or
    /// dropped the word) — show the raw box, or the card looks like a miss.
    private var matchesOnlyRaw: Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard wasRefined, !q.isEmpty else { return false }
        return !item.insertedText.localizedCaseInsensitiveContains(q)
            && item.rawText.localizedCaseInsensitiveContains(q)
    }
    private var showsRaw: Bool { wasRefined && (showsRawEverywhere || showsRawHere || matchesOnlyRaw) }
    private var isTruncated: Bool { fullHeight > collapsedHeight + 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header

            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: wasRefined ? "최종 결과" : "결과 (정제 없이 원문 그대로)")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(wasRefined ? Brand.accentText : .secondary)
                Text(verbatim: item.insertedText)
                    .font(.body)
                    .lineSpacing(3)
                    .foregroundStyle(Brand.inkText)
                    .textSelection(.enabled)
                    .lineLimit(expanded ? nil : Self.collapsedLines)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(alignment: .topLeading) {
                        if !expanded {
                            GeometryReader { box in
                                Text(verbatim: item.insertedText)
                                    .font(.body)
                                    .lineSpacing(3)
                                    .frame(width: box.size.width, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .hidden()
                                    .background(GeometryReader { full in
                                        Color.clear
                                            .onAppear { fullHeight = full.size.height; collapsedHeight = box.size.height }
                                            .onChange(of: full.size.height) { _, h in fullHeight = h }
                                            .onChange(of: box.size.height) { _, h in collapsedHeight = h }
                                    })
                            }
                        }
                    }
                if expanded || isTruncated {
                    Button(expanded ? "접기" : "전체 보기") { expanded.toggle() }
                        .buttonStyle(.link)
                        .font(.caption)
                        .foregroundStyle(Brand.accentText)
                }
            }

            if showsRaw {
                rawBox
            }
        }
        .padding(14)
        .background(Brand.inkRaise.opacity(hovering ? 0.9 : 0.6), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Brand.inkText.opacity(0.06)))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("최종 결과 복사") { onCopy() }
            if wasRefined {
                Button("정제 전 원본 복사") { onCopyRaw() }
            }
            Divider()
            Button("삭제", role: .destructive) { onDelete() }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: Self.timeFormatter.string(from: item.createdAt))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if let appName {
                chip(appName, foreground: .secondary, background: Brand.inkText.opacity(0.08))
            }
            if wasRefined {
                chip("정제됨", foreground: Brand.accentText, background: Brand.accent.opacity(0.14))
            } else {
                chip("원문 그대로", foreground: .secondary, background: Brand.inkText.opacity(0.08))
            }
            outcomeBadge
            Text(verbatim: "\(item.insertedText.count)자")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 8)
            if wasRefined && !showsRawEverywhere && !matchesOnlyRaw {
                Button(showsRawHere ? "원본 숨기기" : "원본 보기") { showsRawHere.toggle() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            copyButton(copied.contains(.final), title: "복사", action: onCopy)
            Menu {
                if wasRefined { Button("정제 전 원본 복사") { onCopyRaw() } }
                Button("삭제", role: .destructive) { onDelete() }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("더 보기")
        }
    }

    private var rawBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label {
                    Text(verbatim: "정제 전 원본 · 받아쓴 그대로 (\(item.rawText.count)자)" + (matchesOnlyRaw ? " · 검색어가 원본에만 있음" : ""))
                } icon: {
                    Image(systemName: "waveform")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                Spacer()
                copyButton(copied.contains(.raw), title: "원본 복사", action: onCopyRaw)
                    .controlSize(.small)
            }
            Text(verbatim: item.rawText)
                .font(.callout)
                .lineSpacing(2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Brand.inkDeep.opacity(0.7), in: RoundedRectangle(cornerRadius: 9))
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .strokeBorder(Brand.inkText.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        )
    }

    private func copyButton(_ isCopied: Bool, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(isCopied ? "복사됨" : title, systemImage: isCopied ? "checkmark" : "doc.on.doc")
                .font(.caption.weight(.semibold))
                .foregroundStyle(isCopied ? Brand.onAccent : Brand.accentText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(isCopied ? Brand.accent : Brand.accent.opacity(0.14), in: Capsule())
        }
        .buttonStyle(.plain)
        .animation(.easeOut(duration: 0.15), value: isCopied)
    }

    private func chip(_ text: String, foreground: some ShapeStyle, background: some ShapeStyle) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(background, in: Capsule())
    }

    /// Cached — see `AppNameResolver`. This runs in `body` for every visible
    /// card, so the uncached LaunchServices lookup (0.7–10ms each) was the
    /// history tab's scroll jank.
    private var appName: String? {
        guard let bundleID = item.targetBundleID else { return nil }
        return AppNameResolver.name(for: bundleID)
    }

    @ViewBuilder
    private var outcomeBadge: some View {
        switch item.outcome {
        case "inserted":
            EmptyView()
        case "clipboard":
            chip("클립보드로", foreground: Color.blue, background: Color.blue.opacity(0.15))
        default:
            chip("삽입 실패", foreground: Brand.warningAmber, background: Brand.warningAmber.opacity(0.15))
        }
    }
}

/// Test/capture: the card's states side by side with neutral sample text
/// (`bash scripts/shoot.sh out.png --test-history-cards`) — the history tab
/// itself shows real dictations, which must not end up in screenshots.
struct HistoryCardSamples: View {
    private static let long = String(repeating: "회의 메모를 정리해서 팀 채널에 공유해 주세요. 다음 주 일정은 화요일로 옮기고, 자료는 금요일까지 받기로 했습니다. ", count: 10)
    private static func item(_ raw: String, _ refined: String?, minutesAgo: Double, outcome: String = "inserted") -> HistoryItem {
        HistoryItem(rawText: raw, refinedText: refined, targetBundleID: "com.apple.TextEdit", outcome: outcome,
                    durationSeconds: 12, createdAt: Date().addingTimeInterval(-minutesAgo * 60))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HistoryCard(item: Self.item("음 회의 메모 정리해서 어 공유해 줘", "회의 메모 정리해서 공유해 줘.", minutesAgo: 2),
                            showsRawEverywhere: false, copied: [.final], onCopy: {}, onCopyRaw: {}, onDelete: {})
                HistoryCard(item: Self.item("그 " + Self.long, Self.long, minutesAgo: 5),
                            showsRawEverywhere: false, copied: [], onCopy: {}, onCopyRaw: {}, onDelete: {})
                HistoryCard(item: Self.item("그 " + Self.long, Self.long, minutesAgo: 6),
                            showsRawEverywhere: false, copied: [], onCopy: {}, onCopyRaw: {}, onDelete: {},
                            initiallyExpanded: true)
                HistoryCard(item: Self.item("오늘 일정 어 확인해 줘", "오늘 일정 확인해 줘.", minutesAgo: 9),
                            query: "어", showsRawEverywhere: false, copied: [.raw], onCopy: {}, onCopyRaw: {}, onDelete: {})
                HistoryCard(item: Self.item("파일 이름 바꿔 줘", nil, minutesAgo: 12, outcome: "clipboard"),
                            showsRawEverywhere: false, copied: [], onCopy: {}, onCopyRaw: {}, onDelete: {})
            }
            .padding(20)
        }
        .frame(width: 820, height: 1100)
        .background(Brand.inkDeep)
    }
}

// MARK: - Personal dictionary

/// CRUD screen for the personal dictionary (§3 N-3, BACKLOG v0.2-3).
/// Changes take effect on the next dictation — `AppDelegate` reads the
/// shared `FilePersonalDictionary` actor at pipeline time, so there is no
/// stale-cache path to invalidate here.
private struct DictionaryView: View {
    let dictionary: FilePersonalDictionary
    @State private var entries: [DictionaryEntry] = []
    /// Non-nil while the editor sheet is up; a fresh entry (empty term)
    /// means "add", an existing one means "edit".
    @State private var editorState: DictionaryEditorState?

    var body: some View {
        Group {
            if entries.isEmpty {
                ContentUnavailableView {
                    Label {
                        Text("개인 사전이 비어 있습니다")
                    } icon: {
                        Image(systemName: "character.book.closed")
                            .foregroundStyle(Brand.accent)
                    }
                } description: {
                    Text("자주 틀리는 이름·서비스명·전문 용어를 등록하면 인식(바이어싱) → 정제(보호) → 최종 치환 3단계에서 항상 올바른 표기로 나옵니다.")
                } actions: {
                    Button("용어 추가") { editorState = .add }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                List(entries) { entry in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.term).font(.body.weight(.semibold))
                        if !entry.variants.isEmpty {
                            Text("치환 대상: \(entry.variants.joined(separator: ", "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { editorState = .edit(entry) }
                    .contextMenu {
                        Button("수정") { editorState = .edit(entry) }
                        Button("삭제", role: .destructive) { delete(entry) }
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Brand.inkDeep)
        .navigationTitle("개인 사전")
        .toolbar {
            ToolbarItem {
                Button {
                    editorState = .add
                } label: {
                    Label("용어 추가", systemImage: "plus")
                }
                .help("용어 추가")
            }
        }
        .sheet(item: $editorState) { state in
            DictionaryEntryEditor(state: state) { term, variants in
                Task {
                    switch state {
                    case .add:
                        await dictionary.add(term: term, variants: variants)
                    case .edit(let original):
                        await dictionary.update(DictionaryEntry(id: original.id, term: term, variants: variants))
                    }
                    await reload()
                }
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        entries = await dictionary.entries()
    }

    private func delete(_ entry: DictionaryEntry) {
        Task {
            await dictionary.delete(id: entry.id)
            await reload()
        }
    }
}

private enum DictionaryEditorState: Identifiable {
    case add
    case edit(DictionaryEntry)

    var id: String {
        switch self {
        case .add: "add"
        case .edit(let entry): entry.id.uuidString
        }
    }
}

private struct DictionaryEntryEditor: View {
    let state: DictionaryEditorState
    let onSave: (String, [String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var term = ""
    @State private var variantsText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isEditing ? "용어 수정" : "용어 추가")
                .font(.headline)

            VStack(alignment: .leading, spacing: 4) {
                TextField("올바른 표기 (예: 옴씨)", text: $term)
                Text("인식 힌트와 정제 보호에 그대로 쓰이는 최종 표기입니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                TextField("잘못 나오는 표기들 — 쉼표로 구분 (예: 옴 씨, 옴시)", text: $variantsText)
                Text("전사/정제 결과에 이 표기가 나타나면 위의 올바른 표기로 자동 치환됩니다. 비워 둬도 인식 힌트·정제 보호는 동작합니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("취소") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "저장" : "추가") {
                    onSave(
                        term.trimmingCharacters(in: .whitespacesAndNewlines),
                        variantsText
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                    )
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            if case .edit(let entry) = state {
                term = entry.term
                variantsText = entry.variants.joined(separator: ", ")
            }
        }
    }

    private var isEditing: Bool {
        if case .edit = state { return true }
        return false
    }
}

// MARK: - Window controller

/// Owns the main app window. While the window is open the process promotes
/// itself to a regular app (Dock icon, ⌘-tab entry — the "독립 앱" feel the
/// user asked for); closing it demotes back to the accessory/menu-bar-only
/// policy so day-to-day dictation stays unobtrusive.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private let historyStore: SQLiteHistoryStore
    private let personalDictionary: FilePersonalDictionary
    private var window: NSWindow?

    init(historyStore: SQLiteHistoryStore, personalDictionary: FilePersonalDictionary) {
        self.historyStore = historyStore
        self.personalDictionary = personalDictionary
    }

    private func makeRootView(section: String?) -> MainView {
        MainView(historyStore: historyStore, personalDictionary: personalDictionary, initialSection: section)
    }

    /// `activate: false` shows the window without yanking focus from the
    /// frontmost app — used by the `--no-activate` test hook so visual
    /// verification doesn't interrupt whatever the user is doing.
    func show(section: String? = nil, activate: Bool = true) {
        NSApp.setActivationPolicy(.regular)

        if let window {
            if let section {
                window.contentView = NSHostingView(rootView: makeRootView(section: section))
            }
            if activate { NSApp.activate(ignoringOtherApps: true) }
            window.makeKeyAndOrderFront(nil)
            HwhisperLog.log("main window shown: section=\(section ?? "(kept)") number=\(window.windowNumber)")
            return
        }

        let hostingView = NSHostingView(rootView: makeRootView(section: section))
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "hwhisper"
        // 브랜드 외형: 사용자가 고른 화면 테마(다크=먹 세계 / 라이트=청자 종이)를
        // 창 전체(타이틀바 포함)에 적용한다. 타이틀바는 투명하게 눌러 사이드바/
        // 콘텐츠 그라운드가 끝까지 차오르게 한다.
        newWindow.appearance = AppTheme.current.nsAppearance
        newWindow.backgroundColor = Brand.inkDeepNSColor
        newWindow.titlebarAppearsTransparent = true
        newWindow.contentView = hostingView
        newWindow.isReleasedWhenClosed = false
        newWindow.delegate = self
        newWindow.center()
        newWindow.setFrameAutosaveName("HwhisperMainWindow")
        window = newWindow

        if activate { NSApp.activate(ignoringOtherApps: true) }
        newWindow.makeKeyAndOrderFront(nil)
        // 무음 실패 금지: "창이 안 뜬다" 류 보고를 로그만으로 판별할 수
        // 있도록 표시 사실·프레임·윈도우 번호를 남긴다 (screencapture -l
        // 검증 훅이기도 함).
        HwhisperLog.log("main window shown: section=\(section ?? "default") frame=\(newWindow.frame) number=\(newWindow.windowNumber)")
    }

    func windowWillClose(_ notification: Notification) {
        // Back to menu-bar-only once the main window goes away, unless some
        // other regular window (e.g. Settings opened standalone) is visible.
        DispatchQueue.main.async {
            let hasVisibleWindow = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey && $0 !== self.window }
            if !hasVisibleWindow {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }
}
