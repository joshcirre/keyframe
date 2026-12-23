import AVFoundation
import SwiftUI

/// Use the audio component identity, since different manufacturers can use the same name.
private extension AVAudioUnitComponent {
    var browserID: String {
        let d = audioComponentDescription
        return "\(d.componentType).\(d.componentManufacturer).\(d.componentSubType)"
    }
}

struct PluginBrowserView: View {
    enum Mode { case instrument, effect }

    let mode: Mode
    let onSelect: (AVAudioUnitComponent) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var manager = AUv3HostManager.shared
    @State private var search = ""
    @State private var manufacturer: String?

    private var components: [AVAudioUnitComponent] {
        mode == .instrument ? manager.availableInstruments : manager.availableEffects
    }

    private var manufacturers: [String] {
        mode == .instrument ? manager.instrumentManufacturers : manager.effectManufacturers
    }

    private var filtered: [AVAudioUnitComponent] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return components.filter { plugin in
            if let manufacturer, plugin.manufacturerName != manufacturer { return false }
            return query.isEmpty || plugin.name.localizedCaseInsensitiveContains(query)
                || plugin.manufacturerName.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: mode == .instrument ? "Choose instrument" : "Add effect",
                         confirmTitle: "Cancel") { dismiss() }

            EditorSearchBar(placeholder: "Search by name or maker", query: $search)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            if manufacturers.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        filterButton(nil)
                        ForEach(manufacturers, id: \.self) { filterButton($0) }
                    }
                    .padding(.horizontal, 16)
                }
                .scrollBounceBehavior(.basedOnSize)
                .padding(.bottom, 10)
            }

            Divider()
            let results = filtered
            ScrollViewReader { reader in
                ScrollView {
                    if manager.isScanning {
                        ProgressView("Scanning for plugins…")
                            .padding(32)
                    } else if components.isEmpty {
                        emptyLibrary
                    } else if results.isEmpty {
                        VStack(spacing: 12) {
                            Text("No matches").panelFont(.headline)
                            Button("Clear filters") {
                                search = ""
                                manufacturer = nil
                            }
                            .buttonStyle(PanelButtonStyle())
                            .accessibilityIdentifier("plugins.clear")
                        }
                        .padding(24)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(results, id: \.browserID) { component in
                                row(component)
                                Divider().padding(.leading, 70)
                            }
                        }
                    }
                }
                .scrollDismissesKeyboard(.interactively)
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: results.first?.browserID) { _, id in
                    if let id { reader.scrollTo(id, anchor: .top) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ThemeColors.editor.surface)
            }
        }
        .foregroundStyle(ThemeColors.editor.ink)
        .background(ThemeColors.editor.canvas)
        .onChange(of: manufacturers) { _, available in
            if let manufacturer, !available.contains(manufacturer) { self.manufacturer = nil }
        }
    }

    private var emptyLibrary: some View {
        VStack(spacing: 12) {
            Text(mode == .instrument ? "No instruments found" : "No effects found")
                .panelFont(.headline)
            Text("Install a compatible AUv3 app on this device, open it once, then scan again.")
                .panelFont(.body)
                .foregroundStyle(ThemeColors.editor.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Scan again") { manager.scanForPlugins() }
                .buttonStyle(PanelButtonStyle())
        }
        .padding(24)
    }

    private func filterButton(_ name: String?) -> some View {
        let selected = manufacturer == name
        return Button(name ?? "All") { manufacturer = name }
            .buttonStyle(PanelButtonStyle(selected ? .primary : .secondary))
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func row(_ plugin: AVAudioUnitComponent) -> some View {
        let title = manager.effectVariants.title(
            plugin.name, maker: plugin.manufacturerName, type: plugin.audioComponentDescription.componentType
        )
        return Button {
            onSelect(plugin)
            dismiss()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: mode == .instrument ? "pianokeys" : "waveform")
                    .panelFont(.title3)
                    .foregroundStyle(ThemeColors.editor.accent)
                    .frame(width: 40, height: 40)
                    .background(ThemeColors.editor.field, in: .rect(cornerRadius: ThemeStyle.radius(9)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).panelFont(.headline)
                    Text(plugin.manufacturerName).panelFont(.subheadline).foregroundStyle(ThemeColors.editor.secondary)
                }
                Spacer(minLength: 0)
                Image(systemName: "plus").panelFont(.body.bold()).foregroundStyle(ThemeColors.editor.secondary)
            }
            .multilineTextAlignment(.leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressFeedback())
        .accessibilityLabel("\(title), \(plugin.manufacturerName)")
        .accessibilityIdentifier("plugin.\(plugin.browserID)")
    }
}

#Preview { PluginBrowserView(mode: .instrument) { _ in } }
