import SwiftUI
import ZweiDomain

/// Claude-inspired warm neutral palette for Zwei across light and dark appearances.
enum ZweiTheme {
    static let canvas = Color.adaptive(
        light: (0.980, 0.976, 0.961),  // #FAF9F5
        dark: (0.106, 0.102, 0.090)  // #1B1A17
    )
    static let sidebar = Color.adaptive(
        light: (0.953, 0.945, 0.918),  // #F3F1EA
        dark: (0.086, 0.082, 0.071)  // #161512
    )
    static let surface = Color.adaptive(
        light: (1.000, 1.000, 1.000),  // #FFFFFF
        dark: (0.141, 0.137, 0.122)  // #24231F
    )
    static let userBubble = Color.adaptive(
        light: (0.941, 0.929, 0.894),  // #F0EDE4
        dark: (0.169, 0.161, 0.141)  // #2B2924
    )
    static let border = Color.adaptive(
        light: (0.902, 0.886, 0.847),  // #E6E2D8
        dark: (0.200, 0.188, 0.165)  // #33302A
    )
    static let borderStrong = Color.adaptive(
        light: (0.843, 0.824, 0.776),  // #D7D2C6
        dark: (0.263, 0.247, 0.216)  // #433F37
    )
    static let accent = Color.adaptive(
        light: (0.851, 0.467, 0.341),  // #D97757
        dark: (0.878, 0.510, 0.380)  // #E08261
    )
    static let p2 = Color.adaptive(
        light: (0.706, 0.325, 0.035),  // #B45309
        dark: (0.961, 0.620, 0.043)  // #F59E0B
    )
    static let green = Color.adaptive(
        light: (0.180, 0.490, 0.322),  // #2E7D52
        dark: (0.290, 0.871, 0.502)  // #4ADE80
    )
    static let brainLite = Color.adaptive(
        light: (0.180, 0.569, 0.369),  // #2E915E
        dark: (0.290, 0.871, 0.502)  // #4ADE80
    )
    static let brainHydrogen = Color.adaptive(
        light: (0.216, 0.451, 0.831),  // #3773D4
        dark: (0.376, 0.647, 0.980)  // #60A5FA
    )
    static let brainNeon = Color.adaptive(
        light: (0.545, 0.310, 0.851),  // #8B4FD9
        dark: (0.714, 0.525, 0.988)  // #B686FC
    )
    static let brainPrivate = Color.adaptive(
        light: (0.420, 0.396, 0.357),  // #6B655B
        dark: (0.659, 0.635, 0.620)  // #A8A29E
    )

    static func brainColor(_ brain: Brain) -> Color {
        switch brain {
        case .lite: brainLite
        case .hydrogen: brainHydrogen
        case .neon: brainNeon
        case .private: brainPrivate
        }
    }
    static let readingMaxWidth: CGFloat = 720
    static let settingsMaxWidth: CGFloat = 580
}

private extension Color {
    static func adaptive(light: (Double, Double, Double), dark: (Double, Double, Double)) -> Color {
        #if os(macOS)
            Color(
                nsColor: NSColor(name: nil) { appearance in
                    let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                    let c = isDark ? dark : light
                    return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
                })
        #else
            Color(
                uiColor: UIColor { traits in
                    let c = traits.userInterfaceStyle == .dark ? dark : light
                    return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
                })
        #endif
    }
}
