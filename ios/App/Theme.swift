import SwiftUI

/// The Android app's colors (build 110 design): white canvas, warm grey cards, orange actions.
enum Palette {
    static let background = Color.white
    static let card = Color(hex: 0xF6F3F0)
    static let surface = Color.white
    static let ink = Color(hex: 0x1C1917)
    static let muted = Color(hex: 0x6B625C)
    static let primary = Color(hex: 0xEA580C)
    static let accent = Color(hex: 0xC2410C)
    static let pale = Color(hex: 0xFFEDE2)
    static let onPale = Color(hex: 0x9A3412)
    static let buffered = Color(hex: 0xFDD5BA)
    static let border = Color(hex: 0xE7DFD8)
    static let disabledBackground = Color(hex: 0xEDE8E4)
    static let disabledText = Color(hex: 0xADA39C)
    /// Older names still used by some screens.
    static let secondary = pale
    static let input = Color.white
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// Rounded pill buttons: orange (primary), pale orange, or white.
struct PillButtonStyle: ButtonStyle {
    enum Kind { case primary, pale, white }
    var kind: Kind = .pale
    init(primary: Bool = false) { kind = primary ? .primary : .pale }
    init(_ kind: Kind) { self.kind = kind }
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let foreground: Color = !isEnabled ? Palette.disabledText : kind == .primary ? .white : kind == .pale ? Palette.onPale : Palette.ink
        let background: Color = !isEnabled ? Palette.disabledBackground : kind == .primary ? Palette.primary : kind == .pale ? Palette.pale : .white
        return configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundColor(foreground)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(Capsule().fill(background))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

struct Card<Content: View>: View {
    var background: Color = Palette.card
    let content: Content
    init(background: Color = Palette.card, @ViewBuilder _ content: () -> Content) { self.background = background; self.content = content() }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) { content }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 28).fill(background))
    }
}

/// The app mark: a ring around a small sound wave.
struct MarkView: View {
    var size: CGFloat
    private let heights: [CGFloat] = [0.20, 0.34, 0.50, 0.30, 0.18]
    var body: some View {
        ZStack {
            Circle().stroke(Palette.primary, lineWidth: size * 0.04)
            HStack(spacing: size * 0.06) {
                ForEach(0..<5, id: \.self) { index in
                    Capsule().fill(Palette.primary).frame(width: size * 0.065, height: size * heights[index])
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

func clock(_ seconds: TimeInterval) -> String {
    let total = Int(max(0, seconds))
    return String(format: "%d:%02d", total / 60, total % 60)
}
