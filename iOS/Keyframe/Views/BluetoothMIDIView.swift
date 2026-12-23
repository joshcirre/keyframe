import SwiftUI
import CoreAudioKit

/// Wrapper for iOS Bluetooth MIDI pairing (CABTMIDICentralViewController)
struct BluetoothMIDIView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            EditorHeader(title: "Bluetooth MIDI") { dismiss() }
            BluetoothMIDIViewControllerWrapper()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ThemeColors.setup.windowBackground)
        .preferredColorScheme(ThemeColors.setup.scheme)
        .onDisappear { MIDIEngine.shared.refreshDestinations() }
    }
}

// MARK: - UIKit Wrapper

struct BluetoothMIDIViewControllerWrapper: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> UINavigationController {
        let btViewController = CABTMIDICentralViewController()
        let navController = UINavigationController(rootViewController: btViewController)
        navController.navigationBar.isHidden = true
        return navController
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}
}

// MARK: - Preview

#Preview {
    BluetoothMIDIView()
}
