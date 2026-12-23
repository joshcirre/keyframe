// Standalone simulator helper. Do not add this file to the app or test bundle.
// CoreMIDI requires an audio app to publish an iOS virtual port.
#if targetEnvironment(simulator)
import CoreMIDI
import SwiftUI
import notify

@main
struct MIDIPeerApp: App {
    @State private var pedal = SoundcheckPedal()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 16) {
                Label("Soundcheck pedal", systemImage: "pianokeys").font(.title2.bold())
                Text(pedal.status)
                Divider()
                Label("Soundcheck rack", systemImage: "slider.horizontal.3").font(.title2.bold())
                Text(pedal.received.isEmpty ? "No messages" : pedal.received.joined(separator: "\n"))
                    .font(.body.monospaced())
                    .accessibilityIdentifier("rack.messages")
            }
            .frame(maxWidth: 420, alignment: .leading)
            .padding(24)
            .task { pedal.start() }
            .onChange(of: phase) { _, phase in
                if phase == .background { pedal.beginReadback() }
                if phase == .active { pedal.endReadback() }
            }
        }
    }
}

@MainActor @Observable
private final class SoundcheckPedal {
    private(set) var status = "Opening CoreMIDI…"
    private(set) var received: [String] = []
    private var client = MIDIClientRef()
    private var source = MIDIEndpointRef()
    private var destination = MIDIEndpointRef()
    private var task = UIBackgroundTaskIdentifier.invalid
    private var tokens: [Int32] = []

    func start() {
        guard client == 0 else { return }
        let env = ProcessInfo.processInfo.environment
        guard env["SIMULATOR_DEVICE_NAME"] == "Keyframe MIDI Check",
              let id = env["KEYFRAME_PEDAL_ID"], id.hasPrefix("com.keyframe.walkthrough.") else {
            status = "Launch from the Keyframe MIDI walkthrough."
            return
        }

        guard MIDIClientCreateWithBlock("Soundcheck" as CFString, &client, nil) == noErr,
              MIDISourceCreateWithProtocol(client, "Soundcheck pedal" as CFString, ._1_0, &source) == noErr else {
            status = "Couldn’t open the virtual pedal."
            return
        }
        let result = MIDIDestinationCreateWithProtocol(
            client, "Soundcheck rack" as CFString, ._1_0, &destination
        ) { [weak self] list, _ in
            for packet in list.unsafeSequence() {
                let data = UnsafeRawPointer(packet)
                    .advanced(by: MemoryLayout<MIDIEventPacket>.offset(of: \.words)!)
                    .assumingMemoryBound(to: UInt32.self)
                // Copy each word before CoreMIDI reclaims the packet.
                for index in 0..<Int(packet.pointee.wordCount) {
                    let word = data[index]
                    DispatchQueue.main.async { self?.receive(word) }
                }
            }
        }
        guard result == noErr else {
            status = "Couldn’t open the virtual rack."
            return
        }

        // Notifications only tell this process when to move the pedal. MIDI
        // travels through the system service in both directions.
        let events: [String: [UInt32]] = [
            "learn": [0x20B2_0B28],               // Channel 3, CC 11 = 40
            "move": [0x20B2_0B4B],                // Channel 3, CC 11 = 75
            "note": [0x2092_2464, 0x2082_2400]    // Channel 3, note 36 on and off
        ]
        for (name, words) in events {
            var token: Int32 = 0
            let result = notify_register_dispatch("\(id).\(name)", &token, .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.send(words) }
            }
            guard result == NOTIFY_STATUS_OK else {
                status = "Couldn’t listen for pedal events."
                return
            }
            tokens.append(token)
        }
        status = "Ready"
    }

    // A short background task covers the time the tester operates Keyframe.
    // Nothing opens the microphone or plays audio to keep this helper alive.
    func beginReadback() {
        guard task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Read the rack response") { [weak self] in
            self?.status = "Readback expired"
            self?.endReadback()
        }
    }

    func endReadback() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }

    private func send(_ words: [UInt32]) {
        let size = MemoryLayout<MIDIEventList>.size
        let list = UnsafeMutablePointer<MIDIEventList>.allocate(capacity: 1)
        defer { list.deallocate() }
        let packet = MIDIEventListInit(list, ._1_0)
        _ = MIDIEventListAdd(list, size, packet, 0, words.count, words)
        if MIDIReceivedEventList(source, list) != noErr { status = "Pedal failed to send" }
    }

    private func receive(_ word: UInt32) {
        let channel = ((word >> 16) & 15) + 1
        if word >> 20 == 0x20B {
            received.append("Channel \(channel) · CC \((word >> 8) & 127) = \(word & 127)")
        } else {
            received.append(String(word, radix: 16))
        }
    }
}
#endif
