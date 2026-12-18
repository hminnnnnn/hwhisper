import SwiftUI
import HwhisperCore

/// Thin capsule bar; turns amber past 80% so a nearly-spent limit stands out.
struct UsageBar: View {
    let fraction: Double
    var width: CGFloat? = nil
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Brand.inkText.opacity(0.14))
                Capsule()
                    .fill(fraction >= 0.8 ? Brand.warningAmber : Brand.accent)
                    .frame(width: max(fraction > 0 ? 3 : 0, geo.size.width * fraction))
            }
        }
        .frame(width: width, height: height)
    }
}

private func providerSymbol(_ id: String) -> String {
    switch id {
    case "openai": "circle.hexagongrid"
    case "gemini": "sparkles"
    case "ollama": "desktopcomputer"
    default: "cloud"
    }
}

/// Amber account-problem line under a usage row ("크레딧 없음 · 11:34부터
/// Gemini로 정제 중"), plus a link to where it's fixed when there is one.
/// Renders nothing for a healthy provider.
private struct UsageAlertLine: View {
    let row: UsageRow
    let font: Font

    var body: some View {
        if let alert = row.alert {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(verbatim: alert).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                if let url = row.alertURL {
                    Spacer(minLength: 4)
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Text(verbatim: "결제 확인 ↗")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Brand.accent)
                    .help("OpenAI 콘솔의 크레딧·청구 페이지를 엽니다")
                }
            }
            .font(font.weight(.semibold))
            .foregroundStyle(Brand.warningAmber)
        }
    }
}

