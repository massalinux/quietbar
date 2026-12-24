# QuietBar

A tiny, native macOS menu bar app that clears away two distracting indicators macOS adds to your menu bar:

1. **Protection Override** — the blue pill (with stacked app icons and a counter) that appears whenever apps like window managers, launchers, or shortcut utilities use Accessibility permissions, plus the extra fallback icon macOS leaves behind when you dismiss it.
2. **Now Playing** — the floating media pill (with album art and waveform) that pops up whenever audio or video is playing.

![Before and After macOS Menu Bar showing the elements QuietBar hides](docs/hidden-elements.png)

QuietBar stays out of your way: it lives quietly in the top-right menu bar with no Dock icon, requires no System Integrity Protection changes and no `sudo`, and automatically speaks **English, Italian, Spanish, French, and German** based on your macOS language.

## Interface

Click the eye icon in the top-right menu bar to toggle either indicator, grant the one-time permissions, enable launch at login, or restore macOS defaults at any time.

<p align="center">
  <img src="docs/popover-preview.png" alt="QuietBar menu bar popover" width="440" />
</p>

## Download

Download the latest pre-built universal release (Apple Silicon & Intel) from [**GitHub Releases**](https://github.com/massalinux/quietbar/releases/latest):

1. Open `QuietBar-1.0.0-universal.dmg` and drag **QuietBar.app** into **Applications**.
2. Because the pre-built binary is **ad-hoc signed** (not notarized with Apple), clear the download quarantine flag once before launching:

```bash
xattr -dr com.apple.quarantine /Applications/QuietBar.app
```

*(Alternatively, try opening QuietBar once and click **Open Anyway** in **System Settings → Privacy & Security**.)*

## Build from Source

### Command line (Apple Command Line Tools or Xcode)

```bash
chmod +x build.sh
./build.sh --install
open /Applications/QuietBar.app
```

By default, `build.sh` signs the app with your local `Apple Development` certificate if available, or falls back to ad-hoc signing (`-`). You can override it with `SIGN_IDENTITY="-" ./build.sh`.

### Xcode

Open `QuietBar.xcodeproj`, select your signing team (or *Sign to Run Locally*), and press `⌘R`.

## Restore macOS Defaults

Click the QuietBar icon in the top-right menu bar and select **Restore** to revert both indicators back to macOS defaults.

## How it works

QuietBar runs as a menu-bar-only accessory app (`LSUIElement = true`) using native macOS preferences and system hooks — no SIP changes and no `sudo`:

- **Now Playing**: updates `AppAuthorizationRecords["com.apple.MediaRemoteUIService"]` in `com.apple.liveactivitiesd` and restarts `liveactivitiesd` (which `launchd` automatically relaunches). Works out of the box without extra permissions.
- **Protection Override (Live Activity)**: calls `/usr/lib/libAccessibility.dylib` (`_AXAPIUsageSetLiveActivityHiddenForClient` on `com.apple.universalaccess.plist`).
- **Protection Override (fallback icon)**: sets `isAllowed = false` for `com.apple.accessibility.AXVisualSupportAgent` inside `trackedApplications` in `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist`.
- **Permissions**: for Protection Override, you can either grant **Full Disk Access** in one toggle (easiest, directly from the QuietBar popover) or use the optional **scoped 2-file access** via `NSOpenPanel` (no Full Disk Access required).
- **Event-driven watchdog**: listens for new event taps, app launches, sleep/wake/unlock events, and changes to Control Center preferences to re-apply settings if macOS resets them.

## License

[MIT](LICENSE)
