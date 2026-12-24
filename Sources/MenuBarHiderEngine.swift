import AppKit
import CoreGraphics
import Foundation
import ServiceManagement
import notify

struct OverrideClient: Identifiable, Hashable {
    let id: String
    let displayName: String
    let isHidden: Bool
}

private final class LibAccessibilityBridge {
    typealias GetHiddenFn = @convention(c) (CFString) -> Bool
    typealias SetHiddenFn = @convention(c) (CFString, Bool) -> Bool

    private let handle: UnsafeMutableRawPointer?
    private let getHiddenFn: GetHiddenFn?
    private let setHiddenFn: SetHiddenFn?

    static let shared = LibAccessibilityBridge()

    private init() {
        let h = dlopen("/usr/lib/libAccessibility.dylib", RTLD_LAZY)
        self.handle = h
        if let h {
            if let sym = dlsym(h, "_AXAPIUsageLiveActivityHiddenForClient") {
                self.getHiddenFn = unsafeBitCast(sym, to: GetHiddenFn.self)
            } else {
                self.getHiddenFn = nil
            }
            if let sym = dlsym(h, "_AXAPIUsageSetLiveActivityHiddenForClient") {
                self.setHiddenFn = unsafeBitCast(sym, to: SetHiddenFn.self)
            } else {
                self.setHiddenFn = nil
            }
        } else {
            self.getHiddenFn = nil
            self.setHiddenFn = nil
        }
    }

    var isAvailable: Bool {
        getHiddenFn != nil && setHiddenFn != nil
    }

    func isClientHidden(_ clientID: String) -> Bool {
        if let fn = getHiddenFn {
            return fn(clientID as CFString)
        }
        let domain = "com.apple.universalaccess" as CFString
        CFPreferencesAppSynchronize(domain)
        if let hidden = CFPreferencesCopyValue(
            "APIUsageLiveActivityHiddenClients" as CFString,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String] {
            return hidden.contains(clientID)
        }
        return false
    }

    @discardableResult
    func setClientHidden(_ clientID: String, hidden: Bool) -> Bool {
        if let fn = setHiddenFn {
            return fn(clientID as CFString, hidden)
        }
        let domain = "com.apple.universalaccess" as CFString
        let key = "APIUsageLiveActivityHiddenClients" as CFString
        CFPreferencesAppSynchronize(domain)
        var current = (CFPreferencesCopyValue(
            key,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String]) ?? []

        if hidden {
            if !current.contains(clientID) {
                current.append(clientID)
            }
        } else {
            current.removeAll { $0 == clientID }
        }

        CFPreferencesSetValue(key, current as CFArray, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        let ok = CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        notify_post("com.apple.accessibility.api-usage.live-activity-hidden-clients.changed")
        return ok
    }
}

@MainActor
final class MenuBarHiderEngine: ObservableObject {
    private enum PrefKey {
        static let hideProtectionOverride = "QuietBar.HideProtectionOverride"
        static let hideNowPlaying = "QuietBar.HideNowPlaying"
        static let managedHiddenClients = "QuietBar.ManagedHiddenClients"
    }

    private enum Constants {
        static let universalAccessDomain = "com.apple.universalaccess" as CFString
        static let displayInUseStateKey = "DisplayInUseState" as CFString
        static let hiddenClientsKey = "APIUsageLiveActivityHiddenClients" as CFString
        static let liveActivitiesDomain = "com.apple.liveactivitiesd" as CFString
        static let appAuthorizationRecordsKey = "AppAuthorizationRecords" as CFString
        static let mediaRemoteServiceID = "com.apple.MediaRemoteUIService"
        static let axVisualSupportBundleID = "com.apple.accessibility.AXVisualSupportAgent"
        static let trackedApplicationsKey = "trackedApplications" as CFString
    }

    @Published var hideProtectionOverride: Bool {
        didSet {
            UserDefaults.standard.set(hideProtectionOverride, forKey: PrefKey.hideProtectionOverride)
            guard !suppressDidSet else { return }
            applyProtectionOverrideSetting(forceFlip: true)
        }
    }

