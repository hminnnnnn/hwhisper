import AppKit
import SwiftUI
import KeyboardShortcuts
import HwhisperCore

// MARK: - Menu-bar icon (2026-12 redesign, concept C "mark + badge")

/// What the menu-bar icon is saying. The brand mark itself never changes —
/// only a small badge at its top-right does — so the item always reads as
/// hwhisper. The old icon swapped to a lone red `record.circle.fill` while
/// recording, which looked like the system's own microphone dot and named no
/// app (user feedback, 2026-12-09).
enum StatusIcon: Equatable {
    case idle, recording, transcribing, refining, success, failure

    var accessibilityLabel: String {
        switch self {
        case .idle: "hwhisper — 대기 중"
        case .recording: "hwhisper — 듣는 중"
        case .transcribing: "hwhisper — 받아쓰는 중"
        case .refining: "hwhisper — 다듬는 중"
        case .success: "hwhisper — 입력 완료"
        case .failure: "hwhisper — 오류"
        }
    }
}

/// Draws the status item: a template image of the brand mark (so macOS tints
/// it for light/dark/transparent menu bars and the highlighted state) plus a
/// layer-backed badge view on top. The badge is a separate view rather than
/// part of the image because a template image cannot carry colour, and a
/// non-template mark would stop following the menu bar's appearance.
@MainActor
final class StatusItemRenderer {
    /// Image canvas in points; the mark is drawn on a 24-unit grid inside it.
    private static let imageSide: CGFloat = 18
    private static let badgeSide: CGFloat = 8
    /// Badge centre in image coordinates (top-left origin).
    private static let badgeCenter = CGPoint(x: 15.4, y: 3.4)

    private weak var button: NSStatusBarButton?
    private let badge = StatusBadgeView()
    private(set) var current: StatusIcon = .idle

