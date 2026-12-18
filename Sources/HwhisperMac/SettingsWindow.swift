import AppKit
import SwiftUI
import KeyboardShortcuts
import HwhisperCore

/// Settings window content. M1 added the hotkey recorder; M2 (§4) adds the
/// "텍스트 정제" (text refinement) and "인식 언어" (recognition language)
/// sections. `KeyboardShortcuts.Recorder` persists the chosen shortcut to
/// `UserDefaults` itself; refinement/language settings persist via
/// `RefinementSettings` (API keys go to the Keychain, never UserDefaults).
/// State of the Settings "연결 테스트" button (Feature 1).
private enum ConnTestState: Equatable { case idle, testing, success, failure(String) }

/// A link-styled button with clear hover feedback — underline + brighter tint +
/// pointing-hand cursor. SwiftUI's plain `Link` gives no hover affordance on
/// macOS, so a click target didn't read as clickable (user request).
private struct HoverLink: View {
    let title: String
    let systemImage: String
    let url: URL
    var help: String = ""
    @State private var hovering = false

    var body: some View {
        Button {
            NSWorkspace.shared.open(url)
        } label: {
            Label {
                Text(title + " ↗").underline(hovering)
            } icon: {
                Image(systemName: systemImage)
            }
            .font(.footnote.weight(hovering ? .semibold : .regular))
            .foregroundStyle(hovering ? Brand.accentLight : Brand.accent)
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { h in
            hovering = h
            if h { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
    }
}

/// Races `operation` against a deadline so a hung request never leaves the
/// Settings test spinner stuck (mirrors the onboarding wizard's helper).
private func withSettingsTimeout<T: Sendable>(
    _ seconds: TimeInterval, operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            throw TextRefinerError.timedOut
        }
        guard let result = try await group.next() else { throw TextRefinerError.timedOut }
        group.cancelAll()
        return result
    }
}

struct SettingsView: View {
    /// True when hosted inside the main window's detail pane (which scrolls
    /// and sizes itself) rather than the fixed-size standalone window.
    var embedded = false

    @State private var themeMode: ThemeMode = AppTheme.current
    @State private var hotkeyMode: HotkeyMode = .current
    @State private var languageMode: RecognitionLanguageMode = .current
    @State private var soundFeedbackEnabled = SoundFeedbackSettings.isEnabled
    @State private var historyEnabled = HistorySettings.isEnabled
    @AppStorage("settingsTab") private var tab: SettingsTab = .general
    // Read from the system each time the view appears: the user can also
    // change it in System Settings > Login Items.
    @State private var launchAtLogin = LaunchAtLogin.isOn
    @State private var launchAtLoginNeedsApproval = LaunchAtLogin.needsApproval
    @State private var launchAtLoginError: String?

