import AppKit
import SwiftUI

// Temporary native styling shared by the request screen until the owner's designs arrive.

extension Color {
    /// A 1 px line between rows and panes that recedes instead of sitting on top: 5% white in Dark Mode,
    /// 8% black in Light Mode, and the system separator when Increase Contrast is on.
    static let hairline = Color(nsColor: NSColor(name: "TavoHairline") { appearance in
        if NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast { return .separatorColor }
        return appearance.isDark ? NSColor(white: 1, alpha: 0.05) : NSColor(white: 0, alpha: 0.08)
    })

    /// A quiet, distinct color per HTTP method. It only supplements the method name, never replaces it.
    static func method(_ method: String) -> Color {
        let pair: (light: UInt32, dark: UInt32)? = switch method.uppercased() {
        case "GET": (0x2E7D4F, 0x6CC28F)
        case "POST": (0x9A5800, 0xE0A458)
        case "PUT": (0x2B62B8, 0x82A9E6)
        case "PATCH": (0x7A4FB0, 0xB59CE0)
        case "DELETE": (0xB3362F, 0xE8857E)
        default: nil
        }
        guard let pair else { return .secondary }
        return Color(nsColor: NSColor(name: nil) { $0.isDark ? NSColor(hex: pair.dark) : NSColor(hex: pair.light) })
    }
}

/// The method name in its color, monospaced so names line up in lists.
struct MethodLabel: View {
    let method: String
    var font: Font = .caption.monospaced().weight(.semibold)

    var body: some View {
        Text(method.isEmpty ? "—" : method)
            .font(font)
            .foregroundStyle(Color.method(method))
            .lineLimit(1)
    }
}

/// Measurements of the request bar (method, URL, Send) and the section below it (tabs and rows).
enum RequestBar {
    /// The detail column's one horizontal margin: the window tabs, the URL bar, the section tabs, the rows,
    /// the code surfaces and the response all start this far from its edge, on the same vertical line.
    static let margin: CGFloat = 16
    static let height: CGFloat = 36
    /// The window's tab bar and the bars that title a pane (Response).
    static let barHeight: CGFloat = 36
    /// Shared by the URL field and the Send/Cancel button, so they read as a pair.
    static let cornerRadius: CGFloat = 6
    /// The area uses two sizes only: this one for secondary text (column titles, counts, hints, notes)
    /// and the body size (13 pt) for everything else.
    static let secondaryFont = Font.subheadline
}

/// Send (prominent: the only filled accent color in the request area) and Cancel (neutral), at the URL
/// field's height and corner radius. Both have the same minimum width, so the URL field doesn't move
/// when a request starts.
struct RequestBarButtonStyle: ButtonStyle {
    var prominent: Bool

    func makeBody(configuration: Configuration) -> some View {
        StyledButton(configuration: configuration, prominent: prominent)
    }

    private struct StyledButton: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.body.weight(.medium))
                .foregroundStyle(prominent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(minWidth: 88, minHeight: RequestBar.height)
                .background(fill, in: .rect(cornerRadius: RequestBar.cornerRadius))
                .overlay {
                    if !prominent {
                        RoundedRectangle(cornerRadius: RequestBar.cornerRadius)
                            .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
                    }
                }
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(.rect(cornerRadius: RequestBar.cornerRadius))
        }

        private var fill: AnyShapeStyle {
            if prominent {
                // Pressing darkens the accent instead of fading it, so the label keeps its contrast.
                return AnyShapeStyle(Color.accentColor.mix(with: .black, by: configuration.isPressed ? 0.2 : 0))
            }
            return AnyShapeStyle(Color.primary.opacity(configuration.isPressed ? 0.14 : 0.07))
        }
    }
}

/// One tab of a `SectionTabBar`.
struct SectionTabItem<Tab: Hashable>: Identifiable {
    let tab: Tab
    let title: String
    var count = 0
    var id: Tab { tab }
}

/// Text tabs on a hairline, the selected one underlined in the text color, for the request's sections
/// (Params, Headers, Body) and the response's (Body, Headers, Timeline): one pattern for both panes, in
/// neutral tones, so the accent fill stays Send's alone. Controls for the selected section sit at the end.
struct SectionTabBar<Tab: Hashable, Trailing: View>: View {
    let label: String
    let items: [SectionTabItem<Tab>]
    @Binding var selection: Tab
    @ViewBuilder var trailing: Trailing

