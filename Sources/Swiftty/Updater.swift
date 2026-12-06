import Foundation
import Observation
import Sparkle

/// In-app updates from Swiftty's GitHub releases, via Sparkle.
///
/// The feed (appcast.xml) is attached to the latest GitHub release, and every
/// update is checked against the EdDSA public key in Info.plist before it's installed.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    /// Updates work in builds that carry a feed and a public key (release builds).
    let isAvailable: Bool
    private(set) var canCheckForUpdates = false

    // Sparkle keeps these two settings (in the app's defaults) and may change them itself
    // (it asks once whether to check automatically). They are held here as well, following
    // Sparkle's, so that views can bind to them.
    var automaticallyChecks = false {
        didSet {
            if let updater = controller?.updater, updater.automaticallyChecksForUpdates != automaticallyChecks {
                updater.automaticallyChecksForUpdates = automaticallyChecks
            }
        }
    }

    var automaticallyDownloads = false {
        didSet {
            if let updater = controller?.updater, updater.automaticallyDownloadsUpdates != automaticallyDownloads {
                updater.automaticallyDownloadsUpdates = automaticallyDownloads
            }
        }
    }

    private init() {
        let info = Bundle.main.infoDictionary ?? [:]
        let configured = info["SUFeedURL"] != nil && info["SUPublicEDKey"] != nil
        #if DEBUG
        isAvailable = false
        #else
        isAvailable = configured
        #endif
        guard isAvailable else {
            controller = nil
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecks = updater.automaticallyChecksForUpdates
        automaticallyDownloads = updater.automaticallyDownloadsUpdates
        observations = [
            updater.observe(\.canCheckForUpdates) { [weak self] _, _ in Task { @MainActor in self?.followSparkle() } },
            updater.observe(\.automaticallyChecksForUpdates) { [weak self] _, _ in Task { @MainActor in self?.followSparkle() } },
            updater.observe(\.automaticallyDownloadsUpdates) { [weak self] _, _ in Task { @MainActor in self?.followSparkle() } },
        ]
    }

    /// Something changed at Sparkle's end: take its values as they are now.
    private func followSparkle() {
        guard let updater = controller?.updater else { return }
        if canCheckForUpdates != updater.canCheckForUpdates { canCheckForUpdates = updater.canCheckForUpdates }
        if automaticallyChecks != updater.automaticallyChecksForUpdates { automaticallyChecks = updater.automaticallyChecksForUpdates }
        if automaticallyDownloads != updater.automaticallyDownloadsUpdates { automaticallyDownloads = updater.automaticallyDownloadsUpdates }
    }

    /// Start looking for updates, on Sparkle's schedule. Called once, when the app has launched.
    func start() {
        controller?.startUpdater()
    }

    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