    static let markImage: NSImage = {
        let side = imageSide
        let image = NSImage(size: NSSize(width: side, height: side), flipped: true) { _ in
            let unit = side / 24
            let path = NSBezierPath()
            for (x, top, bottom) in [(2.6, 9.0, 15.0), (6.6, 5.5, 18.5), (10.6, 3.0, 21.0), (14.6, 7.5, 16.5)] {
                path.move(to: NSPoint(x: x * unit, y: top * unit))
                path.line(to: NSPoint(x: x * unit, y: bottom * unit))
            }
            path.move(to: NSPoint(x: 18.6 * unit, y: 12 * unit))
            path.line(to: NSPoint(x: 21.8 * unit, y: 12 * unit))
            path.lineWidth = 2.3 * unit
            path.lineCapStyle = .round
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }()

    init(button: NSStatusBarButton?) {
        self.button = button
        button?.image = Self.markImage
        button?.imagePosition = .imageOnly
        badge.wantsLayer = true
        badge.isHidden = true
        // Colours are resolved per appearance; re-draw when the menu bar
        // flips (Dark Mode, a wallpaper change on the transparent bar).
        badge.onAppearanceChange = { [weak self] in
            guard let self else { return }
            self.apply(self.current)
        }
        button?.addSubview(badge)
        apply(.idle)
    }

    func apply(_ state: StatusIcon) {
        current = state
        guard let button else { return }
        button.setAccessibilityLabel(state.accessibilityLabel)
        button.toolTip = state.accessibilityLabel
        guard let layer = badge.layer else { return }
        layer.sublayers?.forEach { $0.removeFromSuperlayer() }
        layer.removeAllAnimations()
        guard state != .idle else {
            badge.isHidden = true
            return
        }
        positionBadge(in: button)
        badge.isHidden = false

        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = dark ? NSColor(srgbRed: 0.373, green: 0.827, blue: 0.702, alpha: 1)   // #5FD3B3
                          : NSColor(srgbRed: 0.094, green: 0.451, blue: 0.376, alpha: 1)   // #187360
        let onAccent = dark ? NSColor(srgbRed: 0.024, green: 0.078, blue: 0.059, alpha: 1) : .white
        let amber = dark ? NSColor(srgbRed: 0.949, green: 0.749, blue: 0.349, alpha: 1)    // #F2BF59
                         : NSColor(srgbRed: 0.878, green: 0.643, blue: 0.227, alpha: 1)   // #E0A43A
        let ink = NSColor(srgbRed: 0.102, green: 0.071, blue: 0.020, alpha: 1)
        let foreground: NSColor = dark ? .white : NSColor(white: 0.1, alpha: 1)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let bounds = CGRect(x: 0, y: 0, width: Self.badgeSide, height: Self.badgeSide)
        let center = CGPoint(x: bounds.midX, y: bounds.midY)

        func disc(_ color: NSColor, radius: CGFloat = 3.4) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.frame = bounds
            shape.path = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                                  width: radius * 2, height: radius * 2), transform: nil)
            shape.fillColor = color.cgColor
            return shape
        }
        func ring(_ color: NSColor) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.frame = bounds
            shape.path = CGPath(ellipseIn: bounds.insetBy(dx: 1.3, dy: 1.3), transform: nil)
            shape.fillColor = nil
            shape.strokeColor = color.cgColor
            shape.lineWidth = 1.4
            shape.lineCap = .round
            shape.lineDashPattern = [10, 6]
            if !reduceMotion {
                let spin = CABasicAnimation(keyPath: "transform.rotation.z")
                spin.fromValue = 0
                spin.toValue = -2 * Double.pi
                spin.duration = 1
                spin.repeatCount = .infinity
                shape.add(spin, forKey: "spin")
            }
            return shape
        }
        // Glyph paths use the layer's native y-up coordinates.
        func glyph(_ path: CGPath, _ color: NSColor) -> CAShapeLayer {
            let shape = CAShapeLayer()
            shape.frame = bounds
            shape.path = path
            shape.fillColor = nil
            shape.strokeColor = color.cgColor
            shape.lineWidth = 1.1
            shape.lineCap = .round
            shape.lineJoin = .round
            return shape
        }

        switch state {
        case .idle:
            break
        case .recording:
            let dot = disc(.systemRed)
            if !reduceMotion {
                let pulse = CABasicAnimation(keyPath: "transform.scale")
                pulse.fromValue = 1
                pulse.toValue = 0.72
                pulse.duration = 0.5
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                dot.add(pulse, forKey: "pulse")
            }
            layer.addSublayer(dot)
        case .transcribing:
            layer.addSublayer(ring(foreground))
        case .refining:
            layer.addSublayer(ring(accent))
        case .success:
            layer.addSublayer(disc(accent, radius: 3.8))
            let check = CGMutablePath()
            check.move(to: CGPoint(x: 2.3, y: 3.9))
            check.addLine(to: CGPoint(x: 3.5, y: 2.7))
            check.addLine(to: CGPoint(x: 5.8, y: 5.1))
            layer.addSublayer(glyph(check, onAccent))
        case .failure:
            layer.addSublayer(disc(amber, radius: 3.8))
            let bang = CGMutablePath()
            bang.move(to: CGPoint(x: 4, y: 6.0))
            bang.addLine(to: CGPoint(x: 4, y: 3.6))
            bang.move(to: CGPoint(x: 4, y: 2.1))
            bang.addLine(to: CGPoint(x: 4, y: 2.0))
            layer.addSublayer(glyph(bang, ink))
        }
    }

    /// The button centres its image; place the badge over the mark's
    /// top-right in whichever orientation the button uses.
    private func positionBadge(in button: NSStatusBarButton) {
        let side = Self.imageSide
        let imageOrigin = CGPoint(x: (button.bounds.width - side) / 2, y: (button.bounds.height - side) / 2)
        let x = imageOrigin.x + Self.badgeCenter.x - Self.badgeSide / 2
        let yFromTop = imageOrigin.y + Self.badgeCenter.y - Self.badgeSide / 2
        let y = button.isFlipped ? yFromTop : button.bounds.height - yFromTop - Self.badgeSide
        badge.frame = CGRect(x: x, y: y, width: Self.badgeSide, height: Self.badgeSide)
    }
}

/// The badge is decoration: clicks fall through to the status button, and
/// an appearance change re-resolves its colours.
final class StatusBadgeView: NSView {
    var onAppearanceChange: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }
}

// MARK: - Menu header (status card + most recent dictation)

