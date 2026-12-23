import Foundation
import Observation

/// These preferences belong to this installation. Opening a show, learning
/// a controller and receiving a setlist never write them. The Mac keeps its
/// existing light/dark setting and shares the same named themes.
@Observable
final class ThemeLibrary {
    enum Mode: String, CaseIterable {
        case automatic = "Auto", light = "Light", dark = "Dark"
    }

    static let shared: ThemeLibrary = {
        #if os(iOS) && DEBUG && targetEnvironment(simulator)
        if Walkthrough.enabled {
            return ThemeLibrary(defaults: UserDefaults(suiteName: Walkthrough.preferencesDomain)!)
        }
        #endif
        return ThemeLibrary(defaults: .standard)
    }()

    private static let themeKey = "keyframe.theme"
    private static let modeKey = "keyframe.displayMode"
    private let defaults: UserDefaults
    private(set) var current: ResolvedTheme
    var mode: Mode {
        didSet {
            if oldValue != mode { defaults.set(mode.rawValue, forKey: Self.modeKey) }
        }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let storedID = defaults.string(forKey: Self.themeKey)
        let storedMode = defaults.string(forKey: Self.modeKey)
        mode = storedMode.flatMap(Mode.init(rawValue:)) ?? .automatic
        current = Self.themes.first { $0.source.id == storedID } ?? Self.themes[0]
    }

    /// Resolve both modes once. Reading a meter never performs gamut mapping.
    static let themes = InstrumentTheme.factory.map(ResolvedTheme.init)
    var stage: ThemeColors { current.colors(dark: mode != .light) }
    var setup: ThemeColors { current.colors(dark: mode == .dark) }
    var selected: InstrumentTheme { current.source }

    /// No view identity change. The open channel, scroll position, fader
    /// values and the selected song stay in place.
    func select(_ id: String) {
        guard id != selected.id, let choice = Self.themes.first(where: { $0.source.id == id }) else { return }
        current = choice
        defaults.set(id, forKey: Self.themeKey)
    }
}
