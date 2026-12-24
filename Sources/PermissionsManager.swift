import AppKit
import Foundation

enum PermissionRequestResult: Equatable {
    case granted
    case cancelled
    case deniedAfterSelection(String)
}

@MainActor
final class TargetPathPanelDelegate: NSObject, NSOpenSavePanelDelegate {
    let allowedPath: String
    let expectsDirectory: Bool
    private weak var statusLabel: NSTextField?

    init(allowedPath: String, expectsDirectory: Bool) {
        self.allowedPath = Self.normalizedPath(URL(fileURLWithPath: allowedPath))
        self.expectsDirectory = expectsDirectory
    }

    static func normalizedPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    func makeAccessoryView() -> NSView {
        let abbreviated = (allowedPath as NSString).abbreviatingWithTildeInPath

        let pathField = NSTextField(labelWithString: abbreviated)
        pathField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        pathField.textColor = .secondaryLabelColor
        pathField.lineBreakMode = .byTruncatingMiddle
        pathField.isSelectable = true

        let revealButton = NSButton(title: L10n.tr("panel.revealInFinder"), target: self, action: #selector(revealInFinder(_:)))
        revealButton.controlSize = .small
        revealButton.setContentHuggingPriority(.required, for: .horizontal)

        let copyButton = NSButton(title: L10n.tr("panel.copyPath"), target: self, action: #selector(copyPath(_:)))
        copyButton.controlSize = .small
        copyButton.setContentHuggingPriority(.required, for: .horizontal)

        let topRow = NSStackView(views: [pathField, revealButton, copyButton])
        topRow.orientation = .horizontal
        topRow.alignment = .centerY
        topRow.spacing = 6

        let hintLabel = NSTextField(labelWithString: L10n.tr("panel.copyHint"))
        hintLabel.font = NSFont.systemFont(ofSize: 11)
        hintLabel.textColor = .tertiaryLabelColor
        self.statusLabel = hintLabel

        let container = NSStackView(views: [topRow, hintLabel])
        container.orientation = .vertical
        container.alignment = .leading
        container.spacing = 4
        container.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        container.translatesAutoresizingMaskIntoConstraints = false

        let wrapper = NSView(frame: NSRect(x: 0, y: 0, width: 460, height: 54))
        wrapper.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: wrapper.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: wrapper.trailingAnchor),
            container.topAnchor.constraint(equalTo: wrapper.topAnchor),
            container.bottomAnchor.constraint(equalTo: wrapper.bottomAnchor),
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 440)
        ])
        wrapper.layoutSubtreeIfNeeded()
        wrapper.frame.size = wrapper.fittingSize
        return wrapper
    }

    @objc func revealInFinder(_ sender: Any?) {
        let targetURL = URL(fileURLWithPath: allowedPath)
        NSWorkspace.shared.activateFileViewerSelecting([targetURL])
        statusLabel?.stringValue = L10n.tr("panel.revealedHint")
        statusLabel?.textColor = .controlAccentColor
    }

    @objc func copyPath(_ sender: Any?) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let abbreviated = (allowedPath as NSString).abbreviatingWithTildeInPath
        pb.setString(abbreviated, forType: .string)

        statusLabel?.stringValue = L10n.tr("panel.copiedHint")
        statusLabel?.textColor = .controlAccentColor
    }

    func panel(_ sender: Any, shouldEnable url: URL) -> Bool {
        let candidate = Self.normalizedPath(url)
        if candidate == allowedPath {
            return true
        }
        // Allow traversing ancestor directories to reach the exact target.
        let prefix = candidate.hasSuffix("/") ? candidate : candidate + "/"
        return allowedPath.hasPrefix(prefix)
    }

    func panel(_ sender: Any, validate url: URL) throws {
        let candidate = Self.normalizedPath(url)
        guard candidate == allowedPath else {
            let targetName = URL(fileURLWithPath: allowedPath).lastPathComponent
            let messageKey = expectsDirectory ? "panel.validate.folderFormat" : "panel.validate.fileFormat"
            let abbreviated = (allowedPath as NSString).abbreviatingWithTildeInPath
            throw NSError(
                domain: "com.massalinux.quietbar.permissions",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: L10n.tr(messageKey, targetName),
                    NSLocalizedRecoverySuggestionErrorKey: L10n.tr("panel.validate.recoveryFormat", abbreviated)
                ]
            )
        }
    }
}