    @Published var hideNowPlaying: Bool {
        didSet {
            UserDefaults.standard.set(hideNowPlaying, forKey: PrefKey.hideNowPlaying)
            guard !suppressDidSet else { return }
            applyNowPlayingSetting(forceRestartDaemon: true)
        }
    }

    @Published var launchAtLogin: Bool = false
    @Published var showScopedPermissions: Bool = false
    @Published private(set) var detectedOverrideClients: [OverrideClient] = []
    @Published private(set) var hasUniversalAccessWrite: Bool = false
    @Published private(set) var hasControlCenterAccess: Bool = false
    @Published private(set) var hasLiveActivitiesWrite: Bool = true
    @Published private(set) var nowPlayingHiddenInSystem: Bool = false
    @Published private(set) var fallbackIconHiddenInSystem: Bool = false
    @Published private(set) var statusNote: String?

    let permissions = PermissionsManager()

    private var suppressDidSet = false
    private var isStarted = false
    private var isScreenLocked = false
    private var controlCenterSelfWriteUntil: Date = .distantPast
    private var pendingFlipWorkItem: DispatchWorkItem?
    private var pendingDelayedFlipWorkItem: DispatchWorkItem?
    private var wakeRecoveryWorkItem: DispatchWorkItem?
    private var debounceSweepWorkItem: DispatchWorkItem?
    private var debounceControlCenterWorkItem: DispatchWorkItem?
    private var periodicTimer: DispatchSourceTimer?
    private var permissionPollTimer: DispatchSourceTimer?
    private var permissionPollTicksRemaining: Int = 0
    private var controlCenterVnodeSource: DispatchSourceFileSystemObject?
    private var controlCenterDirFD: Int32 = -1
    private var eventTapNotifyToken: Int32 = NOTIFY_TOKEN_INVALID
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []

    init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: PrefKey.hideProtectionOverride) == nil {
            defaults.set(true, forKey: PrefKey.hideProtectionOverride)
        }
        if defaults.object(forKey: PrefKey.hideNowPlaying) == nil {
            defaults.set(true, forKey: PrefKey.hideNowPlaying)
        }

        self.suppressDidSet = true
        self.hideProtectionOverride = defaults.bool(forKey: PrefKey.hideProtectionOverride)
        self.hideNowPlaying = defaults.bool(forKey: PrefKey.hideNowPlaying)
        self.suppressDidSet = false
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true

        permissions.restoreStoredBookmarks()
        refreshState()
        installWatchers()

