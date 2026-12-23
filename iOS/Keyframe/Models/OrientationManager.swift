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

    private(set) var lockUnavailable = false

    // MARK: - Persistence

    @ObservationIgnored private let orientationLockKey = "ios.orientationLocked"
    @ObservationIgnored private let lockedOrientationKey = "ios.lockedOrientation"

    // MARK: - Initialization

    private init() {
        let defaults = KeyframeApp.preferences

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

    }

    // MARK: - Orientation Lock

    func restoreLock() {
        if isOrientationLocked { applyOrientationLock() }
    }

    private func applyOrientationLock() {
        lockUnavailable = false
        let mask: UIInterfaceOrientationMask = isOrientationLocked
            ? (lockedOrientation == .portrait ? .portrait : .landscape) : .all
        AppDelegate.orientationLock = mask

        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        var controller = scene.keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsUpdateOfSupportedInterfaceOrientations()
            controller = current.presentedViewController
        }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { [weak self] _ in
            guard let self, self.isOrientationLocked, AppDelegate.orientationLock == mask else { return }
            self.lockUnavailable = true
        }
    }

    private func saveSettings() {
        let defaults = KeyframeApp.preferences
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
