import SwiftUI
import KeyframeKit

struct StudioDelivery: View {
    @Bindable var studio: StudioWorkspace
    let colors: ThemeColors
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var confirm = false
    @State private var destination: StudioWorkspace.Destination?

    private var tablets: [StudioStorage.Tablet] {
        let reported = studio.reports.devices.map { StudioStorage.Tablet(id: $0.id, name: $0.name) }
        return reported + studio.reports.paired.filter { paired in !reported.contains { $0.id == paired.id } }
    }
    private var paired: Bool { studio.reports.paired.contains { $0.id == studio.tablet } }
    private var past: Bool { studio.draft?.setlist.isPastForImport() == true }
    private var canSend: Bool { !studio.libraryChanged && !studio.dirty && studio.draft?.entries.isEmpty == false && !past && !studio.refreshing }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label("iPad delivery", systemImage: "ipad").panelFont(.headline)
                Spacer()
                if !tablets.isEmpty {
                    Picker("Check setup on", selection: $studio.tablet) {
                        if studio.tablet == nil { Text("Choose iPad").tag(UUID?.none) }
                        ForEach(tablets) { tablet in
                            let sameName = tablets.filter { $0.name == tablet.name }.count > 1
                            Text(sameName ? "\(tablet.name) · \(tablet.id.uuidString.prefix(4))" : tablet.name)
                                .tag(Optional(tablet.id))
                        }
                    }.frame(maxWidth: 280)
                }
                if studio.refreshing || studio.busy {
                    ProgressView().controlSize(.small)
                }
                Button("Refresh") { Task { await studio.refresh() } }
                    .buttonStyle(MacButtonStyle(colors)).disabled(studio.refreshing)
                Button("Done") { dismiss() }.buttonStyle(MacButtonStyle(colors, .primary)).keyboardShortcut(.cancelAction)
            }.padding(14).background(colors.sectionBackground)
            Divider()
            HStack(spacing: 0) {
                ScrollView { destinations.padding(16) }
                    .frame(width: 286).background(colors.sectionBackground)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if let error = studio.deliveryProblem ?? studio.reports.problem {
                            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(colors.error)
                        }
                        if let message = studio.pending ?? studio.deliveryNote {
                            Text(message).foregroundStyle(colors.accentInk)
                        }
                        if let device = studio.device {
                            Text("Last report · \(device.publishedAt.formatted(date: .abbreviated, time: .shortened))")
                                .panelFont(.headline).monospacedDigit()
                            Text("\(device.plugins.count) plug-ins · \(device.sounds?.count ?? 0) scanned · \(device.channels.count) channels")
                                .foregroundStyle(colors.secondaryText)
                        } else {
                            Text("No report from this iPad yet").panelFont(.headline)
                            Text("Open Mac setlists on the iPad. Connect iCloud Drive or pair nearby to get a device report.")
                                .foregroundStyle(colors.secondaryText)
                        }
                        Divider()
                        if let draft = studio.draft {
                            Text(draft.name).panelFont(.title3.bold())
                            if studio.libraryChanged {
                                Label("The library changed. Reload it in Studio before sending.", systemImage: "arrow.clockwise")
                                    .foregroundStyle(colors.warning)
                            }
                            if studio.dirty {
                                Label("Save your changes to check delivery.", systemImage: "pencil").foregroundStyle(colors.warning)
                            }
                            if past {
                                Label("This date has passed. Duplicate the setlist to rehearse or choose a new date.", systemImage: "calendar")
                                    .foregroundStyle(colors.warning)
                            }
                            StudioReport(draft: draft, device: studio.device, dirty: studio.dirty, colors: colors) { id in
                                studio.select(id)
                                dismiss()
                            }
                        } else {
                            Text("Open or create a setlist to check its songs against this iPad.")
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(18).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .disabled(studio.busy)
        .frame(width: 772, height: 557).foregroundStyle(colors.primaryText).background(colors.windowBackground)
        .interactiveDismissDisabled(studio.busy)
        .confirmationDialog("Send all saved sets?", isPresented: $confirm, presenting: destination) { target in
            Button(sendTitle(target)) { Task { await studio.send(to: target) } }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("This sends \(studio.library.setlists.count) saved setlists and \(studio.library.songs.count) songs to \(destinationName(target)). The iPad keeps the current performance open.")
        }
        .task {
            while !Task.isCancelled {
                await studio.refresh()
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
            }
        }
    }

    private func sendTitle(_ target: StudioWorkspace.Destination) -> String {
        switch target {
        case .nearby: "Send nearby"
        case .iCloud: "Write to iCloud"
        }
    }

    private func destinationName(_ target: StudioWorkspace.Destination) -> String {
        switch target {
        case .nearby(let id):
            guard let name = tablets.first(where: { $0.id == id })?.name else { return "the previously selected iPad" }
            return tablets.filter { $0.name == name }.count > 1 ? "\(name) · \(id.uuidString.prefix(4))" : name
        case .iCloud(let folder):
            return "the \(folder.lastPathComponent) folder in iCloud Drive"
        }
    }

    private var destinations: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioCaption("iCloud Drive", colors)
            if let folder = studio.storage.cloud {
                HStack {
                    Label(folder.lastPathComponent, systemImage: "icloud").lineLimit(1).help(folder.path)
                    Spacer()
                    Menu {
                        Button("Choose another folder…") { studio.chooseFolder(cloud: true) }
                        Button("Disconnect iCloud folder") { Task { await studio.connect(nil, cloud: true) } }
                    } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                        .accessibilityLabel("iCloud folder options")
                }
                Text("Every iPad on this iCloud account can receive the library.")
                    .foregroundStyle(colors.secondaryText)
                Button("Send via iCloud…") { destination = .iCloud(folder); confirm = true }
                    .buttonStyle(MacButtonStyle(colors, .primary)).disabled(!canSend)
            } else {
                Text("Choose Keyframe in iCloud Drive for delivery, reports and sound previews.").foregroundStyle(colors.secondaryText)
                Button("Choose Keyframe folder…") { studio.chooseFolder(cloud: true) }
                    .buttonStyle(MacButtonStyle(colors))
            }
            Divider()
            StudioCaption("Nearby", colors)
            if paired {
                Label("Paired with this iPad", systemImage: "checkmark.circle").foregroundStyle(colors.success)
                Button("Get iPad report") { Task { await studio.requestReport() } }
                    .buttonStyle(MacButtonStyle(colors)).disabled(studio.refreshing)
                    .help("Get the iPad’s plug-ins, channels and receipts without sending setlists. Requires Keyframe 1.2 on iPad.")
                Button("Send nearby…") {
                    guard let id = studio.tablet else { return }
                    destination = .nearby(id)
                    confirm = true
                }
                    .buttonStyle(MacButtonStyle(colors, .primary)).disabled(!canSend)
            }
            if paired {
                DisclosureGroup("Pair another iPad") { pairing.padding(.top, 8) }
            } else { pairing }
            Divider()
            Text("Send includes every saved setlist. A receipt confirms the version received. Rehearse with your interface before performing.")
                .panelFont(.callout).foregroundStyle(colors.secondaryText)
        }
    }

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("On the iPad, choose Mac setlists → Pair a Mac. Enter the four characters here.")
                .foregroundStyle(colors.secondaryText)
            HStack {
                TextField("Code", text: $code).macField(colors).font(TEFonts.mono(14)).accessibilityLabel("Pairing code")
                Button("Pair") {
                    let value = code
                    code = ""
                    Task { await studio.pair(value) }
                }.buttonStyle(MacButtonStyle(colors)).disabled((try? PairingCode(code)) == nil)
            }
        }
    }
}