    static var height: CGFloat { 30 }

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 20 - 2 * SectionTab.focusInset) {
                ForEach(items) { item in
                    SectionTab(title: item.title, count: item.count, isSelected: selection == item.tab) { selection = item.tab }
                }
            }
            // The tabs' room for the focus ring, taken back so the first title starts at the margin.
            .padding(.leading, -SectionTab.focusInset)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
            Spacer(minLength: 12)
            HStack(spacing: 8) { trailing }
                .controlSize(.small)
        }
        .frame(height: Self.height)
        .background(alignment: .bottom) { Hairline() }
    }
}

extension SectionTabBar where Trailing == EmptyView {
    init(label: String, items: [SectionTabItem<Tab>], selection: Binding<Tab>) {
        self.init(label: label, items: items, selection: selection) { EmptyView() }
    }
}

struct SectionTab: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let select: () -> Void
    @State private var isHovered = false

    /// Room around the title so the keyboard focus ring doesn't touch it.
    static let focusInset: CGFloat = 4

    var body: some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(title)
                    .foregroundStyle(isSelected || isHovered ? .primary : .secondary)
                if count > 0 {
                    Text(count, format: .number)
                        .font(RequestBar.secondaryFont)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            // The underline sits on the bar's hairline, whatever the height of the controls beside the tabs.
            .frame(maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Rectangle().fill(.primary).frame(height: 2)
                }
            }
            // Outside the underline, which stays as wide as the title.
            .padding(.horizontal, Self.focusInset)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(count > 0 ? "\(count) \(count == 1 ? "item" : "items")" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A neutral segmented control: the selected option is raised in a lighter tone instead of filled with the
/// accent, which stays Send's alone. Used for view options such as the response body's Pretty and Raw.
struct QuietPicker<Value: Hashable>: View {
    let label: String
    let options: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let isSelected = selection == option.value
                Button(option.title) { selection = option.value }
                    .buttonStyle(QuietButtonStyle(isOn: isSelected, inset: true))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.05), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
    }
}

/// A small text button in a neutral container, lighter while on or pressed. Shares the height of `QuietPicker`.
struct QuietButtonStyle: ButtonStyle {
    var isOn = false
    /// Inside a `QuietPicker`, whose container adds the outer 2 pt.
    var inset = false

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, isOn: isOn, inset: inset)
    }

    private struct StyledLabel: View {
        let configuration: ButtonStyleConfiguration
        let isOn: Bool
        let inset: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .font(RequestBar.secondaryFont)
                .foregroundStyle(isOn || isHovered ? .primary : .secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: inset ? 20 : 24)
                .background(fill, in: .rect(cornerRadius: inset ? 4 : 6))
                .opacity(isEnabled ? 1 : 0.45)
                .contentShape(.rect(cornerRadius: inset ? 4 : 6))
                .onHover { isHovered = $0 }
        }

        private var fill: Color {
            if configuration.isPressed { return .primary.opacity(0.18) }
            if isOn { return .primary.opacity(0.14) }
            return inset ? .clear : .primary.opacity(isHovered ? 0.09 : 0.05)
        }
    }
}

/// A short vertical rule between items of a metadata line, such as the response's status bar.
struct InlineSeparator: View {
    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1, height: 12)
            .accessibilityHidden(true)
    }
}

/// An icon button in a quiet rounded container that brightens on hover, such as the tab bar's New Tab.
struct ContainedIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration)
    }

    private struct StyledLabel: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovered = false

        var body: some View {
            configuration.label
                .labelStyle(.iconOnly)
                .font(.callout.weight(.medium))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .frame(width: 24, height: 24)
                .background(Color.primary.opacity(configuration.isPressed ? 0.16 : isHovered ? 0.10 : 0.05), in: .rect(cornerRadius: 6))
                .contentShape(.rect(cornerRadius: 6))
                .onHover { isHovered = $0 }
        }
    }
}

/// A 1 px (not 1 pt) horizontal or vertical line in the hairline color.
struct Hairline: View {
    var axis: Axis = .horizontal
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let pixel = 1 / displayScale
        Rectangle()
            .fill(Color.hairline)
            .frame(width: axis == .vertical ? pixel : nil, height: axis == .horizontal ? pixel : nil)
            .accessibilityHidden(true)
    }
}

private extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
