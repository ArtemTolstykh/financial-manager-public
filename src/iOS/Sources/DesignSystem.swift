import SwiftUI

enum FinanceAppearance: String, CaseIterable {
    case system, light, dark

    var title: String {
        switch self {
        case .system: "Системная"
        case .light: "Светлая"
        case .dark: "Тёмная"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}

enum FinanceLayout {
    static let pageInset: CGFloat = 20
    static let blockSpacing: CGFloat = 20
    static let itemSpacing: CGFloat = 12
    static let cardInset: CGFloat = 16
    static let cardRadius: CGFloat = 20
    static let minimumTap: CGFloat = 44
}

struct FinanceColors {
    let background: Color
    let surface: Color
    let text: Color
    let secondary: Color
    let border: Color
    let accent: Color
    let accentSurface: Color
    let success: Color
    let error: Color
    let warning: Color
    let hero = Color(rgb: 0x185540)
    let onHero = Color(rgb: 0xFFFFFF)
    let heroSecondary = Color(rgb: 0xCCEBDB)

    init(_ scheme: ColorScheme) {
        let dark = scheme == .dark
        background = Color(rgb: dark ? 0x141917 : 0xF4F6F5)
        surface = Color(rgb: dark ? 0x222B26 : 0xFFFFFF)
        text = Color(rgb: dark ? 0xF1F4F2 : 0x172620)
        secondary = Color(rgb: dark ? 0xBCCAC2 : 0x53675C)
        border = Color(rgb: dark ? 0x39463F : 0xDCE5DF)
        accent = Color(rgb: dark ? 0x96E3BB : 0x216B54)
        accentSurface = Color(rgb: dark ? 0x294638 : 0xDFEEE6)
        success = Color(rgb: dark ? 0x96E3BB : 0x19734C)
        error = Color(rgb: dark ? 0xFFB4AB : 0xA72E23)
        warning = Color(rgb: dark ? 0xFFD49D : 0x80530D)
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(
            red: Double((rgb >> 16) & 255) / 255,
            green: Double((rgb >> 8) & 255) / 255,
            blue: Double(rgb & 255) / 255
        )
    }
}

struct FinanceCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @ViewBuilder let content: Content

    var body: some View {
        let colors = FinanceColors(scheme)
        let shape = RoundedRectangle(cornerRadius: FinanceLayout.cardRadius)
        content
            .padding(FinanceLayout.cardInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.surface, in: shape)
            .overlay { shape.strokeBorder(colors.border, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct FinanceMessage: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    let icon: String
    let detail: String
    var isError = false

    var body: some View {
        let colors = FinanceColors(scheme)
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(isError ? colors.error : colors.accent)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(colors.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
