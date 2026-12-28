import SwiftUI

/// The arrangement is a local viewing preference. It never travels with a set or a snapshot.
enum SetupLayout: String, CaseIterable, Identifiable {
    static let preference = "keyframe.setup.layout"
    case board, runSheet, grid

    var id: String { rawValue }
    var title: String {
        switch self {
        case .board: "Board"
        case .runSheet: "Run sheet"
        case .grid: "Grid"
        }
    }
    #if os(macOS)
    var shortcut: KeyEquivalent {
        switch self {
        case .board: "1"
        case .runSheet: "2"
        case .grid: "3"
        }
    }
    #endif
    var symbol: String {
        switch self {
        case .board: "rectangle.split.2x1"
        case .runSheet: "list.number"
        case .grid: "square.grid.3x3"
        }
    }
}

struct SetupLayoutPicker: View {
    @Binding var selection: SetupLayout
    let colors: ThemeColors

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SetupLayout.allCases) { layout in
                tab(layout)
            }
        }
        .padding(3)
        .background(colors.windowBackground, in: .rect(cornerRadius: ThemeStyle.radius(8)))
        .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(8)).strokeBorder(colors.border, lineWidth: colors.borderWidth) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Set layout")
    }

    private func tab(_ layout: SetupLayout) -> some View {
        let selected = layout == selection
        let button = Button { selection = layout } label: {
            tabFace(layout, selected: selected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(layout.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("setup." + layout.rawValue)
        #if os(macOS)
        return button.keyboardShortcut(layout.shortcut, modifiers: .command)
            .help("Show \(layout.title) (⌘\(String(layout.shortcut.character)))")
        #else
        return button
        #endif
    }

    private func tabFace(_ layout: SetupLayout, selected: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: layout.symbol)
                .foregroundStyle(selected ? colors.accentInk : colors.secondaryText)
            Text(layout.title).lineLimit(1).minimumScaleFactor(0.8)
        }
        .panelFont(.subheadline.weight(.semibold))
        .foregroundStyle(selected ? colors.primaryText : colors.secondaryText)
        .padding(.horizontal, 9)
        #if os(iOS)
        .frame(maxWidth: .infinity, minHeight: 44)
        #else
        .frame(minHeight: 30)
        #endif
        .background(selected ? colors.controlBackground : .clear, in: .rect(cornerRadius: ThemeStyle.radius(5)))
        .contentShape(Rectangle())
    }
}

extension TEFonts {
    /// Studio's large hardware legends are narrower than its editor labels.
    /// Other type families retain their own shape.
    static func legend(_ size: CGFloat) -> Font {
        if ThemeStyle.current.type == .standard {
            return .system(size: size, weight: .bold).width(.condensed)
        }
        return display(size)
    }
}

/// The five keys follow the order of the mix. Extra layers get a count so they never disappear.
struct LayerStamp: View {
    let states: [Bool]
    let ink: Color
    var height: CGFloat = 17

    var body: some View {
        HStack(spacing: 4) {
            HStack(alignment: .top, spacing: height * 0.067) {
                ForEach(0..<5, id: \.self) { key in
                    let lit = key < states.count && states[key]
                    RoundedRectangle(cornerRadius: height * 0.035)
                        .fill(ink.opacity(lit ? 1 : 0.23))
                        .frame(width: height * 0.27, height: key.isMultiple(of: 2) ? height : height * 0.625)
                }
            }
            if states.count > 5 {
                Text("+\(states.count - 5)").font(TEFonts.mono(10, weight: .medium)).foregroundStyle(ink)
            }
        }.accessibilityHidden(true)
    }
}

struct PartPad: View {
    enum Size { case board, compact }
    let number: Int
    let title: String
    let detail: String?
    let states: [Bool]
    let selected: Bool
    let colors: ThemeColors
    var size: Size = .board
    var live = false
    var editable = false

