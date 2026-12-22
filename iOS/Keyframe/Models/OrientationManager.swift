import SwiftUI
import UIKit

/// Keeps the screen in one orientation
@Observable
@MainActor
final class OrientationManager {

    // MARK: - Singleton

    static let shared = OrientationManager()

    // MARK: - Observable Properties

    /// Lock orientation when true
    var isOrientationLocked: Bool = false {
        didSet {
            applyOrientationLock()
            saveSettings()
        }
    }

    /// The locked orientation (portrait or landscape)
    var lockedOrientation: LockedOrientation = .portrait {
        didSet {
            if isOrientationLocked {
                applyOrientationLock()
            }
            saveSettings()
        }
    }

    // MARK: - Persistence

    @ObservationIgnored private let orientationLockKey = "ios.orientationLocked"
    @ObservationIgnored private let lockedOrientationKey = "ios.lockedOrientation"

    // MARK: - Initialization

    private init() {
        let defaults = UserDefaults.standard

        // Load orientation lock settings
        let savedIsLocked = defaults.bool(forKey: orientationLockKey)
        var savedLockedOrientation: LockedOrientation = .portrait
        if let savedOrientationString = defaults.string(forKey: lockedOrientationKey),
           let orientation = LockedOrientation(rawValue: savedOrientationString) {
            savedLockedOrientation = orientation
        }
        
        // Set AppDelegate lock immediately (before didSet triggers)
        if savedIsLocked {
            let mask: UIInterfaceOrientationMask = savedLockedOrientation == .portrait ? .portrait : .landscape
            AppDelegate.orientationLock = mask
        }
        
        // Now set properties (this will call didSet but AppDelegate is already configured)
        isOrientationLocked = savedIsLocked
        lockedOrientation = savedLockedOrientation

        // Apply on init (delayed to ensure windows exist)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            if self?.isOrientationLocked == true {
                self?.applyOrientationLock()
            }
        }
    }

    // MARK: - Orientation Lock

    private func applyOrientationLock() {
        DispatchQueue.main.async {
            if self.isOrientationLocked {
                let mask: UIInterfaceOrientationMask = self.lockedOrientation == .portrait ? .portrait : .landscape
                AppDelegate.orientationLock = mask
                if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
                }
            } else {
                AppDelegate.orientationLock = .all
                if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                    windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .all))
                }
            }
        }
    }

    private func saveSettings() {
        let defaults = UserDefaults.standard
        defaults.set(isOrientationLocked, forKey: orientationLockKey)
        defaults.set(lockedOrientation.rawValue, forKey: lockedOrientationKey)
    }
}

// MARK: - Locked Orientation Enum

enum LockedOrientation: String, CaseIterable {
    case portrait = "Portrait"
    case landscape = "Landscape"

    var displayName: String { rawValue.uppercased() }

    var icon: String {
        switch self {
        case .portrait: return "iphone"
        case .landscape: return "iphone.landscape"
        }
    }
}
