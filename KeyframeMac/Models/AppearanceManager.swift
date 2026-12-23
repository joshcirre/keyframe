import AppKit
import SwiftUI

/// Use the same saved appearance for SwiftUI, native menus and plugin windows.
/// The Mac has always stored a two-way preference with light as its default.
final class ThemeProvider: ObservableObject {
    static let shared = ThemeProvider()
    private static let key = "keyframe.isDarkMode"
    private let defaults: UserDefaults
    private let apply: (Bool) -> Void

    @Published var isDarkMode: Bool {
        didSet {
            defaults.set(isDarkMode, forKey: Self.key)
            apply(isDarkMode)
        }
    }

    init(defaults: UserDefaults = .standard, apply: @escaping (Bool) -> Void = { dark in
        NSApp?.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }) {
        self.defaults = defaults
        self.apply = apply
        isDarkMode = defaults.bool(forKey: Self.key)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.apply(self.isDarkMode)
        }
    }

    var colors: ThemeColors { ThemeColors(isDarkMode: isDarkMode) }
}
