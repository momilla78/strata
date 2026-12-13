import AppKit
import SwiftUI

/// Light, dark, or whatever macOS uses. Stored in the app's defaults.
enum Appearance: String, CaseIterable {
    case system, light, dark

    static let storageKey = "appearance"

    var title: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }

    /// Set on the whole app, menu bar window included. `preferredColorScheme(nil)` does not
    /// go back to the system look once a scheme was forced, `NSApp.appearance = nil` does.
    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// The app's surfaces: warm graphite in the dark instead of plain black, a soft light grey
/// in the light (white was too bright), cards a step lighter than the background.
enum Theme {
    static let canvas = dynamic(light: (0.860, 0.858, 0.852), dark: (0.140, 0.135, 0.130))
    static let card = dynamic(light: (0.925, 0.923, 0.918), dark: (0.195, 0.190, 0.183))
    static let column = dynamic(light: (0.815, 0.812, 0.805), dark: (0.165, 0.160, 0.154))
    static let hairline = Color.primary.opacity(0.08)

    private static func dynamic(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }
}

/// Cmd+, : the look of the app.
struct SettingsView: View {
    @AppStorage(Appearance.storageKey) private var appearance = Appearance.system.rawValue

    var body: some View {
        Form {
            Picker("Appearance", selection: $appearance) {
                ForEach(Appearance.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
            }
            .pickerStyle(.segmented)
            Text("System follows the macOS setting.").font(.callout).foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .onChange(of: appearance) { _, value in (Appearance(rawValue: value) ?? .system).apply() }
    }
}
