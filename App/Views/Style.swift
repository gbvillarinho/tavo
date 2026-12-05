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
    static let height: CGFloat = 28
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
