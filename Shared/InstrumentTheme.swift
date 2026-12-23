import SwiftUI

/// Visual preferences travel independently of sessions, plugins and audio settings.
/// The identifiers are stable even when a label changes.
struct InstrumentTheme: Identifiable, Equatable, Sendable {
    enum Panel: String, CaseIterable, Sendable {
        case graphite = "Graphite", sand = "Sand", marine = "Marine", ash = "Ash"
        case plum = "Plum", moss = "Moss", silver = "Silver", carbon = "Carbon"

        fileprivate var tint: (chroma: Double, hue: Double) {
            switch self {
            case .graphite: (0.006, 240)
            case .sand: (0.023, 74)
            case .marine: (0.036, 253)
            case .ash: (0.013, 207)
            case .plum: (0.035, 318)
            case .moss: (0.025, 136)
            case .silver: (0.011, 265)
            case .carbon: (0, 0)
            }
        }
    }
    enum Edges: String, CaseIterable, Sendable {
        case square = "Square", trim = "Trim", soft = "Soft"

        func radius(_ standard: CGFloat) -> CGFloat {
            switch self {
            case .square: min(standard, 2)
            case .trim: min(standard, max(2, (standard * 0.5).rounded()))
            case .soft: standard
            }
        }
    }
    enum TypeStyle: String, CaseIterable, Sendable {
        case standard = "Standard", condensed = "Condensed", mono = "Mono"

        func apply(_ font: Font) -> Font {
            switch self {
            case .standard: font
            case .condensed: font.width(.condensed)
            case .mono: font.monospaced()
            }
        }
    }
    enum Fader: String, CaseIterable, Sendable {
        case stripe = "Stripe", ridges = "Ridges", pointer = "Pointer"
    }
    enum Meter: String, CaseIterable, Sendable {
        case segments = "Segments", blocks = "Blocks", continuous = "Bar"
    }

    var id: String
    var name: String
    var panel: Panel
    var accent: ThemeColor
    var edges: Edges = .soft
    var type: TypeStyle = .standard
    var fader: Fader = .stripe
    var meter: Meter = .segments
    var strongLines = false
    // Optional overrides inherit from the related role until explicitly set.
    var selectedPad: ThemeColor?
    var faderCap: ThemeColor?
    var faderFill: ThemeColor?
    var audioInput: ThemeColor?
    var level: ThemeColor?
    var signal: ThemeColor?
    var caution: ThemeColor?
    var alarm: ThemeColor?
    var zones: [ThemeColor] = []

    static let studio = Self(id: "studio", name: "Studio", panel: .graphite,
                             accent: .init(red: 1, green: 0.504, blue: 0.185))
    static let factory: [Self] = [
        .studio,
        Self(id: "tape", name: "Tape", panel: .sand, accent: .init(0.755, 0.186, 50),
             edges: .square, type: .condensed, fader: .ridges, meter: .blocks,
             strongLines: true, selectedPad: .init(0.836, 0.145, 84), level: .init(0.79, 0.139, 159)),
        Self(id: "cobalt", name: "Cobalt", panel: .marine, accent: .init(0.711, 0.159, 248),
             edges: .trim, fader: .pointer, meter: .continuous, audioInput: .init(0.801, 0.127, 174),
             level: .init(0.814, 0.122, 213)),
        Self(id: "terminal", name: "Terminal", panel: .carbon, accent: .init(0.871, 0.204, 143),
             edges: .square, type: .mono, fader: .stripe, meter: .blocks, strongLines: true,
             faderCap: .init(0.877, 0.147, 143), level: .init(0.894, 0.209, 137)),
        Self(id: "orchid", name: "Orchid", panel: .plum, accent: .init(0.794, 0.147, 336),
             edges: .soft, type: .standard, fader: .ridges, meter: .continuous,
             audioInput: .init(0.793, 0.12, 216), level: .init(0.798, 0.141, 304)),
        Self(id: "field", name: "Field", panel: .moss, accent: .init(0.857, 0.176, 97),
             edges: .trim, type: .condensed, fader: .pointer, meter: .blocks,
             level: .init(0.829, 0.141, 125)),
        Self(id: "ice", name: "Ice", panel: .ash, accent: .init(0.821, 0.146, 183),
             edges: .trim, type: .mono, fader: .ridges, meter: .segments,
             audioInput: .init(0.766, 0.153, 292), level: .init(0.80, 0.149, 185)),
        Self(id: "mono", name: "Mono", panel: .silver, accent: .init(0.891, 0.007, 259),
             edges: .square, type: .condensed, fader: .stripe, meter: .continuous, strongLines: true,
             selectedPad: .init(0.86, 0.018, 269), level: .init(0.883, 0.021, 258))
    ]
}

