# QuietBar

A minimal, native macOS menu bar utility that hides two noisy indicators introduced in recent macOS releases:

1. **Protection Override** — hides both the `com.apple.accessibility.AXVisualSupportAgent` Live Activity pill for active Accessibility clients and the static fallback icon macOS leaves behind in the menu bar.
2. **Now Playing** — hides the `com.apple.MediaRemoteUIService` Live Activity pill managed by `com.apple.liveactivitiesd`.

![Before and After macOS Menu Bar showing the elements QuietBar hides](docs/hidden-elements.png)

QuietBar runs as a menu-bar-only accessory app (`LSUIElement = true`) with no Dock icon and supports **English, Italian, Spanish, French, and German** (automatically following your macOS system language).

## Interface

Click the eye icon in the top-right menu bar to toggle either indicator, grant the one-time scoped permissions, enable launch at login, or restore macOS defaults at any time.

<p align="center">
  <img src="docs/popover-preview.png" alt="QuietBar menu bar popover" width="440" />
</p>

## How it works (no SIP changes, no Full Disk Access, no `sudo`)

- **Now Playing**: updates `AppAuthorizationRecords["com.apple.MediaRemoteUIService"]` in `com.apple.liveactivitiesd` and restarts `liveactivitiesd` (automatically relaunched by `launchd`). Works out of the box without extra permissions.
- **Protection Override (Live Activity)**: uses the native `/usr/lib/libAccessibility.dylib` API (`_AXAPIUsageSetLiveActivityHiddenForClient` on `com.apple.universalaccess.plist`) with scoped access to that single file via `NSOpenPanel`.
- **Protection Override (fallback icon)**: sets `isAllowed = false` for `com.apple.accessibility.AXVisualSupportAgent` inside `trackedApplications` in `~/Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist` with scoped access to the Control Center `Preferences` folder.
- **Event-driven watchdog**: listens for new event taps, app launches, sleep/wake/unlock events, and changes to Control Center preferences to re-apply settings if macOS resets them.

## Build & Install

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

## License

[MIT](LICENSE)
