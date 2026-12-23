import SwiftUI

extension View {
    /// Native controls inherit the same tint as our labeled actions.
    func macAppearance(_ colors: ThemeColors) -> some View {
        self.environment(\.colorScheme, colors.scheme)
            .panelFont(.body)
            .tint(colors.accentInk)
    }
}

extension NoteName {
    var musicalName: String { displayName.replacingOccurrences(of: "b", with: "♭") }
}

struct MacButtonStyle: ButtonStyle {
    enum Kind { case plain, standard, primary, selected, danger, mute }
    let colors: ThemeColors
    let kind: Kind
    @Environment(\.isEnabled) private var enabled

    init(_ colors: ThemeColors, _ kind: Kind = .standard) {
        self.colors = colors
        self.kind = kind
    }

    private var ink: Color {
        switch kind {
        case .primary: colors.windowBackground
        case .selected: colors.accentText
        case .danger: colors.error
        case .mute: colors.alarmText
        default: colors.primaryText
        }
    }

    private var fill: Color {
        switch kind {
        case .plain: .clear
        case .primary: colors.primaryText
        case .selected: colors.accent
        case .mute: colors.alarm
        default: colors.field
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .panelFont(.system(size: 13, weight: .semibold))
            .lineLimit(1)
            .padding(.horizontal, kind == .plain ? 6 : 10)
            .frame(minWidth: 30, minHeight: 30)
            .foregroundStyle(ink)
            .background(fill, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(7)))
            .overlay {
                if kind == .standard || kind == .danger {
                    RoundedRectangle(cornerRadius: ThemeStyle.radius(7)).strokeBorder(colors.border, lineWidth: colors.borderWidth)
                }
            }
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed ? 0.66 : 1) : 0.46)
    }
}

struct MacSheetHeader: View {
    let title: String
    let colors: ThemeColors
    var action = "Save"
    var canSave = true
    let cancel: () -> Void
    let save: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button("Cancel", action: cancel)
                .buttonStyle(MacButtonStyle(colors, .plain))
                .keyboardShortcut(.cancelAction)
            Spacer(minLength: 0)
            Text(title)
                .panelFont(.system(size: 15, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(colors.primaryText)
            Spacer(minLength: 0)
            Button(action, action: save)
                .buttonStyle(MacButtonStyle(colors, .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(colors.sectionBackground)
        .overlay(alignment: .bottom) { Divider() }
    }
}

extension View {
    func macPanel(_ colors: ThemeColors, inset: CGFloat = 14) -> some View {
        padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.sectionBackground, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(11)))
            .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(11)).strokeBorder(colors.border, lineWidth: colors.borderWidth) }
    }

    func macField(_ colors: ThemeColors) -> some View {
        textFieldStyle(.plain)
            .padding(.horizontal, 9)
            .frame(minHeight: 30)
            .background(colors.field, in: RoundedRectangle(cornerRadius: ThemeStyle.radius(7)))
            .overlay { RoundedRectangle(cornerRadius: ThemeStyle.radius(7)).strokeBorder(colors.border, lineWidth: colors.borderWidth) }
    }
}
