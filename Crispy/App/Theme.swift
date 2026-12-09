import SwiftUI

enum Theme {
    static let accent = Color(red: 1.0, green: 0.48, blue: 0.1)
    static let accentSoft = Color(red: 1.0, green: 0.48, blue: 0.1).opacity(0.18)
    static let background = Color(red: 0.03, green: 0.03, blue: 0.035)
    static let card = Color.white.opacity(0.06)
    static let hairline = Color.white.opacity(0.1)
    static let secondaryText = Color.white.opacity(0.6)

    static func number(_ size: CGFloat) -> Font { .system(size: size, weight: .heavy, design: .rounded) }
    static func caps(_ size: CGFloat = 11) -> Font { .system(size: size, weight: .bold, design: .rounded) }
}

extension View {
    /// Liquid Glass capsule.
    func glassCapsule(interactive: Bool = true) -> some View {
        glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
    }

    func glassCircle() -> some View {
        glassEffect(.regular.interactive(), in: Circle())
    }

    func glassCard(_ radius: CGFloat = 24) -> some View {
        glassEffect(.regular, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

/// Small spaced caps label.
struct CapsLabel: View {
    let text: String
    var color: Color = Theme.secondaryText

    init(_ text: String, color: Color = Theme.secondaryText) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text.uppercased())
            .font(Theme.caps())
            .tracking(1.2)
            .foregroundStyle(color)
    }
}

struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .glassCapsule(interactive: false)
            .padding(.horizontal, 24)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}