struct StudioReport: View {
    let draft: StudioDraft
    let device: DeviceInventory?
    let dirty: Bool
    let colors: ThemeColors
    let showSong: (UUID) -> Void

    private func commonWarnings(_ songs: [Readiness.SongReport]) -> [String] {
        guard songs.count > 1, let first = songs.first else { return [] }
        return first.warnings.filter { note in songs.dropFirst().allSatisfy { $0.warnings.contains(note) } }
    }

    var body: some View {
        let check = draft.check(on: device, unsaved: dirty)
        let receipt = device?.receipts?.first { $0.setlistID == draft.id }
        let complete = check.delivery == .upToDate
        let shared = commonWarnings(check.songs)
        VStack(alignment: .leading, spacing: 10) {
            if !dirty {
                Label(status(check.delivery), systemImage: complete ? "checkmark.circle.fill" : "clock")
                    .panelFont(.headline).foregroundStyle(complete ? colors.success : colors.secondaryText)
                if let receipt, complete {
                    Text("Open “\(receipt.sessionName)” · received \(receipt.receivedAt.formatted(date: .abbreviated, time: .shortened))")
                        .textSelection(.enabled)
                }
            }
            issues(check.problems, color: colors.error)
            issues(check.warnings, color: colors.warning)
            if !shared.isEmpty {
                StudioCaption("Across this set", colors)
                issues(shared, color: colors.warning)
            }
            Divider()
            StudioCaption("Song checks", colors)
            ForEach(check.songs.indices, id: \.self) { i in
                let result = check.songs[i], entry = draft.entries[i]
                let warnings = result.warnings.filter { !shared.contains($0) }
                    + ((entry.song.elements ?? []).isEmpty ? ["No assigned layers. Check the iPad’s existing mix."] : [])
                let clean = result.problems.isEmpty && warnings.isEmpty && device != nil
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: clean ? "checkmark.circle" : "exclamationmark.circle")
                            .foregroundStyle(clean ? colors.success : result.problems.isEmpty ? colors.warning : colors.error)
                            .accessibilityLabel(clean ? "Checks passed" : "Review")
                        Button(entry.title) { showSong(entry.id) }
                            .buttonStyle(.plain).panelFont(.headline)
                            .accessibilityLabel("Open \(entry.title) in Studio")
                            .help("Return to \(entry.title) in the editor")
                        Spacer()
                        Text(entry.soundingKey?.name ?? "—").monospacedDigit()
                        Text((entry.tempo?.formatted() ?? "—") + " BPM").monospacedDigit()
                    }
                    issues(result.problems, color: colors.error)
                    issues(warnings, color: colors.warning)
                }.accessibilityElement(children: .contain)
                Divider()
            }
        }
    }

    private func issues(_ messages: [String], color: Color) -> some View {
        ForEach(messages.indices, id: \.self) { i in
            Text(messages[i]).foregroundStyle(color).textSelection(.enabled)
        }
    }

    private func status(_ state: Readiness.Delivery) -> String {
        switch state {
        case .upToDate: "Current version received"
        case .notReceived: "No receipt for this setlist"
        case .outdated: "iPad has an older version"
        case .deleted: "Session removed on iPad"
        }
    }
}