/// State behind the status card at the top of the menu. Published values
/// re-render the card; the AppDelegate re-fits the hosting view before the
/// menu opens (함정 40).
@MainActor
final class StatusMenuModel: ObservableObject {
    enum Phase: Equatable { case idle, recording, transcribing, refining }

    struct Recent: Equatable {
        let firstLine: String
        let characters: Int
        let appName: String?
        let createdAt: Date
        let text: String
    }

    @Published var phase: Phase = .idle
    @Published var recordingElapsed: Int = 0
    @Published var lastError: String?
    @Published var recent: Recent?
    let recordingLimit: Int

    var onStop: () -> Void = {}
    var onCancel: () -> Void = {}
    var onCopyRecent: () -> Void = {}

    init(recordingLimit: Int) {
        self.recordingLimit = recordingLimit
    }

    func setRecent(_ item: HistoryItem?) {
        guard let item else { recent = nil; return }
        let text = item.insertedText
        let firstLine = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        var appName: String?
        if let bundleID = item.targetBundleID,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            appName = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "")
        }
        recent = Recent(firstLine: firstLine, characters: text.count, appName: appName,
                        createdAt: item.createdAt, text: text)
    }
}

@MainActor
extension HotkeyMode {
    /// The key as a person would name it ("우측 ⌘", "⌃⌥Space"), for hints.
    var shortLabel: String {
        switch self {
        case .combination:
            return KeyboardShortcuts.getShortcut(for: .toggleDictation)?.description ?? "단축키"
        case .singleKeyRightCommand: return "우측 ⌘"
        case .singleKeyRightOption: return "우측 ⌥"
        case .singleKeyFn: return "fn"
        case .singleKeyCustom:
            if let code = HotkeyMode.customKeyCode { return HotkeyMode.keyDisplayName(for: code) }
            return "단축키"
        }
    }

    /// "탭하여" for a single key, "눌러" for a combination.
    var actionVerb: String { self == .combination ? "눌러" : "탭하여" }
}

struct StatusMenuHeaderView: View {
    @ObservedObject var model: StatusMenuModel

    var body: some View {
        let mode = HotkeyMode.current
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(red: 0.075, green: 0.106, blue: 0.180))
                    .frame(width: 30, height: 30)
                    .overlay(BrandGlyph(height: 14))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "hwhisper").font(.system(size: 13, weight: .bold))
                    statusLine(mode)
                }
            }

            if model.phase == .recording {
                HStack(spacing: 8) {
                    Button(action: model.onStop) {
                        Text(verbatim: "끝내기 · \(mode.shortLabel)").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.094, green: 0.451, blue: 0.376))
                    Button(action: model.onCancel) {
                        Text(verbatim: "취소").frame(width: 48)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.regular)
            } else if let error = model.lastError {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(Color(red: 0.36, green: 0.23, blue: 0.0))
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(red: 0.988, green: 0.937, blue: 0.839), in: RoundedRectangle(cornerRadius: 7))
            }

            if let recent = model.recent {
                Divider().padding(.top, 2)
                Text(verbatim: "최근 받아쓰기").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: recent.firstLine)
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: meta(recent))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Button(action: model.onCopyRecent) { Text(verbatim: "복사") }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(width: 300, alignment: .leading)
    }

    @ViewBuilder
    private func statusLine(_ mode: HotkeyMode) -> some View {
        switch model.phase {
        case .idle:
            Text(verbatim: "대기 중 · \(mode.shortLabel) \(mode.actionVerb) 받아쓰기")
                .font(.caption).foregroundStyle(.secondary)
        case .recording:
            HStack(spacing: 5) {
                Circle().fill(Color(nsColor: .systemRed)).frame(width: 7, height: 7)
                Text(verbatim: "듣는 중 \(clock(model.recordingElapsed)) / \(clock(model.recordingLimit))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color(nsColor: .systemRed))
            }
        case .transcribing:
            Text(verbatim: "받아쓰는 중…").font(.caption).foregroundStyle(.secondary)
        case .refining:
            Text(verbatim: "다듬는 중…").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func meta(_ recent: StatusMenuModel.Recent) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.unitsStyle = .short
        var parts = [formatter.localizedString(for: recent.createdAt, relativeTo: Date())]
        if let app = recent.appName { parts.append(app) }
        parts.append("\(recent.characters)자")
        return parts.joined(separator: " · ")
    }
}