        // Apply enabled settings immediately if permissions are already available.
        if hideNowPlaying && hasLiveActivitiesWrite {
            applyNowPlayingSetting(forceRestartDaemon: !nowPlayingHiddenInSystem)
        }
        if hideProtectionOverride && (hasUniversalAccessWrite || hasControlCenterAccess) {
            applyProtectionOverrideSetting(forceFlip: true)
        }
    }

    func stop() {
        guard isStarted else { return }
        isStarted = false

        pendingFlipWorkItem?.cancel()
        pendingDelayedFlipWorkItem?.cancel()
        wakeRecoveryWorkItem?.cancel()
        debounceSweepWorkItem?.cancel()
        debounceControlCenterWorkItem?.cancel()

        periodicTimer?.cancel()
        periodicTimer = nil
        stopPermissionPolling()

        controlCenterVnodeSource?.cancel()
        controlCenterVnodeSource = nil
        if controlCenterDirFD >= 0 {
            close(controlCenterDirFD)
            controlCenterDirFD = -1
        }

        if eventTapNotifyToken != NOTIFY_TOKEN_INVALID {
            notify_cancel(eventTapNotifyToken)
            eventTapNotifyToken = NOTIFY_TOKEN_INVALID
        }

        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()

        for obs in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
        distributedObservers.removeAll()

        permissions.releaseBookmarks()
    }

    // MARK: - User Actions

    func openFullDiskAccessSettings() {
        permissions.openFullDiskAccessSettings()
        statusNote = L10n.tr("status.fullDiskAccessOpened")
        startPermissionPolling()
    }

    private func startPermissionPolling() {
        stopPermissionPolling()
        permissionPollTicksRemaining = 80 // ~2 minutes at 1.5s interval
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.permissionPollTicksRemaining -= 1
            let hadUA = self.hasUniversalAccessWrite
            let hadCC = self.hasControlCenterAccess
            self.refreshState()

            let gainedNewAccess = (!hadUA && self.hasUniversalAccessWrite) || (!hadCC && self.hasControlCenterAccess)
            if gainedNewAccess && self.hideProtectionOverride {
                self.applyProtectionOverrideSetting(forceFlip: true)
            }

            let allSatisfied = (!self.hideProtectionOverride || (self.hasUniversalAccessWrite && self.hasControlCenterAccess))
                && (!self.hideNowPlaying || self.hasLiveActivitiesWrite)
            if allSatisfied {
                self.statusNote = L10n.tr("status.permissionsGranted")
                self.stopPermissionPolling()
            } else if self.permissionPollTicksRemaining <= 0 {
                self.stopPermissionPolling()
            }
        }
        timer.resume()
        permissionPollTimer = timer
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.cancel()
        permissionPollTimer = nil
        permissionPollTicksRemaining = 0
    }

    func grantUniversalAccess() {
        switch permissions.requestUniversalAccessPermission() {
        case .granted:
            refreshState()
            if hideProtectionOverride {
                applyProtectionOverrideSetting(forceFlip: true)
            }
            statusNote = L10n.tr("status.universalAccessGranted")
        case .cancelled:
            refreshState()
        case .deniedAfterSelection(let target):
            refreshState()
            statusNote = L10n.tr("status.writeDeniedFormat", target)
        }
    }

    func grantControlCenterAccess() {
        switch permissions.requestControlCenterPermission() {
        case .granted:
            refreshState()
            installControlCenterWatcherIfNeeded()
            if hideProtectionOverride {
                applyProtectionOverrideSetting(forceFlip: true)
            }
            statusNote = L10n.tr("status.controlCenterGranted")
        case .cancelled:
            refreshState()
        case .deniedAfterSelection(let target):
            refreshState()
            statusNote = L10n.tr("status.accessDeniedFormat", target)
        }
    }

    func grantLiveActivitiesAccess() {
        switch permissions.requestLiveActivitiesPermission() {
        case .granted:
            refreshState()
            if hideNowPlaying {
                applyNowPlayingSetting(forceRestartDaemon: true)
            }
            statusNote = L10n.tr("status.nowPlayingGranted")
        case .cancelled:
            refreshState()
        case .deniedAfterSelection(let target):
            refreshState()
            statusNote = L10n.tr("status.writeDeniedFormat", target)
        }
    }

    func reapplyAll() {
        refreshState()
        if hideProtectionOverride {
            applyProtectionOverrideSetting(forceFlip: true)
        }
        if hideNowPlaying {
            applyNowPlayingSetting(forceRestartDaemon: true)
        }
        statusNote = L10n.tr("status.reapplied")
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            statusNote = L10n.tr("status.launchAtLoginFailedFormat", error.localizedDescription)
        }
    }

    func restoreMacOSDefaults() {
        suppressDidSet = true
        hideProtectionOverride = false
        hideNowPlaying = false
        suppressDidSet = false

        // 1. Restore Now Playing Live Activity
        if permissions.canWriteLiveActivities() {
            _ = setNowPlayingLiveActivityAllowed(true)
            _ = qb_terminate_user_daemon("liveactivitiesd", true)
        }

        // 2. Restore Protection Override Live Activities
        if permissions.canWriteUniversalAccess() {
            let clientsToRestore = Set(managedHiddenClients()).union(detectedOverrideClients.map(\.id))
            for id in clientsToRestore {
                _ = LibAccessibilityBridge.shared.setClientHidden(id, hidden: false)
            }
            saveManagedHiddenClients([])
        }

        // 3. Remove our Control Center trackedApplications disallow entry
        if permissions.canAccessControlCenter() {
            pendingFlipWorkItem?.cancel()
            pendingDelayedFlipWorkItem?.cancel()
            _ = mutateControlCenterTrackedApp(bundleID: Constants.axVisualSupportBundleID, operation: .removeIfDisallowed)
        }

        refreshState()
        statusNote = L10n.tr("status.restoredDefaults")
    }

    func refreshState() {
        hasUniversalAccessWrite = permissions.canWriteUniversalAccess()
        hasControlCenterAccess = permissions.canAccessControlCenter()
        hasLiveActivitiesWrite = permissions.canWriteLiveActivities()
        launchAtLogin = (SMAppService.mainApp.status == .enabled)

        detectedOverrideClients = readDetectedOverrideClients()
        nowPlayingHiddenInSystem = (readNowPlayingLiveActivityAllowed() == false)
        fallbackIconHiddenInSystem = hasControlCenterAccess ? isAXVisualSupportDisallowedInControlCenter() : false

        if hasControlCenterAccess {
            installControlCenterWatcherIfNeeded()
        }
    }

    // MARK: - Protection Override Implementation

    private func applyProtectionOverrideSetting(forceFlip: Bool) {
        refreshState()
        if hideProtectionOverride {
            var hidNewClients = false
            if hasUniversalAccessWrite {
                hidNewClients = hideAllDetectedOverrideLiveActivities()
            }
            if hasControlCenterAccess {
                enforceControlCenterFallbackHidden(forceFlip: forceFlip)
                if hidNewClients {
                    // AXVisualSupportAgent may create/re-show its fallback icon shortly after a Live Activity is hidden.
                    scheduleDelayedControlCenterFlip(delay: 0.8)
                }
            }
        } else {
            pendingFlipWorkItem?.cancel()
            pendingDelayedFlipWorkItem?.cancel()
            if hasUniversalAccessWrite {
                let toRestore = Set(managedHiddenClients()).union(detectedOverrideClients.map(\.id))
                for id in toRestore {
                    _ = LibAccessibilityBridge.shared.setClientHidden(id, hidden: false)
                }
                saveManagedHiddenClients([])
            }
            if hasControlCenterAccess {
                _ = mutateControlCenterTrackedApp(bundleID: Constants.axVisualSupportBundleID, operation: .removeIfDisallowed)
            }
        }
        refreshState()
    }

    @discardableResult
    private func hideAllDetectedOverrideLiveActivities() -> Bool {
        let clients = readDetectedOverrideClients()
        var managed = Set(managedHiddenClients())
        var hidAny = false
        for client in clients where !client.isHidden {
            if LibAccessibilityBridge.shared.setClientHidden(client.id, hidden: true) {
                managed.insert(client.id)
                hidAny = true
            }
        }
        saveManagedHiddenClients(Array(managed))
        return hidAny
    }

    private func scheduleDelayedControlCenterFlip(delay: TimeInterval) {
        pendingDelayedFlipWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isScreenLocked, self.hideProtectionOverride, self.permissions.canAccessControlCenter() else { return }
            self.enforceControlCenterFallbackHidden(forceFlip: true)
        }
        pendingDelayedFlipWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func enforceControlCenterFallbackHidden(forceFlip: Bool) {
        guard permissions.canAccessControlCenter() else { return }
        pendingFlipWorkItem?.cancel()

        let alreadyDisallowed = isAXVisualSupportDisallowedInControlCenter()
        if !alreadyDisallowed {
            // Live transition from allowed/absent -> disallowed unregisters the fallback icon cleanly.
            _ = mutateControlCenterTrackedApp(bundleID: Constants.axVisualSupportBundleID, operation: .disallow)
            fallbackIconHiddenInSystem = isAXVisualSupportDisallowedInControlCenter()
            return
        }

        if forceFlip {
            // macOS MenuBarAgent only drops an already-recreated icon on a live true -> false edge.
            _ = mutateControlCenterTrackedApp(bundleID: Constants.axVisualSupportBundleID, operation: .allow)
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.hideProtectionOverride, self.permissions.canAccessControlCenter() else { return }
                _ = self.mutateControlCenterTrackedApp(bundleID: Constants.axVisualSupportBundleID, operation: .disallow)
                self.refreshState()
            }
            pendingFlipWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }
    }

    private func readDetectedOverrideClients() -> [OverrideClient] {
        CFPreferencesAppSynchronize(Constants.universalAccessDomain)
        var namesByID: [String: String] = [:]

        if let rawData = CFPreferencesCopyValue(
            Constants.displayInUseStateKey,
            Constants.universalAccessDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Data,
           let plist = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String: Any],
           let entries = plist["clients"] as? [[String: Any]] {
            for entry in entries {
                guard let clientDict = entry["client"] as? [String: Any],
                      let rawIdentity = clientDict["identityKey"] as? String else { continue }
                let id = normalizeClientIdentity(rawIdentity)
                guard !id.isEmpty else { continue }
                let name = (clientDict["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? friendlyName(for: id)
                namesByID[id] = name
            }
        }

        if let hiddenIDs = CFPreferencesCopyValue(
            Constants.hiddenClientsKey,
            Constants.universalAccessDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String] {
            for id in hiddenIDs where !id.isEmpty {
                if namesByID[id] == nil {
                    namesByID[id] = friendlyName(for: id)
                }
            }
        }

        return namesByID
            .map { id, name in
                OverrideClient(
                    id: id,
                    displayName: name,
                    isHidden: LibAccessibilityBridge.shared.isClientHidden(id)
                )
            }
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func normalizeClientIdentity(_ raw: String) -> String {
        if raw.hasPrefix("bundle:") {
            return String(raw.dropFirst("bundle:".count))
        }
        if raw.hasPrefix("path:") {
            return String(raw.dropFirst("path:".count))
        }
        return raw
    }

    private func friendlyName(for clientID: String) -> String {
        if clientID.hasPrefix("/") {
            return URL(fileURLWithPath: clientID).lastPathComponent
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: clientID) {
            return appURL.deletingPathExtension().lastPathComponent
        }
        return clientID
    }

    private func managedHiddenClients() -> [String] {
        UserDefaults.standard.stringArray(forKey: PrefKey.managedHiddenClients) ?? []
    }

    private func saveManagedHiddenClients(_ ids: [String]) {
        UserDefaults.standard.set(Array(Set(ids)).sorted(), forKey: PrefKey.managedHiddenClients)
    }

    // MARK: - Control Center `trackedApplications` Binary Plist

    private enum TrackedAppOp {
        case disallow
        case allow
        case removeIfDisallowed
    }

    private func readControlCenterTrackedAppsData() -> Data? {
        let domain = PermissionsManager.controlCenterDomainPath as CFString
        CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(
            Constants.trackedApplicationsKey,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? Data
    }

    private func isAXVisualSupportDisallowedInControlCenter() -> Bool {
        guard let data = readControlCenterTrackedAppsData(),
              let arr = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [Any] else {
            return false
        }
        var idx = 0
        while idx + 1 < arr.count {
            if trackedAppBundleID(from: arr[idx]) == Constants.axVisualSupportBundleID {
                if let valDict = arr[idx + 1] as? [String: Any],
                   let allowed = valDict["isAllowed"] as? Bool {
                    return !allowed
                }
                return false
            }
            idx += 2
        }
        return false
    }

    @discardableResult
    private func mutateControlCenterTrackedApp(bundleID: String, operation: TrackedAppOp) -> Bool {
        guard permissions.canAccessControlCenter() else { return false }

        var arr: [Any] = []
        if let rawData = readControlCenterTrackedAppsData(), !rawData.isEmpty {
            guard let parsed = try? PropertyListSerialization.propertyList(
                from: rawData,
                options: .mutableContainers,
                format: nil
            ) as? [Any], parsed.count % 2 == 0 else {
                return false
            }
            arr = parsed
        }

        var existingIndex: Int?
        var idx = 0
        while idx + 1 < arr.count {
            if trackedAppBundleID(from: arr[idx]) == bundleID {
                existingIndex = idx
                break
            }
            idx += 2
        }

        let keyDict: [String: Any] = ["bundle": ["_0": bundleID]]
        var changed = false

        switch operation {
        case .removeIfDisallowed:
            if let existingIndex {
                if let valDict = arr[existingIndex + 1] as? [String: Any],
                   let allowed = valDict["isAllowed"] as? Bool,
                   allowed == false {
                    arr.remove(at: existingIndex + 1)
                    arr.remove(at: existingIndex)
                    changed = true
                }
            }

        case .disallow, .allow:
            let desiredAllowed = (operation == .allow)
            if let existingIndex {
                if var valDict = arr[existingIndex + 1] as? [String: Any] {
                    if (valDict["isAllowed"] as? Bool) != desiredAllowed {
                        valDict["isAllowed"] = desiredAllowed
                        arr[existingIndex + 1] = valDict
                        changed = true
                    }
                } else {
                    arr[existingIndex + 1] = [
                        "isAllowed": desiredAllowed,
                        "location": keyDict,
                        "menuItemLocations": [keyDict]
                    ] as [String: Any]
                    changed = true
                }
            } else {
                let valDict: [String: Any] = [
                    "isAllowed": desiredAllowed,
                    "location": keyDict,
                    "menuItemLocations": [keyDict]
                ]
                arr.insert(valDict, at: 0)
                arr.insert(keyDict, at: 0)
                changed = true
            }
        }

        guard changed else { return true }
        guard let encoded = try? PropertyListSerialization.data(
            fromPropertyList: arr,
            format: .binary,
            options: 0
        ) else {
            return false
        }

        controlCenterSelfWriteUntil = Date().addingTimeInterval(0.6)
        let domain = PermissionsManager.controlCenterDomainPath as CFString
        CFPreferencesSetValue(
            Constants.trackedApplicationsKey,
            encoded as CFData,
            domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    private func trackedAppBundleID(from keyObj: Any) -> String? {
        guard let dict = keyObj as? [String: Any],
              let bundle = dict["bundle"] as? [String: Any],
              let id = bundle["_0"] as? String else {
            return nil
        }
        return id
    }

    // MARK: - Now Playing Live Activity Implementation

    private func applyNowPlayingSetting(forceRestartDaemon: Bool) {
        guard permissions.canWriteLiveActivities() else {
            refreshState()
            return
        }
        let desiredAllowed = !hideNowPlaying
        let currentAllowed = readNowPlayingLiveActivityAllowed()
        let changed = (currentAllowed != desiredAllowed)

        if changed {
            _ = setNowPlayingLiveActivityAllowed(desiredAllowed)
        }
        if changed || forceRestartDaemon {
            _ = qb_terminate_user_daemon("liveactivitiesd", true)
        }
        refreshState()
    }

    private func readNowPlayingLiveActivityAllowed() -> Bool? {
        CFPreferencesSynchronize(Constants.liveActivitiesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard let records = CFPreferencesCopyValue(
            Constants.appAuthorizationRecordsKey,
            Constants.liveActivitiesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String: Any] else {
            return nil
        }
        if let boolVal = records[Constants.mediaRemoteServiceID] as? Bool {
            return boolVal
        }
        if let numVal = records[Constants.mediaRemoteServiceID] as? NSNumber {
            return numVal.boolValue
        }
        return nil
    }

    @discardableResult
    private func setNowPlayingLiveActivityAllowed(_ allowed: Bool) -> Bool {
        CFPreferencesSynchronize(Constants.liveActivitiesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        var records = (CFPreferencesCopyValue(
            Constants.appAuthorizationRecordsKey,
            Constants.liveActivitiesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ) as? [String: Any]) ?? [:]

        records[Constants.mediaRemoteServiceID] = allowed
        CFPreferencesSetValue(
            Constants.appAuthorizationRecordsKey,
            records as CFDictionary,
            Constants.liveActivitiesDomain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        return CFPreferencesSynchronize(Constants.liveActivitiesDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    // MARK: - Event-Driven Watchdog

    private func installWatchers() {
        // 1. Event tap added (new app starts using Protection Override)
        notify_register_dispatch(
            "com.apple.coregraphics.eventTapAdded",
            &eventTapNotifyToken,
            DispatchQueue.main
        ) { [weak self] _ in
            self?.scheduleSweep(delay: 0.6)
        }

        // 2. App launches & wake from sleep
        let wsNC = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsNC.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] notification in
                let launchedBundleID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                Task { @MainActor in
                    guard let self else { return }
                    if launchedBundleID == Constants.axVisualSupportBundleID,
                       self.hideProtectionOverride,
                       self.permissions.canAccessControlCenter() {
                        self.scheduleDelayedControlCenterFlip(delay: 1.0)
                    } else {
                        self.scheduleSweep(delay: 1.0)
                    }
                }
            }
        )
        workspaceObservers.append(
            wsNC.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.isScreenLocked = false
                    self?.scheduleWakeRecovery()
                }
            }
        )

        workspaceObservers.append(
            wsNC.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.scheduleWakeRecovery()
                }
            }
        )

        // 3. Screen lock / unlock
        let distNC = DistributedNotificationCenter.default()
        distributedObservers.append(
            distNC.addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.isScreenLocked = true
                }
            }
        )
        distributedObservers.append(
            distNC.addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.isScreenLocked = false
                    self?.scheduleWakeRecovery()
                }
            }
        )

        // 4. Control Center preferences directory VNODE watcher
        installControlCenterWatcherIfNeeded()

        // 5. Low-power 30s safety sweep (skipped while screen is locked)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isScreenLocked else { return }
            self.performLightweightMaintenance()
        }
        timer.resume()
        periodicTimer = timer
    }

    private func installControlCenterWatcherIfNeeded() {
        guard controlCenterVnodeSource == nil, permissions.canAccessControlCenter() else { return }
        let dirPath = PermissionsManager.controlCenterPrefsDirURL.path
        let fd = open(dirPath, O_EVTONLY)
        guard fd >= 0 else { return }
        controlCenterDirFD = fd

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .attrib],
            queue: DispatchQueue.main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if Date() < self.controlCenterSelfWriteUntil { return }
            self.scheduleControlCenterCheck(delay: 0.4)
        }
        source.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.controlCenterDirFD >= 0 {
                close(self.controlCenterDirFD)
                self.controlCenterDirFD = -1
            }
        }
        source.resume()
        controlCenterVnodeSource = source
    }

    private func scheduleSweep(delay: TimeInterval) {
        debounceSweepWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isScreenLocked else { return }
            self.performLightweightMaintenance()
        }
        debounceSweepWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleControlCenterCheck(delay: TimeInterval) {
        debounceControlCenterWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.hideProtectionOverride, self.permissions.canAccessControlCenter() else { return }
            if !self.isAXVisualSupportDisallowedInControlCenter() {
                self.enforceControlCenterFallbackHidden(forceFlip: false)
                self.refreshState()
            }
        }
        debounceControlCenterWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func scheduleWakeRecovery() {
        // App launches and event taps queue ordinary sweeps during wake. They must
        // never cancel the forced transition needed for a recreated status item.
        wakeRecoveryWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isScreenLocked else { return }
            if self.hideProtectionOverride {
                self.applyProtectionOverrideSetting(forceFlip: true)
            } else {
                self.refreshState()
            }
            if self.hideNowPlaying && self.hasLiveActivitiesWrite && !self.nowPlayingHiddenInSystem {
                self.applyNowPlayingSetting(forceRestartDaemon: true)
            }
            self.refreshState()
        }
        wakeRecoveryWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: item)
    }

    private func performLightweightMaintenance() {
        refreshState()
        if hideProtectionOverride {
            var hidNewClients = false
            if hasUniversalAccessWrite && detectedOverrideClients.contains(where: { !$0.isHidden }) {
                hidNewClients = hideAllDetectedOverrideLiveActivities()
            }
            if hasControlCenterAccess {
                if !isAXVisualSupportDisallowedInControlCenter() {
                    enforceControlCenterFallbackHidden(forceFlip: false)
                } else if hidNewClients {
                    // Hiding a newly detected client's Live Activity can cause AXVisualSupportAgent
                    // to re-display the fallback status item until MenuBarAgent sees a fresh true -> false edge.
                    scheduleDelayedControlCenterFlip(delay: 0.8)
                }
            }
        }
        if hideNowPlaying && hasLiveActivitiesWrite && !nowPlayingHiddenInSystem {
            applyNowPlayingSetting(forceRestartDaemon: true)
        }
        refreshState()
    }
}
