import SwiftUI

/// Each choice shows the real key color, cap and meter in the appearance
/// the mixer will use. The previews are illustrative and never touch a channel.
struct ThemePicker: View {
    let colors: ThemeColors
    let previewDark: Bool
    var library: ThemeLibrary = .shared
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Theme").panelFont(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Text(library.selected.name)
                    .panelFont(.subheadline.weight(.semibold))
                    .foregroundStyle(colors.secondaryText)
                    .accessibilityIdentifier("appearance.current")
            }
            ThemeGrid(large: typeSize.isAccessibilitySize) {
                ForEach(ThemeLibrary.themes, id: \.source.id) { choice in
                    option(choice)
                }
            }
        }
        .foregroundStyle(colors.primaryText)
    }

    private func option(_ choice: ResolvedTheme) -> some View {
        let theme = choice.source
        let selected = library.selected.id == theme.id
        let shape = RoundedRectangle(cornerRadius: ThemeStyle.radius(12), style: .continuous)
        return Button {
            library.select(theme.id)
        } label: {
            VStack(spacing: 0) {
                ThemePreview(theme: theme, colors: choice.colors(dark: previewDark))
                    .frame(height: 73)
                    .padding(6)
                HStack(spacing: 4) {
                    Text(theme.name)
                        .panelFont(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? colors.accentInk : colors.secondaryText)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                }
                .padding(.horizontal, 9)
                .padding(.bottom, 9)
            }
            .foregroundStyle(colors.primaryText)
            .background(colors.sectionBackground, in: shape)
            .overlay {
                shape.strokeBorder(selected ? colors.accentInk : colors.border, lineWidth: selected ? 2 : colors.borderWidth)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(theme.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("theme.\(theme.id)")
    }
}

/// Keep the small factory bank fully instantiated so accessibility clients
/// can navigate directly to a choice below the fold. Match row heights and
/// keep the last key in its column when the bank grows.
private struct ThemeGrid: Layout {
    let large: Bool
    private let gap: CGFloat = 12

    private func metrics(width: CGFloat?, subviews: Subviews) -> (columns: Int, w: CGFloat, h: CGFloat) {
        #if os(macOS)
        let minimum: CGFloat = 96
        #else
        let minimum: CGFloat = large ? 300 : 124
        #endif
        let available = width.flatMap { $0.isFinite ? $0 : nil } ?? (4 * minimum + 3 * gap)
        let columns = available >= 4 * minimum + 3 * gap ? 4 : (available >= 2 * minimum + gap ? 2 : 1)
        let cell = max(0, (available + gap) / CGFloat(columns) - gap)
        let proposal = ProposedViewSize(width: cell, height: nil)
        let height = subviews.reduce(CGFloat.zero) { max($0, $1.sizeThatFits(proposal).height) }
        return (columns, cell, height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let grid = metrics(width: proposal.width, subviews: subviews)
        let rows = (subviews.count + grid.columns - 1) / grid.columns
        return CGSize(width: CGFloat(grid.columns) * (grid.w + gap) - gap,
                      height: max(0, CGFloat(rows) * (grid.h + gap) - gap))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let grid = metrics(width: bounds.width, subviews: subviews)
        let cell = ProposedViewSize(width: grid.w, height: grid.h)
        for (index, view) in subviews.enumerated() {
            let x = bounds.minX + CGFloat(index % grid.columns) * (grid.w + gap)
            let y = bounds.minY + CGFloat(index / grid.columns) * (grid.h + gap)
            view.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: cell)
        }
    }
}

private struct ThemePreview: View {
    let theme: InstrumentTheme
    let colors: ThemeColors

    var body: some View {
        ViewThatFits(in: .horizontal) {
            preview(secondFader: true)
            preview(secondFader: false)
        }
        .frame(maxWidth: .infinity)
        .padding(8)
        .background(colors.windowBackground, in: .rect(cornerRadius: theme.edges.radius(8)))
        .accessibilityHidden(true)
    }

    private func preview(secondFader: Bool) -> some View {
        HStack(spacing: 6) {
            VStack(spacing: 4) {
                key(active: true)
                key(active: false)
            }
            .frame(minWidth: 36, maxWidth: .infinity)
            fader(0.72)
            if secondFader { fader(0.35) }
        }
    }

    private func key(active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: theme.edges.radius(5))
        return HStack(spacing: 2) {
            Text(active ? "01" : "02")
                .font(theme.type.apply(.system(size: 11, weight: .bold)))
            Spacer(minLength: 0)
            if active { Image(systemName: "speaker.wave.1.fill").font(.system(size: 9)) }
        }
        .padding(.horizontal, 6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(active ? colors.padText : colors.secondaryText)
        .background(active ? colors.selectedPad : colors.idlePad, in: shape)
        .overlay { shape.strokeBorder(active ? colors.padOutline : colors.border, lineWidth: colors.borderWidth) }
    }

    private func fader(_ value: CGFloat) -> some View {
        HStack(spacing: 3) {
            ZStack(alignment: .bottom) {
                Capsule().fill(colors.rail).frame(width: 4, height: 50)
                Capsule().fill(colors.railFill).frame(width: 2, height: 46 * value)
                FaderCap(colors: colors, theme: theme).frame(width: 20, height: 10).offset(y: -40 * value)
            }
            MeterLights(fraction: value + 0.08, colors: colors, appearance: theme.meter, steps: 12)
                .frame(width: 3, height: 50)
        }
        .frame(width: 26)
    }
}

#if os(iOS)
/// Auto follows the task. Explicit Light or Dark stays consistent when a
/// channel opens from Play, Edit or Remote control.
struct AppearanceOptions: View {
    private let library = ThemeLibrary.shared
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var widthClass

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Display").panelFont(.headline).accessibilityAddTraits(.isHeader)
                let stacked = typeSize.isAccessibilitySize && widthClass == .compact
                let layout = stacked ? AnyLayout(VStackLayout(spacing: 2)) : AnyLayout(HStackLayout(spacing: 2))
                layout {
                    ForEach(ThemeLibrary.Mode.allCases, id: \.self) { mode in
                        let active = library.mode == mode
                        Button {
                            library.mode = mode
                        } label: {
                            Text(mode.rawValue).panelFont(.subheadline.weight(.semibold))
                                .foregroundStyle(active ? ThemeColors.setup.sectionBackground : ThemeColors.setup.primaryText)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(active ? ThemeColors.setup.primaryText : .clear,
                                            in: .rect(cornerRadius: ThemeStyle.radius(8)))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressFeedback())
                        .accessibilityAddTraits(active ? .isSelected : [])
                        .accessibilityIdentifier("appearance.\(mode.rawValue)")
                    }
                }
                .padding(3)
                .background(ThemeColors.setup.field, in: .rect(cornerRadius: ThemeStyle.radius(10)))
                EditorHelp("Auto keeps Play and Remote control dark and uses a light editor.")
            }
            .editorPanel()
            ThemePicker(colors: .setup, previewDark: library.stage.isDarkMode)
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
    }
}

struct AppearanceSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Appearance") { dismiss() }
            ScrollView {
                AppearanceOptions()
                    .padding(18)
                    .frame(maxWidth: 740)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(ThemeColors.setup.windowBackground.ignoresSafeArea())
        .preferredColorScheme(ThemeColors.setup.scheme)
        .tint(ThemeColors.setup.accentInk)
    }
}
#endif