@MainActor
final class PermissionsManager {
    private enum BookmarkKey {
        static let universalAccess = "QuietBar.UniversalAccessBookmark"
        static let controlCenter = "QuietBar.ControlCenterBookmark"
        static let liveActivities = "QuietBar.LiveActivitiesBookmark"
    }

    static let universalAccessPlistURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.universalaccess.plist")
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }()

    static let controlCenterPrefsDirURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.com.apple.controlcenter/Library/Preferences", isDirectory: true)
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }()

    static let controlCenterPlistURL: URL = {
        controlCenterPrefsDirURL
            .appendingPathComponent("group.com.apple.controlcenter.plist")
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }()

    static let controlCenterDomainPath: String = {
        controlCenterPrefsDirURL
            .appendingPathComponent("group.com.apple.controlcenter")
            .path
    }()

    static let liveActivitiesPlistURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/com.apple.liveactivitiesd.plist")
            .resolvingSymlinksInPath()
            .standardizedFileURL
    }()

    private var activeUniversalAccessURL: URL?
    private var activeControlCenterURL: URL?
    private var activeLiveActivitiesURL: URL?

    func restoreStoredBookmarks() {
        if activeUniversalAccessURL == nil {
            activeUniversalAccessURL = activateBookmark(forKey: BookmarkKey.universalAccess)
        }
        if activeControlCenterURL == nil {
            activeControlCenterURL = activateBookmark(forKey: BookmarkKey.controlCenter)
        }
        if activeLiveActivitiesURL == nil {
            activeLiveActivitiesURL = activateBookmark(forKey: BookmarkKey.liveActivities)
        }
    }

    func releaseBookmarks() {
        activeUniversalAccessURL?.stopAccessingSecurityScopedResource()
        activeUniversalAccessURL = nil
        activeControlCenterURL?.stopAccessingSecurityScopedResource()
        activeControlCenterURL = nil
        activeLiveActivitiesURL?.stopAccessingSecurityScopedResource()
        activeLiveActivitiesURL = nil
    }

    func canWriteUniversalAccess() -> Bool {
        qb_sandbox_can_write(Self.universalAccessPlistURL.path)
    }

    func canAccessControlCenter() -> Bool {
        let plistPath = Self.controlCenterPlistURL.path
        let checkPath = FileManager.default.fileExists(atPath: plistPath)
            ? plistPath
            : Self.controlCenterPrefsDirURL.path
        return qb_sandbox_can_read(checkPath) && qb_sandbox_can_write(checkPath)
    }

    func canWriteLiveActivities() -> Bool {
        qb_sandbox_can_write(Self.liveActivitiesPlistURL.path)
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    @discardableResult
    func requestUniversalAccessPermission() -> PermissionRequestResult {
        restoreStoredBookmarks()
        if canWriteUniversalAccess() { return .granted }

        let targetURL = Self.universalAccessPlistURL
        let delegate = TargetPathPanelDelegate(allowedPath: targetURL.path, expectsDirectory: false)
        let panel = makeOpenPanel(
            delegate: delegate,
            canChooseFiles: true,
            canChooseDirectories: false,
            directoryURL: targetURL.deletingLastPathComponent(),
            title: L10n.tr("panel.universalAccess.title"),
            message: L10n.tr("panel.universalAccess.message")
        )

        NSApp.activate(ignoringOtherApps: true)
        let response = withExtendedLifetime(delegate) {
            panel.runModal()
        }
        guard response == .OK,
              let picked = panel.url?.resolvingSymlinksInPath().standardizedFileURL,
              picked.path == targetURL.path else {
            return canWriteUniversalAccess() ? .granted : .cancelled
        }

        saveBookmark(for: picked, key: BookmarkKey.universalAccess)
        activeUniversalAccessURL?.stopAccessingSecurityScopedResource()
        _ = picked.startAccessingSecurityScopedResource()
        activeUniversalAccessURL = picked

        return canWriteUniversalAccess() ? .granted : .deniedAfterSelection(targetURL.lastPathComponent)
    }

    @discardableResult
    func requestControlCenterPermission() -> PermissionRequestResult {
        restoreStoredBookmarks()
        if canAccessControlCenter() { return .granted }

        // Probe first: reading inside the Group Container triggers macOS's native 1-click App Data prompt.
        NSApp.activate(ignoringOtherApps: true)
        _ = try? FileManager.default.contentsOfDirectory(atPath: Self.controlCenterPrefsDirURL.path)
        let fdPlist = open(Self.controlCenterPlistURL.path, O_RDONLY)
        if fdPlist >= 0 {
            close(fdPlist)
        } else {
            let fdDir = open(Self.controlCenterPrefsDirURL.path, O_RDONLY)
            if fdDir >= 0 {
                close(fdDir)
            }
        }
        if canAccessControlCenter() { return .granted }

        let targetDir = Self.controlCenterPrefsDirURL
        let delegate = TargetPathPanelDelegate(allowedPath: targetDir.path, expectsDirectory: true)
        let panel = makeOpenPanel(
            delegate: delegate,
            canChooseFiles: false,
            canChooseDirectories: true,
            directoryURL: targetDir,
            title: L10n.tr("panel.controlCenter.title"),
            message: L10n.tr("panel.controlCenter.message")
        )

        NSApp.activate(ignoringOtherApps: true)
        let response = withExtendedLifetime(delegate) {
            panel.runModal()
        }
        guard response == .OK,
              let picked = panel.url?.resolvingSymlinksInPath().standardizedFileURL,
              picked.path == targetDir.path else {
            return canAccessControlCenter() ? .granted : .cancelled
        }

        saveBookmark(for: picked, key: BookmarkKey.controlCenter)
        activeControlCenterURL?.stopAccessingSecurityScopedResource()
        _ = picked.startAccessingSecurityScopedResource()
        activeControlCenterURL = picked

        return canAccessControlCenter() ? .granted : .deniedAfterSelection("group.com.apple.controlcenter/Library/Preferences")
    }

    @discardableResult
    func requestLiveActivitiesPermission() -> PermissionRequestResult {
        restoreStoredBookmarks()
        if canWriteLiveActivities() { return .granted }

        let targetURL = Self.liveActivitiesPlistURL
        let delegate = TargetPathPanelDelegate(allowedPath: targetURL.path, expectsDirectory: false)
        let panel = makeOpenPanel(
            delegate: delegate,
            canChooseFiles: true,
            canChooseDirectories: false,
            directoryURL: targetURL.deletingLastPathComponent(),
            title: L10n.tr("panel.liveActivities.title"),
            message: L10n.tr("panel.liveActivities.message")
        )

        NSApp.activate(ignoringOtherApps: true)
        let response = withExtendedLifetime(delegate) {
            panel.runModal()
        }
        guard response == .OK,
              let picked = panel.url?.resolvingSymlinksInPath().standardizedFileURL,
              picked.path == targetURL.path else {
            return canWriteLiveActivities() ? .granted : .cancelled
        }

        saveBookmark(for: picked, key: BookmarkKey.liveActivities)
        activeLiveActivitiesURL?.stopAccessingSecurityScopedResource()
        _ = picked.startAccessingSecurityScopedResource()
        activeLiveActivitiesURL = picked

        return canWriteLiveActivities() ? .granted : .deniedAfterSelection(targetURL.lastPathComponent)
    }

    private func makeOpenPanel(
        delegate: TargetPathPanelDelegate,
        canChooseFiles: Bool,
        canChooseDirectories: Bool,
        directoryURL: URL,
        title: String,
        message: String
    ) -> NSOpenPanel {
        // Prevent stale NSOpenPanel root directory from overriding directoryURL.
        UserDefaults.standard.removeObject(forKey: "NSOSPLastRootDirectory")

        let panel = NSOpenPanel()
        panel.delegate = delegate
        panel.canChooseFiles = canChooseFiles
        panel.canChooseDirectories = canChooseDirectories
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.showsHiddenFiles = true
        panel.resolvesAliases = true
        panel.directoryURL = directoryURL
        panel.title = title
        panel.message = message
        panel.prompt = L10n.tr("panel.prompt")
        panel.accessoryView = delegate.makeAccessoryView()
        panel.isAccessoryViewDisclosed = true
        return panel
    }

    private func activateBookmark(forKey key: String) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: data, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) {
            _ = url.startAccessingSecurityScopedResource()
            if stale {
                saveBookmark(for: url, key: key)
            }
            return url
        }
        if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
            _ = url.startAccessingSecurityScopedResource()
            return url
        }
        return nil
    }

    private func saveBookmark(for url: URL, key: String) {
        let data = (try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
        if let data {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
