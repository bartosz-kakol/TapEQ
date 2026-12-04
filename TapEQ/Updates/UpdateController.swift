//
//  UpdateController.swift
//  TapEQ
//
//  Updates through Sparkle. Once a day Sparkle reads appcast.xml from the
//  repository on GitHub (nothing else is sent) and compares the newest
//  entry's build number with this one. An update found that way is not put
//  in front of the user: TapEQ lives in the menu bar, so the menu shows an
//  "Update to TapEQ x.y…" item instead, and Sparkle's window opens only
//  when the user chooses it (or when TapEQ is already in front).
//
//  Installing quits TapEQ normally, so `applicationWillTerminate` destroys
//  the taps before the app is replaced.
//
//  The updater is not started in Debug builds (they would offer to replace
//  themselves with the released app), while the app hosts the unit tests,
//  or while `SUPublicEDKey` is still the placeholder (Sparkle would show an
//  error on every launch). "Updates and releases" in CLAUDE.md describes
//  the release side.
//

import AppKit
import Observation
import Sparkle

@MainActor
@Observable
final class UpdateController: NSObject {
    enum Availability: Equatable {
        case available
        /// The updater is not started, for the reason given.
        case unavailable(reason: String)
    }

    let availability: Availability

    /// The running version, as "1.2 (14)".
    let currentVersion: String

    /// False while a check or an update session is in progress.
    private(set) var canCheckForUpdates = false
    private(set) var automaticallyChecksForUpdates = false
    private(set) var automaticallyDownloadsUpdates = false
    /// Whether automatic downloads may be switched on at all: Sparkle ties
    /// this to automatic checks.
    private(set) var allowsAutomaticUpdates = false
    private(set) var lastUpdateCheckDate: Date?

    /// The version of an update that a scheduled check found and that the
    /// user has not looked at yet. The menu offers it while this is set.
    private(set) var pendingUpdateVersion: String?

    @ObservationIgnored private var controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    override init() {
        let info = Bundle.main.infoDictionary ?? [:]
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        availability = Self.availability(
            infoDictionary: info,
            isDebugBuild: isDebugBuild,
            isRunningTests: AppEnvironment.isRunningTests
        )
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        currentVersion = "\(short) (\(build))"
        super.init()
    }

    /// Starts Sparkle, if this build can update itself. Call once launch has
    /// finished.
    func start() {
        guard availability == .available, controller == nil else { return }
        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: nil,
            userDriverDelegate: self
        )
        self.controller = controller
        let updater = controller.updater
        // Sparkle changes these on the main thread.
        observations = [
            updater.observe(\.canCheckForUpdates) { [weak self] _, _ in self?.refreshOnMain() },
            updater.observe(\.automaticallyChecksForUpdates) { [weak self] _, _ in self?.refreshOnMain() },
            updater.observe(\.automaticallyDownloadsUpdates) { [weak self] _, _ in self?.refreshOnMain() },
            updater.observe(\.allowsAutomaticUpdates) { [weak self] _, _ in self?.refreshOnMain() },
            updater.observe(\.lastUpdateCheckDate) { [weak self] _, _ in self?.refreshOnMain() },
        ]
        controller.startUpdater()
        refresh()
    }

    /// Opens Sparkle's window and checks now. With an update already found,
    /// this brings it to the front.
    func checkForUpdates() {
        guard let controller, canCheckForUpdates || pendingUpdateVersion != nil else { return }
        // An app without a Dock icon would otherwise open the window behind
        // the app in front.
        NSApp.activate()
        controller.checkForUpdates(nil)
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
        refresh()
    }

    func setAutomaticallyDownloadsUpdates(_ enabled: Bool) {
        controller?.updater.automaticallyDownloadsUpdates = enabled
        refresh()
    }

    /// For the app menu's "Check for Updates…" item.
    @objc func checkForUpdates(_ sender: Any?) {
        checkForUpdates()
    }

    nonisolated private func refreshOnMain() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { refresh() }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.refresh() }
            }
        }
    }

    private func refresh() {
        guard let updater = controller?.updater else { return }
        canCheckForUpdates = updater.canCheckForUpdates
        automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
        automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
        allowsAutomaticUpdates = updater.allowsAutomaticUpdates
        lastUpdateCheckDate = updater.lastUpdateCheckDate
    }

    // MARK: Availability

    /// Whether this build may start the updater, and if not, why.
    nonisolated static func availability(infoDictionary info: [String: Any], isDebugBuild: Bool, isRunningTests: Bool) -> Availability {
        if isRunningTests {
            return .unavailable(reason: "Updates are off while TapEQ hosts the unit tests.")
        }
        if isDebugBuild {
            return .unavailable(reason: "Debug builds do not update themselves. Released builds check for updates.")
        }
        guard let feed = info["SUFeedURL"] as? String, let url = URL(string: feed), url.scheme == "https",
              !feed.contains("$(") else {
            return .unavailable(reason: "This build has no update feed.")
        }
        guard isValidPublicEDKey(info["SUPublicEDKey"] as? String) else {
            return .unavailable(reason: "This build has no update signing key.")
        }
        return .available
    }

    /// A real EdDSA public key is 32 bytes, base64-encoded. The placeholder
    /// that ships until the key is set up is not.
    nonisolated static func isValidPublicEDKey(_ key: String?) -> Bool {
        guard let key, let data = Data(base64Encoded: key) else { return false }
        return data.count == 32
    }
}

// MARK: - Gentle reminders

extension UpdateController: @preconcurrency SPUStandardUserDriverDelegate {
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        // Let Sparkle show it only when TapEQ would be in front anyway (for
        // example right after launch). Otherwise it waits in the menu.
        immediateFocus
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !state.userInitiated {
            pendingUpdateVersion = update.displayVersionString
        }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        pendingUpdateVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        pendingUpdateVersion = nil
    }
}

// MARK: - Menu validation

extension UpdateController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates(_:)) {
            return canCheckForUpdates || pendingUpdateVersion != nil
        }
        return true
    }
}
