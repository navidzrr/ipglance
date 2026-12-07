# ipglance — spec (source of truth for all agents)

macOS menu bar app showing where your public IP is. Open source (MIT), unsigned.
Single file `Sources/main.swift` (AppKit, no dependencies, no Xcode project). A starting draft is already there.

## Menu bar item (chosen design: option B)
- Normal: country flag + city, e.g. `🇺🇸 Ashburn`. Flag = regional-indicator emoji from the 2-letter country code.
- The flag is drawn larger than the city text: attributedTitle, flag at 19pt, city at 15pt menu bar font,
  flag vertically centered with the text (use baselineOffset if needed). Must not make the menu bar item taller.
- No icon in the menu bar besides the flag (no lock for VPN). VPN/hosting detection (ipinfo `org` contains,
  case-insensitive: "hosting", "datacamp", "m247", "vpn", "digitalocean", "ovh", "hetzner", "amazon",
  "google cloud", "microsoft", "linode", "vultr", "choopa") only adds the " · VPN" suffix in the dropdown.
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
  CFBundleIdentifier io.github.navidzrr.ipglance, CFBundleName ipglance, CFBundleShortVersionString 0.1.1,
  LSMinimumSystemVersion 13.0), ad-hoc sign (`codesign -s - --force`), zip to `build/ipglance.zip`.
- Sandboxed agents: pass `-module-cache-path build/.cache` so swiftc writes only inside the repo.
- `build/` is gitignored. Agents never run git write commands; the lead commits.

## Out of scope
Settings window, preferences, history, maps, analytics, auto-update.

## Round 5 additions (release prep)
- Universal binary: build arm64 and x86_64 (target macOS 13), `lipo` into one executable, then sign the combined app, then zip. Verify both slices with `lipo -archs`.
- Missing location: if `ip` is present, never show Offline. Place label = first nonblank of city, region, country full name; else "Location unavailable". IP and Copy keep working.
- Bogon: if ipinfo returns `"bogon": true`, show the offline/error display and disable Copy.
- `LICENSE` (MIT, "Copyright (c) 2026 navidzrr") at repo root, and copied into the zip next to the app.

## v0.2.0: DNS leak dot
- Service: bash.ws. 1) GET https://bash.ws/id -> id (plain text). 2) Resolve 3 hostnames `1.<id>.bash.ws`, `2.<id>.bash.ws`,
  `3.<id>.bash.ws` via the system resolver (getaddrinfo / CFHost on a background queue; failures to resolve are expected and fine).
  3) GET https://bash.ws/dnsleak/test/<id>?json -> array of {ip,country,country_name,asn,org,type}; keep entries with type "dns".
  Use the same ephemeral URLSession. Timeout 10s total.
- Runs only when a VPN is detected (existing isVPN), at launch after the IP lookup and after each IP refresh that follows a
  network change. Manual "Retest" in the dropdown. Not on the 5-minute timer.
- Rule: GREEN if there is at least one dns entry and EVERY dns entry's country (case-insensitive) == ipinfo country. Else RED.
- Menu bar: flag, then a small filled dot (8pt circle, systemGreen / systemRed), then city. No dot when: no VPN, test not run
  yet, test running, test failed. Clear the dot immediately on network change.
- Dropdown: new section under the org line, above the separator:
  - No VPN: "DNS: no VPN detected" (secondary color).
  - Running: "DNS: testing…"
  - Done: "DNS: same country as VPN" or "DNS: different country from VPN", plus up to 3 rows grouped by org:
    "<org> · <country_name> (<count>)", and a "Retest" button.
  - Failed: "DNS: test unavailable" + "Retest".
- Accessibility: status item accessibilityLabel includes "DNS matches VPN country" / "DNS differs from VPN country".
- README privacy: add "When a VPN is detected, a DNS test contacts bash.ws."
- Version 0.2.0.

## v0.2.0 revision: DNS results detail (replaces the "Done" dropdown rows above)
- Status line (primary label color, not gray): green check "✓ No leak" (systemGreen symbol) or red "✗ Leak: <n> server(s) in
  <other countries, comma-joined>" (systemRed). Retest button stays on this line.
- Summary line (secondary): "<n> servers · all in <country>" (or "· <k> countries") "· <orgs, comma-joined, max 2 then '+N'>".
- "Tested <relative time>" (secondary, small), via RelativeDateTimeFormatter, recomputed each time the menu opens.
- Server list: one row per DNS server: IP (monospaced) left, "<org> · <country_name>" right (secondary).
  Max 5 rows, then "+<N> more". Rows in a different country than the VPN IP are systemRed.
- The custom view's height fits its content exactly: no empty space for unused rows (fix the current gap).

## v0.2.0 revision: DNS test progress
- While running, the DNS status line shows a small indeterminate NSProgressIndicator (spinning style, controlSize .small,
  usesThreadedAnimation = true so it animates during menu tracking) followed by the real step:
  "Testing DNS · 1 of 3: getting test ID" → "2 of 3: sending lookups" → "3 of 3: reading results".
- Each step change updates the open panel in place (same mechanism as the Round 10 fix). Spinner stops and hides on
  success, failure, timeout, or network-change cancellation.

## v0.2.0 revision: choosable check interval
- New submenu item "Check Every" (above Open at Login) with radio-style checkmarks: 1 minute, 2 minutes, 5 minutes (default),
  15 minutes, 30 minutes, 1 hour, "Only on network change".
- Persist the choice in UserDefaults (key "checkInterval", seconds; 0 = only on network change). Applying a choice restarts the
  repeating timer immediately (invalidate old timer). Network-change refresh and manual Refresh always still work.
- The 30s minimum spacing for automatic requests stays. DNS test behaviour unchanged (still only after network change / Retest).
- README: mention the interval option.