/// Palette assembly is done once per theme change. The stage, editors and the
/// Mac all draw from these roles. No color math runs on the audio thread.
struct ThemeColors {
    let isDarkMode: Bool
    let windowBackground, sectionBackground, controlBackground, field, disabledFill: Color
    let primaryText, secondaryText, detailText, border: Color
    let rowHighlight, destructiveFill: Color
    let accent, accentText, accentInk, input, success, warning, error: Color
    let selectedPad, padText, idlePad, padOutline: Color
    let alarm, alarmText, toggle, rail, cap, capLine, shadow, level, meterOff: Color
    let railFill, inputFill, signalFill, lockedFill: Color
    let keyLight, keyDark: Color
    let zoneColors: [Color]
    let borderWidth: CGFloat
    var scheme: ColorScheme { isDarkMode ? .dark : .light }

    init(theme: InstrumentTheme, dark: Bool) {
        isDarkMode = dark
        let tint = theme.panel.tint
        func neutral(_ l: Double, _ strength: Double = 1) -> ThemeColor {
            .init(l, tint.chroma * strength, tint.hue)
        }
        // Retain the original paper, ABS caps and graphite for existing shows.
        let classic = theme.panel == .graphite
        let light = classic ? ThemeColor(red: 0.975, green: 0.966, blue: 0.943) : neutral(0.973, 0.36)
        let darkInk = classic ? ThemeColor(red: 0.105, green: 0.109, blue: 0.112) : neutral(0.195, 0.46)
        let paper = classic ? ThemeColor(red: 0.947, green: 0.941, blue: 0.918) : neutral(0.951, 0.7)
        let night = classic ? ThemeColor(red: 0.073, green: 0.077, blue: 0.081) : neutral(theme.panel == .carbon ? 0.125 : 0.186)
        let raised = classic ? ThemeColor(red: 0.997, green: 0.994, blue: 0.981) : neutral(0.991, 0.3)
        let panel = classic ? ThemeColor(red: 0.124, green: 0.130, blue: 0.136) : neutral(0.242)
        let key = classic ? ThemeColor(red: 0.167, green: 0.176, blue: 0.184) : neutral(0.303, 1.12)
        let disabled = classic ? ThemeColor(red: 0.865, green: 0.856, blue: 0.835) : neutral(0.897, 0.68)
        let subtle = classic ? ThemeColor(red: 0.36, green: 0.37, blue: 0.38) : neutral(0.47)
        let muted = classic ? ThemeColor(red: 0.73, green: 0.75, blue: 0.765) : neutral(0.802, 0.6)
        let front = dark ? light : darkInk
        let secondary = dark ? muted : subtle
        let selected = theme.selectedPad ?? theme.accent
        let audio = theme.audioInput ?? (dark ? .init(red: 0.50, green: 0.77, blue: 1) : .init(red: 0.075, green: 0.33, blue: 0.65))
        let ok = theme.signal ?? (dark ? .init(red: 0.405, green: 0.88, blue: 0.622) : .init(red: 0.135, green: 0.46, blue: 0.295))
        let warningLight = ThemeColor(red: 0.625, green: 0.231, blue: 0.011)
        let attention = theme.caution ?? (dark ? .init(red: 1, green: 0.78, blue: 0.26) : warningLight)
        let stop = theme.alarm ?? .init(red: 0.75, green: 0.137, blue: 0.125)
        let failure = theme.alarm ?? (dark ? .init(red: 1, green: 0.48, blue: 0.419) : stop)
        let active = theme.accent
        let surface = dark ? panel : raised
        let highlighted = surface.tinted(with: active, amount: 0.15)
        let destructive = surface.tinted(with: failure, amount: 0.08)
        rowHighlight = highlighted.color
        destructiveFill = destructive.color
        // Keep ink readable on both ordinary keys and tinted rows.
        let weak = [highlighted, destructive].reduce(dark ? key : paper) { result, next in
            let brighter = next.luminance > result.luminance
            return brighter == dark ? next : result
        }
        let caption = secondary.readable(on: dark ? weak : disabled, ratio: 4.52)
        let accentLabel = !dark && active == InstrumentTheme.studio.accent ? warningLight : active
        let thumb = (theme.faderCap ?? front).readable(on: weak, ratio: 3.2)
        windowBackground = (dark ? night : paper).color
        controlBackground = (dark ? key : raised).color
        sectionBackground = surface.color
        field = (dark ? key : paper).color
        primaryText = front.color
        secondaryText = caption.color
        detailText = (dark ? caption : (classic ? .init(red: 0.28, green: 0.29, blue: 0.30) : neutral(0.405))).color
        disabledFill = (dark ? key : disabled).color
        border = front.color.opacity(theme.strongLines ? 0.32 : (dark ? 0.125 : 0.13))
        borderWidth = theme.strongLines ? 1.5 : 1
        accent = active.color
        accentText = active.label(dark: darkInk, light: light).color
        accentInk = accentLabel.readable(on: weak).color
        input = audio.readable(on: weak).color
        success = ok.readable(on: weak).color
        warning = attention.readable(on: weak).color
        error = failure.readable(on: weak).color
        selectedPad = selected.color
        padText = selected.label(dark: darkInk, light: light).color
        idlePad = controlBackground
        padOutline = selected.contrast(with: weak) < 3 ? primaryText : border
        alarm = stop.color
        alarmText = stop.label(dark: darkInk, light: light).color
        toggle = ok.readable(on: .init(1, 0, 0), ratio: 3.1).color
        // The rail stays dark in daylight. Its fill needs the opposite
        // contrast treatment to a label printed on the faceplate.
        let track = dark ? night : darkInk
        rail = track.color
        railFill = (theme.faderFill ?? active).readable(on: track).color
        inputFill = audio.readable(on: track).color
        signalFill = ok.readable(on: track).color
        lockedFill = muted.readable(on: track).color
        cap = thumb.color
        capLine = thumb.label(dark: darkInk, light: light).color
        shadow = darkInk.color.opacity(0.32)
        level = (theme.level ?? ok).readable(on: weak, ratio: 3.3).color
        meterOff = border
        keyLight = light.color
        keyDark = darkInk.color
        zoneColors = theme.zones.isEmpty
            ? [accent, ThemeColor(0.747, 0.14, 179).color, ThemeColor(0.688, 0.173, 298).color,
               input, ThemeColor(0.737, 0.18, 355).color, ThemeColor(0.764, 0.182, 136).color]
            : theme.zones.map(\.color)
    }

    init(isDarkMode: Bool) {
        self = ThemeLibrary.shared.current.colors(dark: isDarkMode)
    }

    static var stage: Self { ThemeLibrary.shared.stage }
    static var setup: Self { ThemeLibrary.shared.setup }
}

struct ResolvedTheme {
    let source: InstrumentTheme
    let light: ThemeColors
    let dark: ThemeColors
    #if os(iOS)
    let editor: EditorPalette
    #endif

    init(_ theme: InstrumentTheme) {
        source = theme
        light = ThemeColors(theme: theme, dark: false)
        dark = ThemeColors(theme: theme, dark: true)
        #if os(iOS)
        editor = EditorPalette(light: light, dark: dark)
        #endif
    }

    func colors(dark isDark: Bool) -> ThemeColors { isDark ? dark : light }
}
