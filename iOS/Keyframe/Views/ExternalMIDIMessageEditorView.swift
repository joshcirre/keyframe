import SwiftUI

struct ExternalMIDIMessageEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var message: ExternalMIDIMessage
    let isNew: Bool
    let onSave: (ExternalMIDIMessage) -> Void

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: isNew ? "New message" : "Edit message", cancel: { dismiss() }, confirmTitle: "Save") {
                onSave(message)
                dismiss()
            }
            GeometryReader { proxy in
                ScrollView {
                    let wide = proxy.size.width >= 790
                    let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                        : AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                    let columns = !wide && proxy.size.width >= 480 ? 8 : 4
                    layout {
                        VStack(alignment: .leading, spacing: 12) {
                            PanelTitle("Message type")
                            ChoiceGrid(selection: $message.type, choices: MIDIMessageType.allCases, columns: 2,
                                       identifier: "message.type", title: name)
                            Divider()
                            data(message.type.data1Label == "CC #" ? "CC number" : message.type.data1Label.capitalized,
                                 value: $message.data1, id: "data1")
                            if message.type.requiresData2 {
                                Divider()
                                data(message.type.data2Label.capitalized, value: $message.data2, id: "data2")
                            }
                        }
                        .editorPanel()
                        VStack(alignment: .leading, spacing: 14) {
                            PanelTitle("Helix shortcuts")
                            shortcuts("Presets", preset: true, columns: columns)
                            shortcuts("Stomps", preset: false, columns: columns)
                        }
                        .editorPanel()
                    }
                    .padding(16)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .tint(ThemeColors.setup.accentInk)
        .preferredColorScheme(ThemeColors.setup.scheme)
    }

    private func name(_ type: MIDIMessageType) -> String {
        switch type {
        case .controlChange: "Control change"
        case .programChange: "Program change"
        case .noteOn: "Note on"
        case .noteOff: "Note off"
        }
    }

    @ViewBuilder
    private func data(_ label: String, value: Binding<Int>, id: String) -> some View {
        NumberControl(label: label, value: value, range: 0...127, identifier: "message.\(id)")
        Slider(value: Binding(get: { Double(value.wrappedValue) }, set: { value.wrappedValue = Int($0.rounded()) }),
               in: 0...127, step: 1)
            .frame(minHeight: 44)
            .accessibilityLabel(label)
            .accessibilityValue("\(value.wrappedValue)")
            .accessibilityIdentifier("message.\(id)")
    }

    private func shortcuts(_ label: String, preset: Bool, columns: Int) -> some View {
        let shortcut = Binding<Int>(
            get: {
                guard message.type == .controlChange else { return 0 }
                if preset { return message.data1 == 69 ? message.data2 + 1 : 0 }
                return message.data2 == 127 ? message.data1 - 48 : 0
            },
            set: { number in
                message.type = .controlChange
                message.data1 = preset ? 69 : 48 + number
                message.data2 = preset ? number - 1 : 127
            }
        )
        return VStack(alignment: .leading, spacing: 8) {
            Text(label).panelFont(.subheadline.weight(.medium))
            ChoiceGrid(selection: shortcut, choices: Array(1...8), columns: columns,
                       identifier: preset ? "message.preset" : "message.stomp", accent: true) {
                preset ? String($0) : "FS\($0)"
            }
        }
    }
}

#Preview { ExternalMIDIMessageEditorView(message: ExternalMIDIMessage(), isNew: true) { _ in } }
