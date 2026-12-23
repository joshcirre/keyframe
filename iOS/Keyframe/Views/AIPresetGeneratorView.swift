import SwiftUI

struct AIPresetGeneratorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var prompt = ""
    @State private var generatedSetup: AIGeneratedSetup?
    @State private var showingSettings = false
    @State private var errorMessage: String?
    @State private var selectedMIDIInput: String? = "__none__"
    @State private var isApplying = false
    @State private var keyReady = AIPresetGeneratorService.shared.hasAPIKey
    @State private var provider = AIPresetGeneratorService.shared.apiProvider
    @State private var generation: Task<Void, Never>?
    @FocusState private var focused: Bool

    private let generator = AIPresetGeneratorService.shared
    private let catalog = PluginCatalogService.shared
    private let midiEngine = MIDIEngine.shared
    // Rotating prompt presets
    private static let promptPresets = [
        "Warm synth pad with lush reverb for worship",
        "Punchy bass and bright lead for electronic",
        "Classic FM electric piano with chorus",
        "Orchestral strings with brass section",
        "Ambient textures with delay and reverb",
        "Vintage analog poly synth for 80s sounds",
        "Mellow Rhodes with tape delay",
        "Aggressive lead synth for rock",
        "Soft pad layers for cinematic underscore",
        "Funky clavinet with phaser effect"
    ]
    @AppStorage("aiPromptPresetIndex") private var promptPresetIndex = 0
    @State private var pickedExample = false

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "AI setup", cancel: { dismiss() }, confirmTitle: "Settings",
                         canConfirm: !generator.isGenerating && !isApplying, confirm: openSettings)
                .disabled(isApplying)
            GeometryReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if catalog.isScanning {
                            scanProgress
                        } else if catalog.instrumentCatalog.isEmpty {
                            emptyCatalog
                        } else if let generatedSetup {
                            results(generatedSetup, wide: proxy.size.width > 720)
                        } else {
                            input(wide: proxy.size.width > 720)
                        }
                    }
                    .padding(proxy.size.width < 470 ? 12 : 20)
                    .frame(maxWidth: 960)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height, alignment: .top)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .tint(ThemeColors.setup.accentInk)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .interactiveDismissDisabled(isApplying)
        .onAppear {
            if !pickedExample {
                promptPresetIndex = (max(0, promptPresetIndex) % Self.promptPresets.count + 1) % Self.promptPresets.count
                pickedExample = true
            }
        }
        .onDisappear { generation?.cancel() }
        .sheet(isPresented: $showingSettings, onDismiss: {
            keyReady = generator.hasAPIKey
            provider = generator.apiProvider
        }) { AISettingsView() }
        .alert("AI setup", isPresented: .init(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(errorMessage ?? "") }
    }

    private var scanProgress: some View {
        VStack(alignment: .leading, spacing: 16) {
            LabeledContent("Scanning plugins", value: catalog.scanProgress.formatted(.percent.precision(.fractionLength(0))))
                .panelFont(.headline.monospacedDigit())
            ProgressView(value: catalog.scanProgress)
            EditorHelp("Reading factory presets on this device. You can close this screen while the scan finishes.")
        }
        .editorPanel()
    }

    private var emptyCatalog: some View {
        VStack(alignment: .leading, spacing: 14) {
            Image(systemName: "pianokeys")
                .panelFont(.largeTitle)
                .foregroundStyle(ThemeColors.setup.accentInk)
                .accessibilityHidden(true)
            PanelTitle(catalog.scanProgress == 1 ? "No instruments found" : "Scan your plugins")
            EditorHelp(catalog.scanProgress == 1
                       ? "Install an AUv3 instrument and open it once. Then scan again."
                       : "Keyframe reads the instruments, effects and factory presets on this device to suggest a setup.")
            Button { Task { await catalog.buildCatalog() } } label: {
                Label("Scan plugins", systemImage: "magnifyingglass")
            }
            .buttonStyle(PanelButtonStyle(.primary))
            .accessibilityIdentifier("ai.scan")
        }
        .editorPanel(padding: 22)
    }

    @ViewBuilder
    private func input(wide: Bool) -> some View {
        Text("\(catalog.instrumentCatalog.count) instruments · \(catalog.effectCatalog.count) effects")
            .panelFont(.subheadline.monospacedDigit().weight(.medium))
            .foregroundStyle(ThemeColors.setup.detailText)
        if wide {
            HStack(alignment: .top, spacing: 16) {
                promptPanel
                examples
            }
        } else {
            promptPanel
            examples
        }
    }

    private var promptPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelTitle("Describe your sound")
            TextField("Instruments, effects, feel…", text: $prompt, axis: .vertical)
                .lineLimit(4...8)
                .textInputAutocapitalization(.sentences)
                .focused($focused)
                .padding(.vertical, 12)
                .editorField(focused: focused)
                .accessibilityLabel("Sound description")
                .accessibilityIdentifier("ai.prompt")
                .disabled(generator.isGenerating)
            if !keyReady {
                EditorHelp("Add an API key in AI settings to generate a setup.", color: ThemeColors.setup.accentInk)
                Button("Open AI settings", action: openSettings)
                    .buttonStyle(PanelButtonStyle())
                    .accessibilityIdentifier("ai.configure")
            } else {
                EditorHelp("Generating sends your description and plugin catalog to \(provider.displayName). Review the suggested channels before applying them.")
            }
            Button {
                focused = false
                generate()
            } label: {
                HStack {
                    if generator.isGenerating { ProgressView().tint(ThemeColors.setup.secondaryText) }
                    Text(generator.isGenerating ? "Generating…" : "Generate setup")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PanelButtonStyle(.primary))
            .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || generator.isGenerating || !keyReady)
            .accessibilityIdentifier("ai.generate")
        }
        .editorPanel()
    }

    private var examples: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("Try an example")
            example(Self.promptPresets[safe: promptPresetIndex] ?? Self.promptPresets[0], number: 1)
            Divider()
            example("Synthy EP with strings and reverb", number: 2)
            Divider()
            example("Warm analog pad for ambient music", number: 3)
        }
        .editorPanel()
        .disabled(generator.isGenerating)
    }

    private func example(_ text: String, number: Int) -> some View {
        Button {
            prompt = text
            focused = false
        } label: {
            HStack(spacing: 12) {
                Text(text).panelFont(.body).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                Image(systemName: prompt == text ? "checkmark" : "arrow.up.left")
                    .foregroundStyle(ThemeColors.setup.accentInk)
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityIdentifier("ai.example.\(number)")
        .accessibilityAddTraits(prompt == text ? .isSelected : [])
    }

    @ViewBuilder
    private func results(_ setup: AIGeneratedSetup, wide: Bool) -> some View {
        Text(setup.summary).panelFont(.body)
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: wide && setup.channels.count > 1 ? 2 : 1),
                  alignment: .leading, spacing: 12) {
            ForEach(Array(setup.channels.enumerated()), id: \.offset) { index, channel in
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text(String(format: "%02d", index + 1)).panelFont(.body.monospacedDigit()).foregroundStyle(ThemeColors.setup.accentInk)
                        PanelTitle(channel.suggestedName)
                    }
                    Label([channel.instrumentName, channel.presetName].compactMap { $0 }.joined(separator: " · "),
                          systemImage: "pianokeys")
                    ForEach(Array(channel.effects.enumerated()), id: \.offset) { _, effect in
                        Label([effect.effectName, effect.presetName].compactMap { $0 }.joined(separator: " · "),
                              systemImage: "waveform")
                    }
                    if let reasoning = channel.reasoning, !reasoning.isEmpty { EditorHelp(reasoning) }
                }
                .editorPanel()
            }
        }

        VStack(alignment: .leading, spacing: 10) {
            TEPicker(label: "MIDI input", selection: $selectedMIDIInput,
                     orderedOptions: [("__none__", "None"), (nil, "All sources")] + midiEngine.connectedSources.map { ($0.name, $0.name) })
            if selectedMIDIInput == "__none__" {
                EditorHelp("MIDI input is off. Choose a source to play the new channels.", color: ThemeColors.setup.accentInk)
            }
            Divider()
            EditorHelp("Applying adds channels and reloads the audio session. Sound may stop while plugins load.")
            HStack(spacing: 10) {
                Button("Start over") {
                    generatedSetup = nil
                    prompt = ""
                }
                .buttonStyle(PanelButtonStyle())
                .accessibilityIdentifier("ai.restart")
                Button {
                    applySetup(setup)
                } label: {
                    Text(isApplying ? "Applying…" : "Apply setup").frame(maxWidth: .infinity)
                }
                .buttonStyle(PanelButtonStyle(.primary))
                .disabled(setup.channels.isEmpty)
                .accessibilityIdentifier("ai.apply")
            }
        }
        .editorPanel()
        .disabled(isApplying)
    }

    private func openSettings() {
        // Prevent the description field from reopening the keyboard as the sheet closes.
        focused = false
        showingSettings = true
    }

    private func generate() {
        generation?.cancel()
        generation = Task {
            do {
                let setup = try await generator.generateSetup(prompt: prompt)
                guard !Task.isCancelled else { return }
                guard !setup.channels.isEmpty else { throw AIPresetGeneratorError.invalidResponse }
                generatedSetup = setup
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private func applySetup(_ setup: AIGeneratedSetup) {
        guard !isApplying else { return }
        isApplying = true
        let previous = Set(SessionStore.shared.currentSession.channels.map(\.id))
        Task {
            await generator.applySetup(setup, midiSourceName: selectedMIDIInput)
            isApplying = false
            let added = SessionStore.shared.currentSession.channels.filter { !previous.contains($0.id) }
            if added.isEmpty {
                errorMessage = "No channels were added. Check that the suggested instruments are installed."
            } else if added.count != setup.channels.count || added.flatMap(\.effects).count != setup.channels.flatMap(\.effects).count {
                generatedSetup = nil
                errorMessage = "Added \(added.count) of \(setup.channels.count) channels. Some plugins couldn’t load. Check the channels in Edit."
            } else {
                dismiss()
            }
        }
    }
}

struct AISettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apiKey = ""
    @State private var provider = AIPresetGeneratorService.shared.apiProvider
    @FocusState private var focused: Bool
    private let generator = AIPresetGeneratorService.shared
    private let catalog = PluginCatalogService.shared

    private var hasSavedKey: Bool { !(KeyframeApp.preferences.string(forKey: "ai_api_key") ?? "").isEmpty }
    private var changingProvider: Bool { hasSavedKey && provider != generator.apiProvider }
    private var replacement: String { apiKey.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "AI settings", cancel: { focused = false; dismiss() }, confirmTitle: "Save",
                         canConfirm: !changingProvider || !replacement.isEmpty) {
                focused = false
                if !replacement.isEmpty { generator.apiKey = replacement }
                generator.apiProvider = provider
                dismiss()
            }
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        PanelTitle("Generation")
                        TEPicker(label: "Provider", selection: $provider,
                                 orderedOptions: AIPresetGeneratorService.AIProvider.allCases.map { ($0, $0.displayName) })
                            .onChange(of: provider) { apiKey = "" }
                        Divider()
                        PanelTitle("API key")
                        SecureField(hasSavedKey && !changingProvider ? "Replace saved key" : "Enter API key", text: $apiKey)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { focused = false }
                            .editorField(focused: focused)
                            .accessibilityLabel("API key")
                            .accessibilityIdentifier("ai.key")
                        if changingProvider {
                            EditorHelp("Enter a key for \(provider.displayName) before switching providers. It will replace your saved key.", color: ThemeColors.setup.accentInk)
                        } else if hasSavedKey && replacement.isEmpty {
                            EditorHelp("A key is saved. Leave this field blank to keep it.")
                        } else if generator.hasAPIKey && replacement.isEmpty && provider == generator.apiProvider {
                            EditorHelp("Using the key supplied with the app.")
                        } else {
                            EditorHelp(provider == .anthropic ? "Use a key from console.anthropic.com." : "Use a key from platform.openai.com.")
                        }
                    }
                    .editorPanel()
                    VStack(alignment: .leading, spacing: 14) {
                        PanelTitle("Plugin catalog")
                        LabeledContent("Instruments", value: "\(catalog.instrumentCatalog.count)")
                        LabeledContent("Effects", value: "\(catalog.effectCatalog.count)")
                        if catalog.isScanning {
                            ProgressView("Scanning plugins…", value: catalog.scanProgress)
                        } else {
                            Button { Task { await catalog.buildCatalog() } } label: {
                                Label("Rescan plugins", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(PanelButtonStyle())
                            .accessibilityIdentifier("ai.rescan")
                        }
                    }
                    .editorPanel()
                }
                .padding(16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollDismissesKeyboard(.interactively)
        }
        .foregroundStyle(ThemeColors.setup.primaryText)
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .tint(ThemeColors.setup.accentInk)
    }
}

#Preview { AIPresetGeneratorView() }