    @State private var refinementEnabled = RefinementSettings.isEnabled
    @State private var provider = RefinementSettings.provider
    @State private var model = RefinementSettings.model
    @State private var customEndpoint = RefinementSettings.customEndpoint
    @State private var apiKey = ""
    @State private var refinementStyle = RefinementSettings.refinementStyle
    @State private var showStyleExamples = false
    // Feature 1: Settings connection test
    @State private var connTestState: ConnTestState = .idle
    // Feature 2: manual-model-entry toggle for the curated picker
    @State private var customModelEntry = false
    // Compact API-key UX: the masked field is hidden once a key is set.
    @State private var editingKey = false

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabBar(selection: $tab)
                .padding(.horizontal, 20)
                .padding(.top, embedded ? 2 : 14)
                .padding(.bottom, 2)
            Form {
                switch tab {
                case .general: generalTab
                case .dictation: dictationTab
                case .refinement: refinementTab
                case .usage: usageTab
                }
            }
            .formStyle(.grouped)
            // 메인 창(먹 그라운드)에 임베드될 때는 Form의 시스템 배경을 걷어
            // 잉크가 비치게 하고, 섹션 카드만 떠 있게 둔다.
            .scrollContentBackground(embedded ? .hidden : .automatic)
        }
        .tint(Brand.accent)
        .frame(
            width: embedded ? nil : 520,
            height: embedded ? nil : 640
        )
        .onAppear {
            apiKey = RefinementSettings.apiKey(for: provider) ?? ""
        }
    }

    // MARK: - 일반

    @ViewBuilder private var generalTab: some View {
        Section {
            Picker(selection: $themeMode) {
                ForEach(ThemeMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            } label: {
                SettingLabel("화면 테마", "다크는 먹빛 배경, 라이트는 밝은 청자 종이 배경입니다. 열려 있는 모든 창에 바로 적용됩니다.")
            }
            .pickerStyle(.segmented)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: themeMode) { _, newValue in
                AppTheme.current = newValue
            }
        } header: {
            SettingsHeader("화면")
        }

        Section {
            if LaunchAtLogin.isAvailable {
                Toggle(isOn: Binding(
                    get: { launchAtLogin },
                    set: { newValue in
                        do {
                            try LaunchAtLogin.set(newValue)
                            launchAtLoginError = nil
                        } catch {
                            launchAtLoginError = "변경하지 못했습니다. 시스템 설정 > 일반 > 로그인 항목에서 직접 바꿔 주세요."
                            HwhisperLog.log("launch at login: toggle failed (\((error as NSError).code))")
                        }
                        launchAtLogin = LaunchAtLogin.isOn
                        launchAtLoginNeedsApproval = LaunchAtLogin.needsApproval
                    }
                )) {
                    VStack(alignment: .leading, spacing: 4) {
                        SettingLabel("로그인 시 자동 실행", "Mac을 켜면 메뉴 막대에 자동으로 뜹니다. 창은 열리지 않습니다.")
                        if launchAtLoginNeedsApproval || launchAtLoginError != nil {
                            Text(launchAtLoginError ?? "시스템 설정에서 허용이 꺼져 있어 아직 자동 실행되지 않습니다.")
                                .font(.callout)
                                .foregroundStyle(Brand.warningAmber)
                            Button("로그인 항목 설정 열기") { LaunchAtLogin.openSystemSettings() }
                                .buttonStyle(.link)
                                .font(.callout)
                                .foregroundStyle(Brand.accentText)
                        }
                    }
                }
                .onAppear {
                    launchAtLogin = LaunchAtLogin.isOn
                    launchAtLoginNeedsApproval = LaunchAtLogin.needsApproval
                }
            }

            Toggle(isOn: $soundFeedbackEnabled) {
                SettingLabel("사운드 피드백", "녹음 시작·끝을 짧은 소리로 알립니다.")
            }
            .onChange(of: soundFeedbackEnabled) { _, newValue in
                SoundFeedbackSettings.isEnabled = newValue
            }

            Toggle(isOn: $historyEnabled) {
                SettingLabel("히스토리 저장", "받아쓴 결과를 이 Mac에만 저장해 히스토리 탭에서 검색·복사합니다. 외부로 보내지 않습니다.")
            }
            .onChange(of: historyEnabled) { _, newValue in
                HistorySettings.isEnabled = newValue
            }
        } header: {
            SettingsHeader("앱 동작")
        }
    }

    // MARK: - 받아쓰기

    @ViewBuilder private var dictationTab: some View {
        Section {
            Picker(selection: $hotkeyMode) {
                ForEach(HotkeyMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            } label: {
                SettingLabel("단축키 방식")
            }
            .onChange(of: hotkeyMode) { _, newValue in
                HotkeyMode.current = newValue
            }

                if hotkeyMode == .combination {
                    // Custom recorder instead of `KeyboardShortcuts.Recorder`:
                    // that view's `RecorderCocoa.init` calls the library's
                    // `Bundle.module`, which `fatalError`s in our hand-
                    // assembled (non-Xcode) .app because it can't locate the
                    // KeyboardShortcuts resource bundle — crashing the app the
                    // moment this Form row lays out (confirmed via a user
                    // crash report). This captures the combo ourselves and
                    // stores it through the non-UI `setShortcut` API, which
                    // never touches `Bundle.module`.
                    ShortcutRecorderRow()
                }

                if hotkeyMode == .singleKeyCustom {
                    SingleKeyRecorderRow()
                }

                Group {
                    switch hotkeyMode {
                    case .combination:
                        Text("단축키를 한 번 누르면 녹음이 시작되고, 다시 누르면 녹음이 끝나며 바로 받아쓰기와 삽입이 진행됩니다(토글 방식). 누르고 있을 필요는 없습니다.")
                    case .singleKeyFn:
                        Text("fn 키를 짧게 한 번 탭하면 녹음이 시작/종료됩니다. 다른 키와 함께 누르면(조합) 무시됩니다. macOS의 기본 fn 동작과 겹치지 않도록 시스템 설정 > 키보드 > 🌐 키 누르면 실행에서 '아무 동작 안 함'으로 바꿔 주세요. 최초 사용 시 '입력 모니터링' 권한 요청이 뜰 수 있습니다.")
                    case .singleKeyRightCommand, .singleKeyRightOption:
                        Text("선택한 키를 짧게 한 번 탭하면 녹음이 시작/종료됩니다. 다른 키와 함께 누르면(조합, 예: 우측⌘+C) 무시되어 원래 동작을 방해하지 않습니다. 최초 사용 시 '입력 모니터링' 권한 요청이 뜰 수 있습니다.")
                    case .singleKeyCustom:
                        // verbatim: SwiftUI Text parses a String literal as a
                        // LocalizedStringKey and renders inline Markdown. The
                        // tildes in "F1~F20"/"F13~F19" would otherwise trigger
                        // GFM strikethrough (single ~ is enough), striking out
                        // everything between them. verbatim disables Markdown.
                        Text(verbatim: "원하는 키를 직접 지정합니다 — 보조키(⌘/⌥/⌃/⇧ 좌·우, fn)와 함수키를 쓸 수 있습니다. 일반 문자·숫자·방향키·Return 등은 타이핑/이동과 충돌해 지원하지 않습니다(선택 시 안내가 표시됩니다). 지정한 키를 짧게 탭하면 녹음이 시작/종료됩니다.")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } header: {
            SettingsHeader("단축키")
        }

        Section {
            Picker(selection: $languageMode) {
                ForEach(RecognitionLanguageMode.allCases, id: \.self) { mode in
                    Text(mode.displayName).tag(mode)
                }
            } label: {
                SettingLabel("인식 언어", "영어로 말했는데 한국어로 잘못 나오면 '영어'를 고르세요. '자동'은 한국어를 우선 인식합니다.")
            }
            .onChange(of: languageMode) { _, newValue in
                RecognitionLanguageMode.current = newValue
            }
        } header: {
            SettingsHeader("음성 인식")
        }
    }

    // MARK: - 정제

    @ViewBuilder private var refinementTab: some View {
        Section {
            Toggle(isOn: $refinementEnabled) {
                SettingLabel("정제 사용", "받아쓴 글에서 군말을 지우고 문장부호·띄어쓰기를 고칩니다. 글자만 선택한 공급자로 보내고, 음성은 어떤 경우에도 보내지 않습니다. 실패하면 원래 받아쓴 글이 그대로 들어갑니다.")
            }
            .onChange(of: refinementEnabled) { _, newValue in
                RefinementSettings.isEnabled = newValue
            }
        } header: {
            SettingsHeader("텍스트 정제")
        }

        if refinementEnabled {
            Section {
                    Picker(selection: $refinementStyle) {
                        ForEach(RefinementStyle.allCases, id: \.self) { style in
                            Text(style.displayName).tag(style)
                        }
                    } label: {
                        SettingLabel("정리 강도")
                    }
                    .onChange(of: refinementStyle) { _, newValue in
                        RefinementSettings.refinementStyle = newValue
                    }

                    VStack(alignment: .leading, spacing: 7) {
                        Text("‘다듬기 + 구조화’는 다듬기를 그대로 포함하고, 여기에 항목이 여럿이면 번호 목록으로 정리하는 단계가 더해집니다. (필러 제거·문장부호 교정·말투 유지는 두 방식 공통)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        DisclosureGroup(isExpanded: $showStyleExamples) {
                            styleExamples
                        } label: {
                            Text(showStyleExamples ? "예시 숨기기" : "예시 보기")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Brand.accent)
                        }
                        .tint(Brand.accent)
                    }

            } header: {
                SettingsHeader("정리 방식")
            }

            Section {
                    Picker(selection: $provider) {
                        ForEach(RefinerProvider.allCases, id: \.self) { p in
                            Text(p.displayName).tag(p)
                        }
                    } label: {
                        SettingLabel("AI 공급자")
                    }
                    .onChange(of: provider) { _, newValue in
                        RefinementSettings.provider = newValue
                        model = RefinementSettings.model
                        apiKey = RefinementSettings.apiKey(for: newValue) ?? ""
                        connTestState = .idle
                        customModelEntry = false
                        editingKey = false
                    }

                    // MODEL GROUP — picker + feature badges + note wrapped in a
                    // VStack so they form ONE grouped-Form row. Otherwise the
                    // grouped style draws a divider between the picker and its
                    // own badges/note, making them read as unrelated (user
                    // request). "직접 입력" is the escape hatch for any model ID.
                    VStack(alignment: .leading, spacing: 8) {
                        if customModelEntry {
                            HStack {
                                TextField("모델명:", text: $model)
                                    .onChange(of: model) { _, v in RefinementSettings.model = v }
                                Button("목록에서 선택") { customModelEntry = false }
                                    .font(.callout)
                            }
                        } else {
                            Picker(selection: $model) {
                                ForEach(modelChoices, id: \.id) { c in
                                    Text(c.id).tag(c.id)
                                }
                                Text("직접 입력…").tag("__custom__")
                            } label: {
                                SettingLabel("모델")
                            }
                            .onChange(of: model) { _, v in
                                if v == "__custom__" { model = RefinementSettings.model; customModelEntry = true }
                                else { RefinementSettings.model = v }
                            }
                            if !selectedModelBadges.isEmpty {
                                HStack(spacing: 6) {
                                    ForEach(selectedModelBadges, id: \.self) { badge in
                                        Text(badge)
                                            .font(.caption2.weight(.semibold))
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 3)
                                            .background(Capsule().fill(Brand.accent.opacity(0.16)))
                                            .foregroundStyle(Brand.accent)
                                    }
                                }
                                // Right-aligned so the badges sit directly under
                                // the model name (which the picker renders on the
                                // right), not off on the left (user request).
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            }
                            if provider == .gemini {
                                Text("받아쓰기 정제엔 경량 flash 계열이 빠르고 무료 한도에 넉넉해, 기본값이 이 작업에 적합합니다.")
                                    .font(.callout).foregroundStyle(.secondary)
                            } else if provider == .openai {
                                Text(verbatim: "gpt-6.1-terra는 필러를 지우고 목록·단락으로 확실히 정리하면서 말투와 내용을 지킵니다(실사용 받아쓰기 92건 비교). 대신 4~15초가 걸려, 정리하는 동안 진행 상황을 보여 줍니다. ChatGPT 구독의 API 크레딧이나 유료 키를 씁니다.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            if provider.allowsCrossProviderFailover {
                                Text(verbatim: "정제에 실패하면 키가 등록된 다른 클라우드 공급자로 자동 전환합니다. 받아쓴 글이 그 공급자에게도 전송될 수 있습니다.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }

                    // API-KEY GROUP — key status + connection test + usage + the
                    // request timeout wrapped in ONE VStack row, so everything
                    // about the key/connection stays together without dividers
                    // splitting them off (user request). For custom provider the
                    // endpoint sits at the top of the same group.
                    VStack(alignment: .leading, spacing: 12) {
                        if provider == .custom {
                            TextField("엔드포인트 URL:", text: $customEndpoint, prompt: Text("https://…/chat/completions"))
                                .onChange(of: customEndpoint) { _, newValue in
                                    RefinementSettings.customEndpoint = newValue
                                }
                        }
                        if provider.requiresAPIKey {
                            // Compact key UX: no always-visible masked field.
                            if editingKey || apiKey.trimmingCharacters(in: .whitespaces).isEmpty {
                                HStack {
                                    SecureField("API 키 입력", text: $apiKey)
                                        .onChange(of: apiKey) { _, newValue in
                                            RefinementSettings.setAPIKey(newValue, for: provider)
                                            connTestState = .idle
                                        }
                                    Button("완료") { editingKey = false }
                                        .disabled(apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                                }
                            } else {
                                HStack {
                                    Label("API 키 등록 완료", systemImage: "checkmark.seal.fill")
                                        .font(.callout).foregroundStyle(.green)
                                    Spacer()
                                    Button("변경") { editingKey = true }
                                        .font(.callout)
                                }
                            }
                            HStack(spacing: 12) {
                                Button {
                                    Task { await runConnectionTest() }
                                } label: {
                                    if connTestState == .testing {
                                        HStack(spacing: 5) { ProgressView().controlSize(.small); Text("확인 중") }
                                    } else {
                                        Text("연결 테스트")
                                    }
                                }
                                .controlSize(.small)
                                .disabled(connTestState == .testing || apiKey.trimmingCharacters(in: .whitespaces).isEmpty)
                                if let usageURL = provider.usageDashboardURL {
                                    HoverLink(title: "사용량 확인", systemImage: "chart.bar", url: usageURL,
                                              help: "남은 무료 할당량은 API로 조회 불가 — 공식 대시보드에서 확인")
                                }
                                Spacer()
                                connTestFeedback
                            }
                        } else {
                            Text("Ollama 로컬 서버는 API 키가 필요 없습니다 (localhost에서 직접 실행 중이어야 합니다).")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
            } header: {
                SettingsHeader("AI 공급자 · 모델")
            }
        }
    }

    // MARK: - 사용량

    @ViewBuilder private var usageTab: some View {
        Section {
            UsageCardView()
        } header: {
            SettingsHeader("정제 사용량")
        } footer: {
            Text(verbatim: "이 Mac에서 이 앱이 보낸 정제 요청을 직접 셉니다(받아쓴 내용은 저장하지 않고 토큰 수만 기록). 금액은 정가 기준 추정입니다.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    /// Curated model choices for the picker (id + feature badges), with the
    /// currently-set model guaranteed present so it stays selected even if not
    /// in the curated list.
    private var modelChoices: [(id: String, badges: [String])] {
        var choices = provider.curatedModels
        if !model.isEmpty, !choices.contains(where: { $0.id == model }) {
            choices.insert((id: model, badges: ["현재 설정"]), at: 0)
        }
        return choices
    }

    /// Feature badges for the currently-selected model (shown under the picker).
    private var selectedModelBadges: [String] {
        modelChoices.first(where: { $0.id == model })?.badges ?? []
    }

    @ViewBuilder
    private var connTestFeedback: some View {
        switch connTestState {
        case .idle, .testing:
            EmptyView()
        case .success:
            Label("인증되었습니다", systemImage: "checkmark.circle.fill")
                .font(.footnote).foregroundStyle(.green)
        case .failure(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.orange).lineLimit(2)
        }
    }


    /// Feature 1: a minimal real refine call to validate the current
    /// key/endpoint/model right now (mirrors the onboarding connection test).
    private func runConnectionTest() async {
        connTestState = .testing
        let endpointString = RefinementSettings.endpoint(for: provider)
        guard let url = URL(string: endpointString), !endpointString.isEmpty else {
            connTestState = .failure("엔드포인트 설정 오류"); return
        }
        // Same policy gate as the real pipeline — without it this test used
        // to report "인증되었습니다" for an endpoint the pipeline would then
        // silently refuse (and an http:// test would send the key cleartext).
        if let rejection = RefinerEndpointPolicy.rejectionReason(for: url) {
            connTestState = .failure(rejection); return
        }
        let config = OpenAICompatibleRefinerConfig(
            endpoint: url, model: model,
            apiKey: apiKey.isEmpty ? nil : apiKey, timeout: 30, style: .polish,
            dialect: provider.requestDialect
        )
        do {
            // 30s: the slow-but-thorough models (gpt-6.1-terra ~4s even for
            // one sentence) shouldn't fail a connection test on time alone.
            _ = try await withSettingsTimeout(30) {
                try await OpenAICompatibleRefiner(config: config).refine("연결 테스트입니다.", context: RefinementContext())
            }
            connTestState = .success
            RefinementSettings.clearProviderFailure(provider)
        } catch {
            connTestState = .failure(describeConnError(error))
        }
    }

    private func describeConnError(_ error: Error) -> String {
        if let e = error as? TextRefinerError {
            switch e {
            case .timedOut: return "시간 초과 — 네트워크를 확인하세요."
            case .unavailable: return "정제를 사용할 수 없습니다."
            case .requestFailed(let m):
                if m.contains("401") || m.contains("403") { return "API 키가 올바르지 않습니다." }
                if m.contains("404") { return "모델을 찾을 수 없습니다 (모델명 확인)." }
                if m.contains("429") { return "요청 한도 초과 — 잠시 후 다시 시도." }
                return String(m.prefix(80))
            }
        }
        return "연결 실패: \(String(describing: error).prefix(60))"
    }

    // Real refiner outputs (HwhisperEval --refine-compare, gemini-3.1-flash-lite)
    // so the preview matches what the app actually produces.
    private static let exampleRaw = "어 이번에 개선할 게 세 가지인데 일단 홈 화면에 이번 주 통계가 안 뜨는 거 고치고 그리고 검색이 좀 느리니까 그것도 개선하고 마지막으로 온보딩에서 가끔 타임아웃 나는 거 그거 봐줘."
    private static let examplePolish = "이번에 개선할 게 세 가지인데, 일단 홈 화면에 이번 주 통계가 안 뜨는 거 고치고, 그리고 검색이 좀 느리니까 그것도 개선하고, 마지막으로 온보딩에서 가끔 타임아웃 나는 거 그거 봐줘."
    private static let exampleStructure = "이번에 개선할 게 세 가지인데,\n1. 홈 화면에 이번 주 통계가 안 뜨는 거 고치고\n2. 검색이 좀 느리니까 그것도 개선하고\n3. 온보딩에서 가끔 타임아웃 나는 거 그거 봐줘."

    /// Before/after preview of both styles on the same dictation, so the user
    /// can see how 다듬기 vs 구조화 actually differ before choosing.
    private var styleExamples: some View {
        VStack(alignment: .leading, spacing: 9) {
            exampleBlock("원문 (받아쓰기)", Self.exampleRaw, tint: .secondary)
            exampleBlock("다듬기", Self.examplePolish, tint: Brand.accent)
            exampleBlock("다듬기 + 구조화", Self.exampleStructure, tint: Brand.accent)
        }
        .padding(.top, 6)
    }

    private func exampleBlock(_ title: String, _ body: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            // verbatim: sample text contains "1." list markers and must not be
            // reinterpreted as Markdown.
            Text(verbatim: body)
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(9)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// A self-contained keyboard-shortcut recorder that replaces
/// `KeyboardShortcuts.Recorder` (which `fatalError`s via `Bundle.module` in
/// our non-Xcode .app — see the call site). It captures the next key combo
/// through a local `NSEvent` monitor and persists it with the library's
/// non-UI `setShortcut(_:for:)`, so the actual global-hotkey registration
/// (`GlobalHotkey`/`onKeyDown`) is unchanged.
private struct ShortcutRecorderRow: View {
    @State private var isRecording = false
    @State private var display: String = ShortcutRecorderRow.currentDescription()
    @State private var hasShortcut: Bool = KeyboardShortcuts.getShortcut(for: .toggleDictation) != nil
    @State private var monitor: Any?

    private static func currentDescription() -> String {
        KeyboardShortcuts.getShortcut(for: .toggleDictation)?.description ?? "지정되지 않음"
    }

    var body: some View {
        HStack {
            Text("딕테이션 단축키:")
            Spacer()
            if !isRecording && hasShortcut {
                Button("지우기") { clear() }
                    .buttonStyle(.borderless)
            }
            Button {
                isRecording ? stopRecording() : startRecording()
            } label: {
                Text(isRecording ? "키 조합을 누르세요… (Esc 취소)" : display)
                    .monospacedDigit()
                    .frame(minWidth: 150)
                    .padding(.vertical, 3)
                    .padding(.horizontal, 8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(isRecording ? Brand.accent : Color.secondary.opacity(0.4))
                    )
                    .foregroundStyle(isRecording ? Brand.accent : .primary)
            }
            .buttonStyle(.plain)
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        isRecording = true
        // Local monitor fires on the main thread; assumeIsolated lets us touch
        // @State/KeyboardShortcuts (main-actor) without a Sendable violation.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            MainActor.assumeIsolated { handle(event) }
            return nil // swallow the keystroke while recording
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
    }

    private func handle(_ event: NSEvent) {
        if event.keyCode == 53 { stopRecording(); return } // Esc cancels
        // Require ⌘/⌥/⌃ so we never bind a bare letter (or Shift+letter) as a
        // system-wide hotkey and clobber normal typing.
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        guard !mods.isEmpty, let shortcut = KeyboardShortcuts.Shortcut(event: event) else {
            NSSound.beep()
            return
        }
        KeyboardShortcuts.setShortcut(shortcut, for: .toggleDictation)
        display = shortcut.description
        hasShortcut = true
        stopRecording()
    }

    private func clear() {
        KeyboardShortcuts.setShortcut(nil, for: .toggleDictation)
        display = "지정되지 않음"
        hasShortcut = false
    }
}

/// Records a single modifier key for `.singleKeyCustom`. Captures the next
/// modifier key-down via a local `flagsChanged` monitor and stores its
/// key code in `HotkeyMode.customKeyCode` (which re-applies the monitor).
/// Only modifier keys `HotkeyMode.modifierInfo` knows are accepted.
private struct SingleKeyRecorderRow: View {
    @State private var isRecording = false
    @State private var display: String = SingleKeyRecorderRow.currentName()
    @State private var errorMessage: String?
    @State private var monitor: Any?

    private static func currentName() -> String {
        if let code = HotkeyMode.customKeyCode { return HotkeyMode.keyDisplayName(for: code) }
        return "지정되지 않음"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("단일 키:")
                Spacer()
                Button {
                    isRecording ? stopRecording() : startRecording()
                } label: {
                    Text(isRecording ? "키를 누르세요… (Esc 취소)" : display)
                        .frame(minWidth: 150)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 8)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(isRecording ? Brand.accent : Color.secondary.opacity(0.4))
                        )
                        .foregroundStyle(isRecording ? Brand.accent : .primary)
                }
                .buttonStyle(.plain)
            }
            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        errorMessage = nil
        isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            MainActor.assumeIsolated { handle(event) }
            return nil
        }
    }

    private func stopRecording() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
    }

    private func assign(_ code: CGKeyCode) {
        HotkeyMode.customKeyCode = code
        display = HotkeyMode.keyDisplayName(for: code)
        errorMessage = nil
        stopRecording()
    }

    private func handle(_ event: NSEvent) {
        if event.type == .flagsChanged {
            // Modifier key: accept on press (its flag bit set), ignore release.
            let code = CGKeyCode(event.keyCode)
            guard let info = HotkeyMode.modifierInfo(for: code) else { return }
            guard event.modifierFlags.contains(info.flag) else { return }
            assign(code)
            return
        }

        // keyDown (non-modifier)
        if event.keyCode == 53 { stopRecording(); return } // Esc cancels
        if HotkeyMode.isAssignableKeyDown(event) {
            assign(CGKeyCode(event.keyCode))
        } else {
            // Regular letter/number, or a navigation/edit key — can't be a
            // global single-key toggle. Stay in recording mode so the user
            // can try another key; show the red one-line notice.
            errorMessage = "해당 키는 설정이 불가능합니다."
            NSSound.beep()
        }
    }
}

/// Owns the settings `NSWindow` so `AppDelegate` (an `.accessory` app with no
/// Dock icon or main menu) can present a normal SwiftUI window on demand.
@MainActor
final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingView = NSHostingView(rootView: SettingsView())
        let newWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 700),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        newWindow.title = "hwhisper 설정"
        newWindow.appearance = AppTheme.current.nsAppearance
        newWindow.backgroundColor = Brand.inkDeepNSColor
        newWindow.contentView = hostingView
        newWindow.isReleasedWhenClosed = false
        newWindow.center()
        window = newWindow

        NSApp.activate(ignoringOtherApps: true)
        newWindow.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Settings layout pieces

/// Settings split into tabs (2026-12-10, user feedback: one long column of
/// eight cards, each with a paragraph of small print, read as a blur).
enum SettingsTab: String, CaseIterable {
    case general, dictation, refinement, usage

    var title: String {
        switch self {
        case .general: "일반"
        case .dictation: "받아쓰기"
        case .refinement: "정제"
        case .usage: "사용량"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .dictation: "mic"
        case .refinement: "wand.and.stars"
        case .usage: "chart.bar"
        }
    }
}

private struct SettingsTabBar: View {
    @Binding var selection: SettingsTab

    var body: some View {
        HStack(spacing: 6) {
            ForEach(SettingsTab.allCases, id: \.self) { tab in
                let selected = tab == selection
                Button {
                    selection = tab
                } label: {
                    Label(tab.title, systemImage: tab.symbol)
                        .font(.system(size: 14, weight: selected ? .semibold : .regular))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .foregroundStyle(selected ? Brand.accentText : .secondary)
                        .background(
                            Capsule().fill(selected ? Brand.accent.opacity(0.18) : .clear)
                        )
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }
}

/// A row's title with its explanation directly under it — the explanation
/// used to sit in a section footer, detached from the control it explains.
private struct SettingLabel: View {
    let title: String
    let detail: String?

    init(_ title: String, _ detail: String? = nil) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.system(size: 14, weight: .medium))
            if let detail {
                Text(verbatim: detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

private struct SettingsHeader: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(verbatim: title)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}
