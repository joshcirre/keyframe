import SwiftUI

/// Metrics affect the paint, never the travel, button frames or hit regions.
enum ThemeStyle {
    static var current: InstrumentTheme { ThemeLibrary.shared.current.source }

    static func radius(_ standard: CGFloat) -> CGFloat {
        current.edges.radius(standard)
    }
}

enum TEFonts {
    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        // Keep measured values, channel numbers and tempos stable while they change.
        .system(size: size, weight: weight, design: .monospaced)
    }

    static func display(_ size: CGFloat, weight: Font.Weight = .bold) -> Font {
        ThemeStyle.current.type.apply(.system(size: size, weight: weight))
    }
}

extension View {
    /// Preserve the native text style and Dynamic Type curve of each label.
    func panelFont(_ base: Font) -> some View {
        font(ThemeStyle.current.type.apply(base))
    }
}

extension Text {
    func panelFont(_ base: Font) -> Text {
        font(ThemeStyle.current.type.apply(base))
    }
}

struct KeyframeMark: View {
    var height: CGFloat = 26
    var colors: ThemeColors = .stage

    var body: some View {
        HStack(alignment: .top, spacing: height * 0.067) {
            ForEach(0..<5, id: \.self) { key in
                RoundedRectangle(cornerRadius: height * 0.035, style: .continuous)
                    .fill(key == 2 ? colors.accentInk : colors.primaryText)
                    .frame(width: height * 0.27, height: key.isMultiple(of: 2) ? height : height * 0.625)
            }
        }
        .accessibilityHidden(true)
    }
}

/// The preview and the live fader draw the same cap. A locked fader keeps
/// the line visible so its exact position can still be read in low light.
struct FaderCap: View {
    let colors: ThemeColors
    var theme: InstrumentTheme = ThemeStyle.current
    var locked = false

    var body: some View {
        let ink = locked ? colors.windowBackground : colors.capLine
        RoundedRectangle(cornerRadius: theme.edges.radius(4))
            .fill(locked ? colors.secondaryText : colors.cap)
            .overlay {
                switch theme.fader {
                case .stripe:
                    Rectangle().fill(ink).frame(height: 2)
                case .ridges:
                    VStack(spacing: 2) {
                        Rectangle().fill(ink.opacity(0.42)).frame(height: 1).padding(.horizontal, 4)
                        Rectangle().fill(ink).frame(height: 2)
                        Rectangle().fill(ink.opacity(0.42)).frame(height: 1).padding(.horizontal, 4)
                    }
                case .pointer:
                    GeometryReader { proxy in
                        Path { path in
                            let h = proxy.size.height, w = proxy.size.width
                            let inset = min(h * 0.32, w * 0.24)
                            for edge in [CGFloat(0), w] {
                                path.move(to: CGPoint(x: edge, y: h * 0.24))
                                path.addLine(to: CGPoint(x: edge == 0 ? inset : w - inset, y: h * 0.5))
                                path.addLine(to: CGPoint(x: edge, y: h * 0.76))
                                path.closeSubpath()
                            }
                        }
                        .fill(ink)
                    }
                    Rectangle().fill(ink).frame(height: 1)
                }
            }
            .accessibilityHidden(true)
    }
}

/// Rendering is independent of peak measurement and the device-specific
/// number of steps. A preset changes LED shape without changing the scale.
struct MeterLights: View {
    let fraction: CGFloat
    let colors: ThemeColors
    var appearance: InstrumentTheme.Meter = ThemeStyle.current.meter
    var steps: Int?
    var warningStart: CGFloat = 0.86
    var clipStart: CGFloat = 0.98

    var body: some View {
        Canvas { context, size in
            let count = max(1, steps ?? Int(size.height / 7))
            let step = size.height / CGFloat(count)
            let gap: CGFloat = appearance == .continuous ? 0 : (appearance == .blocks ? 1 : 2)
            for i in 0..<count {
                let position = CGFloat(i + 1) / CGFloat(count)
                let color = position >= clipStart ? colors.error : (position >= warningStart ? colors.warning : colors.level)
                let rect = CGRect(x: 0, y: size.height - step * CGFloat(i + 1), width: size.width,
                                  height: max(1, step - gap))
                let mark = Path(roundedRect: rect, cornerRadius: appearance == .segments ? 1 : 0)
                context.fill(mark, with: .color(position <= fraction ? color : colors.meterOff))
            }
        }
        .accessibilityHidden(true)
    }
}
