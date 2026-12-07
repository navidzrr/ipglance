# ipglance — spec (source of truth for all agents)

macOS menu bar app showing where your public IP is. Open source (MIT), unsigned.
Single file `Sources/main.swift` (AppKit, no dependencies, no Xcode project). A starting draft is already there.

## Menu bar item (chosen design: option B)
- Normal: country flag + city, e.g. `🇺🇸 Ashburn`. Flag = regional-indicator emoji from the 2-letter country code.
- VPN/hosting IP (ipinfo `org` contains, case-insensitive: "hosting", "datacamp", "m247", "vpn", "digitalocean",
  "ovh", "hetzner", "amazon", "google cloud", "microsoft", "linode", "vultr", "choopa"): SF Symbol `lock.shield`
  (template image) before the flag, then the city: `[lock.shield] 🇺🇸 Ashburn`. The flag always shows.
- Offline / error: SF Symbol `globe` + "Offline".

## Dropdown (NSMenu)
Top section is a custom NSView (NSMenuItem.view), ~320pt wide, system fonts and system colors (auto light/dark):
1. Flag, large
2. City, 22pt semibold
3. "Region, Country full name" in secondaryLabelColor
4. IP in monospaced system font + a "Copy" button (copies the IP)
5. Org name in secondaryLabelColor, with " · VPN" suffix when detected
Then separator, then: Refresh (⌘R), Open at Login (checkmark, SMAppService.mainApp), Quit (⌘Q).

## Data
- GET https://ipinfo.io/json (no key). Refresh every 5 minutes AND on network change (NWPathMonitor),
  debounced ~2s. Never more often than once per 30s (except manual Refresh).
- Country full name via Locale.current.localizedString(forRegionCode:).

## Build
- `build.sh`: `swiftc -O` into `build/ipglance.app` (Contents/MacOS/ipglance + Info.plist: LSUIElement=true,
  CFBundleIdentifier io.github.ipglance, CFBundleName ipglance, CFBundleShortVersionString 0.1.0,
  LSMinimumSystemVersion 13.0), ad-hoc sign (`codesign -s - --force`), zip to `build/ipglance.zip`.
- Sandboxed agents: pass `-module-cache-path build/.cache` so swiftc writes only inside the repo.
- `build/` is gitignored. Agents never run git write commands; the lead commits.

## Out of scope
Settings window, preferences, history, maps, analytics, auto-update.
