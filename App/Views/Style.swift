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