    private var ink: Color { selected ? colors.padText : colors.primaryText }
    private var compact: Bool { size == .compact }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(String(format: "%02d", number)).font(TEFonts.mono(compact ? 10 : 12, weight: .medium))
                Spacer(minLength: 2)
                if editable {
                    Color.clear.frame(width: 22, height: 14)
                } else if live {
                    Image(systemName: "speaker.wave.2.fill").font(.caption.bold())
                } else if selected {
                    Image(systemName: "checkmark").font(.caption.bold())
                } else {
                    Circle().fill(ink.opacity(0.35)).frame(width: 7, height: 7)
                }
            }
            .foregroundStyle(selected ? ink : colors.secondaryText)
            Text(title)
                .font(TEFonts.legend(compact ? 19 : 29))
                .lineLimit(2).minimumScaleFactor(0.7).allowsTightening(true)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            HStack(spacing: 3) {
                LayerStamp(states: states, ink: ink, height: compact ? 12 : 18)
                Spacer(minLength: 0)
                if let detail {
                    Text(detail).font(TEFonts.mono(compact ? 10 : 11))
                        .foregroundStyle(selected ? ink : colors.secondaryText)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
            }
        }
        .foregroundStyle(ink)
        .padding(compact ? 9 : 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background {
            let face = RoundedRectangle(cornerRadius: ThemeStyle.radius(7), style: .continuous)
            face.fill(selected ? colors.selectedPad : colors.idlePad)
                .overlay { face.strokeBorder(selected ? colors.padOutline : colors.border, lineWidth: colors.borderWidth) }
                .shadow(color: colors.shadow, radius: 0, y: 3)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Part \(number), \(title)")
        .accessibilityValue([detail, states.isEmpty ? nil : "\(states.filter { $0 }.count) of \(states.count) on",
                             live ? "Playing" : nil].compactMap { $0 }.joined(separator: ", "))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PadPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: configuration.isPressed ? 2 : 0)
            .opacity(configuration.isPressed ? 0.82 : 1)
    }
}

/// A missing value is different from a muted layer, particularly for presets
/// that deliberately leave a player's channel levels untouched.
enum MixValue: Equatable {
    case unchanged, off, level(Double)

    var text: String {
        switch self {
        case .unchanged: "—"
        case .off: "Off"
        case .level(let amount): amount.formatted(.percent.precision(.fractionLength(0)))
        }
    }
    var spoken: String { self == .unchanged ? "Unchanged" : text }
}

struct MixCell: View {
    let value: MixValue
    let selected: Bool
    let colors: ThemeColors

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ThemeStyle.radius(5), style: .continuous)
        Text(value.text)
            .font(TEFonts.mono(14, weight: .semibold))
            .foregroundStyle(value == .off || value == .unchanged ? colors.secondaryText : colors.primaryText)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        shape.fill(colors.controlBackground)
                        if case let .level(level) = value {
                            Rectangle().fill(colors.accent.opacity(selected ? 0.3 : 0.14))
                                .frame(width: geometry.size.width * max(0, min(1, level)))
                        }
                    }
                }.clipShape(shape)
            }
            .overlay { shape.strokeBorder(selected ? colors.accentInk : colors.border, lineWidth: colors.borderWidth) }
            .contentShape(Rectangle())
            .accessibilityValue(value.spoken)
    }
}

/// A static glyph identifies the part's musical role. It never reads the audio engine.
struct LayerGlyph: Shape {
    let role: String

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let kind = role.lowercased()
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
        }
        switch kind {
        case "bass":
            path.move(to: point(0, 0.9))
            for i in 1...4 { path.addLine(to: point(CGFloat(i) / 4, i.isMultiple(of: 2) ? 0.9 : 0.1)) }
        case "pulse", "synth":
            path.move(to: point(0, 0.9))
            for i in 0..<4 {
                let y: CGFloat = i.isMultiple(of: 2) ? 0.1 : 0.9
                path.addLine(to: point(CGFloat(i) / 4, y))
                path.addLine(to: point(CGFloat(i + 1) / 4, y))
            }
            path.addLine(to: point(1, 0.1))
        default:
            for i in 0...40 {
                let t = CGFloat(i) / 40
                let swell = ["steel", "strings", "guitar"].contains(kind)
                let p = point(t, swell ? 0.75 - t * 0.5 - 0.21 * sin(6 * .pi * t) : 0.5 - 0.4 * sin(2 * .pi * t))
                if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
            }
            if kind == "pad" {
                path.move(to: point(0, 0.5))
                path.addCurve(to: point(1, 0.5), control1: point(0.35, 1.75), control2: point(0.65, -0.75))
            }
        }
        return path
    }
}