/// Settings → 텍스트 정제 → 사용량. Detailed rows plus the monthly budget,
/// the optional OpenAI admin key (organization-wide spend), and links to the
/// consoles for what no API key can read (credit balance).
struct UsageCardView: View {
    @ObservedObject private var monitor = UsageMonitor.shared
    @State private var detailed = true
    @State private var editingAdminKey = false
    @State private var adminKeyDraft = ""
    @State private var budgetText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker("", selection: $detailed) {
                    Text("상세").tag(true)
                    Text("간략").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 140)
                Spacer()
                if let at = monitor.lastUpdated {
                    Text(verbatim: "갱신 \(at.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Button {
                    Task { await monitor.refresh(forceOrganization: true) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .help("사용량 새로고침")
            }

            if monitor.rows.isEmpty {
                Text(verbatim: "아직 기록된 정제가 없습니다. 받아쓰기를 하면 여기에 쌓입니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(monitor.rows) { row in
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Image(systemName: providerSymbol(row.id)).foregroundStyle(Brand.accent).frame(width: 16)
                        Text(verbatim: row.title).font(.callout.weight(.semibold))
                        Text(verbatim: row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Text(verbatim: row.valueText).font(.callout.monospacedDigit())
                    }
                    if let f = row.fraction {
                        UsageBar(fraction: f)
                    }
                    if !row.resetText.isEmpty {
                        Text(verbatim: row.resetText).font(.caption2).foregroundStyle(.secondary)
                    }
                    UsageAlertLine(row: row, font: .caption)
                    if detailed {
                        ForEach(row.details.filter { !$0.isEmpty }, id: \.self) { line in
                            Text(verbatim: line).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.vertical, 2)
            }

            if detailed {
                Divider()
                HStack {
                    Text(verbatim: "OpenAI 월 예산")
                    Spacer()
                    TextField("", text: $budgetText, prompt: Text(verbatim: "10"))
                        .frame(width: 64)
                        .multilineTextAlignment(.trailing)
                        .onSubmit(applyBudget)
                    Text(verbatim: "USD").foregroundStyle(.secondary)
                }
                Text(verbatim: "막대의 기준입니다. 이 앱이 이 Mac에서 쓴 금액(정가 기준 추정)을 이 값과 비교합니다. API 키에 건 월 한도와 맞춰 두면 좋습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 6) {
                    if editingAdminKey || !monitor.hasAdminKey {
                        HStack {
                            SecureField("OpenAI 관리자 키 (sk-admin-…, 선택)", text: $adminKeyDraft)
                            Button("저장") {
                                monitor.setAdminKey(adminKeyDraft)
                                adminKeyDraft = ""
                                editingAdminKey = false
                            }
                            .disabled(adminKeyDraft.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    } else {
                        HStack {
                            Label(title: { Text(verbatim: "관리자 키 등록됨 — 조직 전체 사용액 표시") },
                                  icon: { Image(systemName: "checkmark.seal.fill").foregroundStyle(Brand.accent) })
                                .font(.caption)
                            Spacer()
                            Button("변경") { editingAdminKey = true }.font(.caption)
                        }
                    }
                    Text(verbatim: "관리자 키(읽기 전용 권장)를 넣으면 다른 기기·도구 사용분까지 포함한 조직 전체 이번 달 사용액을 보여 줍니다. 크레딧 잔액은 어떤 API 키로도 읽을 수 없어 콘솔에서 확인해야 합니다.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 14) {
                        Link("OpenAI 크레딧·청구 ↗", destination: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!)
                        Link("Gemini 사용량 ↗", destination: URL(string: "https://aistudio.google.com/usage")!)
                    }
                    .font(.caption)
                }
            }
        }
        .onAppear {
            budgetText = String(format: "%g", monitor.budgetUSD)
            Task { await monitor.refresh() }
        }
    }

    private func applyBudget() {
        if let v = Double(budgetText.trimmingCharacters(in: .whitespaces)), v > 0 {
            monitor.budgetUSD = v
        } else {
            budgetText = String(format: "%g", monitor.budgetUSD)
        }
    }
}

/// Always-visible strip at the bottom of the main window (Orca-style):
/// `사용량  ⬡ OpenAI ▬▬ $0.42/$10 · 27d  ✦ Gemini ▬ 12/500 · 9h  ↻`.
struct UsageFooterBar: View {
    @ObservedObject private var monitor = UsageMonitor.shared

    var body: some View {
        HStack(spacing: 14) {
            Text(verbatim: "사용량").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(monitor.rows) { row in
                HStack(spacing: 6) {
                    Image(systemName: row.alert == nil ? providerSymbol(row.id) : "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(row.alert == nil ? Brand.accent : Brand.warningAmber)
                    Text(verbatim: row.title).font(.caption2.weight(.semibold)).foregroundStyle(Brand.inkText.opacity(0.85))
                    if let f = row.fraction { UsageBar(fraction: f, width: 44, height: 4) }
                    Text(verbatim: row.shortResetText.isEmpty ? row.valueText : "\(row.valueText) · \(row.shortResetText)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(Brand.inkText.opacity(0.8))
                        .lineLimit(1)
                }
                .help("\(row.title) · \(row.subtitle)\(row.alert.map { "\n\($0)" } ?? "")\n\(row.resetText)\n\(row.details.joined(separator: "\n"))")
            }
            Spacer(minLength: 0)
            Button {
                Task { await monitor.refresh(forceOrganization: true) }
            } label: {
                Image(systemName: "arrow.clockwise").font(.caption2)
            }
            .buttonStyle(.borderless)
            .help("사용량 새로고침")
        }
        .padding(.horizontal, 14)
        .frame(height: 26)
        .background(Brand.inkDeep)
        .overlay(alignment: .top) { Divider() }
    }
}

/// Rows shown at the bottom of the menu-bar menu.
struct UsageMenuView: View {
    @ObservedObject private var monitor = UsageMonitor.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: "사용량").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if monitor.rows.isEmpty {
                Text(verbatim: "아직 기록된 정제가 없습니다").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(monitor.rows) { row in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Image(systemName: providerSymbol(row.id)).font(.caption).foregroundStyle(Brand.accent)
                        Text(verbatim: row.title).font(.caption.weight(.semibold))
                        Text(verbatim: row.subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Text(verbatim: row.valueText).font(.caption.monospacedDigit())
                    }
                    if let f = row.fraction { UsageBar(fraction: f, height: 4) }
                    if !row.resetText.isEmpty {
                        Text(verbatim: row.resetText).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    UsageAlertLine(row: row, font: .caption2)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 300, alignment: .leading)
    }
}
