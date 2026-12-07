import AppKit
import Network
import os
import ServiceManagement

private func nonblank(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
    return trimmed
}

private struct IPInfo: Decodable {
    let ip: String
    let city: String?
    let region: String?
    let country: String?
    let org: String?
    let bogon: Bool?

    var flag: String? {
        guard let code = nonblank(country)?.uppercased().utf8,
              code.count == 2, code.allSatisfy({ (65...90).contains($0) }) else { return nil }
        return String(String.UnicodeScalarView(code.compactMap { UnicodeScalar(127397 + Int($0)) }))
    }

    var locationParts: [String] {
        let countryName = nonblank(country).map { Locale.current.localizedString(forRegionCode: $0) ?? $0 }
        return [nonblank(region), countryName].compactMap { $0 }
    }

    var placeName: String {
        nonblank(city) ?? locationParts.first ?? "Location unavailable"
    }

    var isVPN: Bool {
        let keywords = [
            "hosting", "datacamp", "m247", "vpn", "digitalocean", "ovh", "hetzner", "amazon",
            "google cloud", "microsoft", "linode", "vultr", "choopa",
        ]
        let organization = org?.lowercased() ?? ""
        return keywords.contains { organization.contains($0) }
    }
}

private struct DNSResolver: Decodable {
    let type: String
    let ip: String?
    let country: String?
    let countryName: String?
    let provider: String?

    private enum CodingKeys: String, CodingKey {
        case type, ip, country, org, asn
        case countryName = "country_name"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        type = try fields.decode(String.self, forKey: .type)
        // bash.ws may send false for unavailable metadata.
        ip = nonblank(try? fields.decode(String.self, forKey: .ip))
        country = nonblank(try? fields.decode(String.self, forKey: .country))?.uppercased()
        countryName = nonblank(try? fields.decode(String.self, forKey: .countryName))
        provider = nonblank(try? fields.decode(String.self, forKey: .org))
            ?? nonblank(try? fields.decode(String.self, forKey: .asn))
    }

    var displayCountry: String { countryName ?? country ?? "Unknown country" }
    var displayProvider: String { provider ?? "Unknown organization" }
}

private struct DNSResult {
    let resolvers: [DNSResolver]
    let vpnCountry: String?
    let testedAt = Date()

    init(entries: [DNSResolver], vpnCountry: String?) {
        resolvers = entries.filter { $0.type == "dns" }
        self.vpnCountry = nonblank(vpnCountry)?.uppercased()
    }

    func isMismatch(_ resolver: DNSResolver) -> Bool {
        vpnCountry == nil || resolver.country != vpnCountry
    }

    var matches: Bool {
        !resolvers.isEmpty && !resolvers.contains(where: isMismatch)
    }

    var status: String {
        if matches { return "✓ No leak" }
        let mismatches = resolvers.filter(isMismatch)
        let count = serverCount(mismatches.count)
        let places = countries(in: mismatches)
        return places.isEmpty ? "✗ Leak: \(count)" : "✗ Leak: \(count) in \(places.joined(separator: ", "))"
    }

    var summary: String {
        let count = serverCount(resolvers.count)
        guard !resolvers.isEmpty else { return count }
        let places = countries(in: resolvers)
        let location = places.count == 1 ? "all in \(places[0])" : "\(places.count) countries"
        let providers = Set(resolvers.map(\.displayProvider)).sorted()
        let listed = providers.prefix(2).joined(separator: ", ")
        let remaining = providers.count > 2 ? " +\(providers.count - 2)" : ""
        return "\(count) · \(location) · \(listed)\(remaining)"
    }

    private func serverCount(_ count: Int) -> String {
        "\(count) \(count == 1 ? "server" : "servers")"
    }

    private func countries(in entries: [DNSResolver]) -> [String] {
        let groups = Dictionary(grouping: entries) { $0.country ?? $0.displayCountry }
        return groups.map { code, entries in
            entries.compactMap(\.countryName).min() ?? code
        }.sorted()
    }
}

private enum DNSProgress: String {
    case gettingID = "Testing DNS · 1 of 3: getting test ID"
    case sendingLookups = "2 of 3: sending lookups"
    case readingResults = "3 of 3: reading results"
}

private enum DNSState {
    case idle, running(DNSProgress), done(DNSResult), failed
}

@MainActor
private final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let menuSecondary = NSColor(name: nil) { appearance in
        let gray: CGFloat = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? 0.82 : 0.24
        return NSColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)
    }
    private static let menuMismatch = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua {
            return NSColor(srgbRed: 1, green: 0.66, blue: 0.69, alpha: 1)
        }
        return NSColor(srgbRed: 0.55, green: 0.10, blue: 0.16, alpha: 1)
    }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let monitor = NWPathMonitor()
    private let clock = ContinuousClock()
    private let login = SMAppService.mainApp
    private let copyItem = NSMenuItem(title: "Copy IP Address", action: #selector(copyIP), keyEquivalent: "c")
    private let retestItem = NSMenuItem(title: "Retest DNS", action: #selector(retestDNS), keyEquivalent: "t")
    private let checkEveryMenu = NSMenu(title: "Check Every")
    private let checkIntervals = [
        (60, "1 minute"), (120, "2 minutes"), (300, "5 minutes"),
        (900, "15 minutes"), (1800, "30 minutes"), (3600, "1 hour"),
        (0, "Only on network change"),
    ]
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
    private let dnsSpinner: NSProgressIndicator = {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.usesThreadedAnimation = true
        spinner.isDisplayedWhenStopped = false
        spinner.isHidden = true
        spinner.widthAnchor.constraint(equalToConstant: 16).isActive = true
        spinner.heightAnchor.constraint(equalToConstant: 16).isActive = true
        return spinner
    }()

    private var hasNetwork = false
    private var lastRequest: ContinuousClock.Instant?
    private var refreshTimer: Timer?
    private var scheduledRefresh: (task: Task<Void, Never>, networkTriggered: Bool)?
    private var request: Task<Void, Never>?
    private var info: IPInfo?
    private var menuIsTracking = false
    private var dnsState = DNSState.idle
    private var dnsTestPending = false
    private var dnsTest: Task<Void, Never>?
    private var dnsTimeout: Task<Void, Never>?
    private var dnsProbesCancelled: OSAllocatedUnfairLock<Bool>?
    private let session = URLSession(configuration: .ephemeral)

    func applicationDidFinishLaunching(_ notification: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.imagePosition = .imageLeft
        buildMenu()
        show(nil)

        monitor.pathUpdateHandler = { [weak self] path in
            let isConnected = path.status == .satisfied
            DispatchQueue.main.async {
                self?.networkChanged(isConnected: isConnected)
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.github.navidzrr.ipglance.network"))
        restartRefreshTimer()
    }

    @objc private func changeCheckInterval(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: "checkInterval")
        restartRefreshTimer()
    }

    private func restartRefreshTimer() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let scheduledRefresh, !scheduledRefresh.networkTriggered {
            scheduledRefresh.task.cancel()
            self.scheduledRefresh = nil
        }

        let stored = UserDefaults.standard.object(forKey: "checkInterval") as? Int
        let seconds = checkIntervals.first { $0.0 == stored }?.0 ?? 300
        for option in checkEveryMenu.items {
            option.state = option.tag == seconds ? .on : .off
        }
        guard seconds > 0 else { return }
        let timer = Timer(timeInterval: TimeInterval(seconds), target: self, selector: #selector(periodicRefresh),
                          userInfo: nil, repeats: true)
        refreshTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func networkChanged(isConnected: Bool) {
        hasNetwork = isConnected
        request?.cancel()
        dnsTestPending = isConnected
        stopDNSTest()
        renderStatusItem()
        if menuIsTracking { menu.cancelTracking() }
        scheduleRefresh(after: .seconds(2), networkTriggered: true)
    }

    @objc private func periodicRefresh() {
        if scheduledRefresh == nil {
            scheduleRefresh(after: .zero)
        }
    }

    private func scheduleRefresh(after delay: Duration, networkTriggered: Bool = false) {
        scheduledRefresh?.task.cancel()
        let task = Task {
            do {
                try await clock.sleep(for: delay)
                while hasNetwork, let lastRequest, clock.now - lastRequest < .seconds(30) {
                    try await clock.sleep(until: lastRequest.advanced(by: .seconds(30)))
                }
                try Task.checkCancellation()
            } catch {
                return
            }
            scheduledRefresh = nil
            if hasNetwork {
                fetch(canStartDNSTest: networkTriggered)
            } else {
                request?.cancel()
                show(nil)
            }
        }
        scheduledRefresh = (task, networkTriggered)
    }

    @objc private func refresh() {
        fetch(canStartDNSTest: true)
    }

    private func fetch(canStartDNSTest: Bool) {
        request?.cancel()
        let endpoint = URL(string: "https://ipinfo.io/json")!
        let urlRequest = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        lastRequest = clock.now
        request = Task {
            do {
                let (data, response) = try await session.data(for: urlRequest)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                let result = try JSONDecoder().decode(IPInfo.self, from: data)
                guard result.bogon != true, IPv4Address(result.ip) != nil || IPv6Address(result.ip) != nil else {
                    throw URLError(.cannotParseResponse)
                }
                let shouldTest = canStartDNSTest && dnsTestPending && result.isVPN
                dnsTestPending = false
                show(result)
                if shouldTest { startDNSTest(for: result) }
            } catch {
                if !Task.isCancelled {
                    show(nil)
                }
            }
        }
    }

    private func stopDNSTest() {
        dnsProbesCancelled?.withLock { $0 = true }
        dnsProbesCancelled = nil
        dnsTest?.cancel()
        dnsTimeout?.cancel()
        dnsState = .idle
        stopDNSSpinner()
    }

    @objc private func retestDNS() {
        guard hasNetwork, !dnsTestPending, let info, info.isVPN else { return }
        if case .running = dnsState { return }
        startDNSTest(for: info)
    }

    private func startDNSTest(for info: IPInfo) {
        stopDNSTest()
        publishDNSState(.running(.gettingID))

        let probesCancelled = OSAllocatedUnfairLock(initialState: false)
        dnsProbesCancelled = probesCancelled
        let deadline = clock.now.advanced(by: .seconds(10))
        dnsTimeout = Task {
            do {
                try await clock.sleep(until: deadline)
                try Task.checkCancellation()
            } catch {
                return
            }
            probesCancelled.withLock { $0 = true }
            dnsTest?.cancel()
            publishDNSState(.failed)
        }
        dnsTest = Task {
            let state: DNSState
            do {
                let idData = try await dnsData(from: URL(string: "https://bash.ws/id")!)
                let id = String(decoding: idData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...63).contains(id.utf8.count),
                      id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
                else { throw URLError(.cannotParseResponse) }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                publishDNSState(.running(.sendingLookups))
                await resolveDNSProbes(id: id, before: deadline, cancelled: probesCancelled)
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                publishDNSState(.running(.readingResults))
                let url = URL(string: "https://bash.ws/dnsleak/test/\(id)?json")!
                let data = try await dnsData(from: url)
                let entries = try JSONDecoder().decode([DNSResolver].self, from: data)
                guard !entries.contains(where: { $0.type == "error" }) else {
                    throw URLError(.badServerResponse)
                }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                state = .done(DNSResult(entries: entries, vpnCountry: info.country))
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed
            }
            dnsTimeout?.cancel()
            publishDNSState(state)
        }
    }

    private func publishDNSState(_ state: DNSState) {
        dnsState = state
        renderStatusItem()
        updateMenuPanel()
        if menuIsTracking { menu.itemChanged(copyItem) }
    }

    private func stopDNSSpinner() {
        dnsSpinner.stopAnimation(nil)
        dnsSpinner.isHidden = true
    }

    private func dnsData(from url: URL) async throws -> Data {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    private func resolveDNSProbes(
        id: String,
        before deadline: ContinuousClock.Instant,
        cancelled: OSAllocatedUnfairLock<Bool>
    ) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                // shortcut: in-flight getaddrinfo calls may outlive the deadline, use a cancellable resolver if they must stop immediately.
                DispatchQueue.concurrentPerform(iterations: 3) { index in
                    guard ContinuousClock().now < deadline, !cancelled.withLock({ $0 }) else { return }
                    var addresses: UnsafeMutablePointer<addrinfo>?
                    if getaddrinfo("\(index + 1).\(id).bash.ws", nil, nil, &addresses) == 0, let addresses {
                        freeaddrinfo(addresses)
                    }
                }
                continuation.resume()
            }
        }
    }

    private func buildMenu() {
        copyItem.target = self
        copyItem.keyEquivalentModifierMask = .command
        menu.addItem(copyItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "r").target = self
        retestItem.target = self
        retestItem.keyEquivalentModifierMask = .command
        menu.addItem(retestItem)
        for (seconds, title) in checkIntervals {
            let option = checkEveryMenu.addItem(withTitle: title, action: #selector(changeCheckInterval(_:)), keyEquivalent: "")
            option.target = self
            option.tag = seconds
        }
        let checkEvery = NSMenuItem(title: "Check Every", action: nil, keyEquivalent: "")
        checkEvery.submenu = checkEveryMenu
        menu.addItem(checkEvery)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
    }

    private func show(_ info: IPInfo?) {
        let connectionChanged = self.info?.ip != info?.ip
            || self.info?.country != info?.country
            || self.info?.isVPN != info?.isVPN
        if connectionChanged { stopDNSTest() }
        self.info = info
        renderStatusItem()
        if connectionChanged, menuIsTracking { menu.cancelTracking() }
    }

    private func updateMenuPanel() {
        let flag = NSTextField(labelWithString: info == nil ? "🌐" : (info?.flag ?? ""))
        flag.font = .systemFont(ofSize: 32)
        let city = NSTextField(labelWithString: info?.placeName ?? "Offline")
        city.font = .systemFont(ofSize: 22, weight: .semibold)
        city.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: flag.stringValue.isEmpty ? [city] : [flag, city])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        if let info {
            let location = menuLabel(info.locationParts.joined(separator: ", "))
            if !location.stringValue.isEmpty { stack.addArrangedSubview(location) }
            let address = menuLabel(info.ip, width: 220)
            address.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            address.textColor = .labelColor
            address.lineBreakMode = .byCharWrapping
            let copy = NSButton(title: "Copy", target: self, action: #selector(copyIP))
            copy.bezelStyle = .rounded
            stack.addArrangedSubview(NSStackView(views: [address, copy]))
            let organization = (info.org ?? "") + (info.isVPN ? " · VPN" : "")
            if !organization.isEmpty { stack.addArrangedSubview(menuLabel(organization)) }
            addDNSDetails(to: stack, isVPN: info.isVPN)
        } else {
            retestItem.isHidden = true
            retestItem.isEnabled = false
        }
        let panel = copyItem.view ?? NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 0))
        panel.subviews.first?.removeFromSuperview()
        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10),
        ])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor).isActive = true
            view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        panel.layoutSubtreeIfNeeded()
        panel.setFrameSize(NSSize(width: panel.frame.width, height: ceil(stack.frame.height) + 20))
        if copyItem.view == nil { copyItem.view = panel }
        if case .running = dnsState {
            dnsSpinner.startAnimation(nil)
        } else {
            stopDNSSpinner()
        }
    }

    private func menuLabel(_ text: String, width: CGFloat = 288) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.preferredMaxLayoutWidth = width
        label.textColor = Self.menuSecondary
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func addDNSDetails(to stack: NSStackView, isVPN: Bool) {
        let status: String
        let result: DNSResult?
        let canRetest: Bool
        switch dnsState {
        case .idle:
            result = nil
            status = isVPN ? "DNS: not tested" : "DNS: no VPN detected"
            canRetest = isVPN && hasNetwork && !dnsTestPending
        case .running(let progress):
            result = nil
            status = progress.rawValue
            canRetest = false
        case .done(let completed):
            result = completed
            status = completed.status
            canRetest = true
        case .failed:
            result = nil
            status = "DNS: test unavailable"
            canRetest = true
        }
        let statusLabel: NSTextField
        var statusViews: [NSView] = []
        if case .running = dnsState {
            statusLabel = menuLabel(status, width: 192)
            statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            dnsSpinner.isHidden = false
            statusViews.append(dnsSpinner)
        } else {
            statusLabel = menuLabel(status, width: isVPN ? 216 : 288)
        }
        statusViews.append(statusLabel)
        if let result {
            let title = NSMutableAttributedString(string: status, attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.systemFontSize),
                .foregroundColor: NSColor.labelColor,
            ])
            let symbolColor: NSColor = result.matches ? .systemGreen : .systemRed
            title.addAttribute(.foregroundColor, value: symbolColor, range: NSRange(location: 0, length: 1))
            statusLabel.attributedStringValue = title
        }
        if isVPN {
            let retest = NSButton(title: "Retest", target: self, action: #selector(retestDNS))
            retest.bezelStyle = .rounded
            retest.isEnabled = canRetest
            statusViews.append(retest)
            stack.addArrangedSubview(NSStackView(views: statusViews))
        } else {
            stack.addArrangedSubview(statusLabel)
        }
        retestItem.isHidden = !isVPN
        retestItem.isEnabled = canRetest

        guard let result else { return }
        stack.addArrangedSubview(menuLabel(result.summary))
        let now = Date()
        let relative = abs(now.timeIntervalSince(result.testedAt)) < 1
            ? "just now"
            : RelativeDateTimeFormatter().localizedString(for: result.testedAt, relativeTo: now)
        let tested = menuLabel("Tested \(relative)")
        tested.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        stack.addArrangedSubview(tested)

        for resolver in result.resolvers.prefix(5) {
            let ip = menuLabel(resolver.ip ?? "Unknown IP", width: 152)
            ip.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            ip.textColor = .labelColor
            ip.lineBreakMode = .byCharWrapping
            let metadata = menuLabel("\(resolver.displayProvider) · \(resolver.displayCountry)", width: 128)
            metadata.alignment = .right
            metadata.setContentHuggingPriority(.defaultLow, for: .horizontal)
            if result.isMismatch(resolver) {
                ip.textColor = Self.menuMismatch
                metadata.textColor = Self.menuMismatch
            }
            let row = NSStackView(views: [ip, metadata])
            row.alignment = .firstBaseline
            row.widthAnchor.constraint(equalToConstant: 288).isActive = true
            stack.addArrangedSubview(row)
        }
        if result.resolvers.count > 5 {
            stack.addArrangedSubview(menuLabel("+\(result.resolvers.count - 5) more"))
        }
    }

    private func renderStatusItem() {
        let result: DNSResult? = if case .done(let completed) = dnsState { completed } else { nil }
        let title = info?.placeName ?? "Offline"
        let cityFont = NSFont.menuBarFont(ofSize: 15)
        let statusTitle = NSMutableAttributedString()
        if let countryFlag = info?.flag {
            let flagFont = NSFont.systemFont(ofSize: 19)
            statusTitle.append(NSAttributedString(string: "\(countryFlag) ", attributes: [
                .font: flagFont,
                .baselineOffset: (cityFont.capHeight - flagFont.capHeight) / 2,
            ]))
        }
        if let result {
            let color: NSColor = result.matches ? .systemGreen : .systemRed
            let dot = NSImage(size: NSSize(width: 8, height: 8), flipped: false) { bounds in
                color.setFill()
                NSBezierPath(ovalIn: bounds).fill()
                return true
            }
            let attachment = NSTextAttachment()
            attachment.image = dot
            attachment.bounds = NSRect(x: 0, y: (cityFont.capHeight - 8) / 2, width: 8, height: 8)
            statusTitle.append(NSAttributedString(attachment: attachment))
            statusTitle.append(NSAttributedString(string: " ", attributes: [.font: cityFont]))
        }
        statusTitle.append(NSAttributedString(string: title, attributes: [.font: cityFont]))
        let globe = info == nil ? NSImage(systemSymbolName: "globe", accessibilityDescription: nil) : nil
        globe?.isTemplate = true
        item.button?.image = globe
        item.button?.attributedTitle = statusTitle
        if let result {
            let dns = result.matches ? "DNS matches VPN country" : "DNS differs from VPN country"
            item.button?.setAccessibilityLabel("\(title), \(dns)")
        } else {
            item.button?.setAccessibilityLabel(title)
        }
    }

    @objc private func copyIP() {
        guard info != nil, let ip = copyItem.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ip, forType: .string)
        menu.cancelTracking()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard !menuIsTracking else { return }
        updateMenuPanel()
        copyItem.representedObject = info?.ip
        copyItem.isEnabled = info != nil
        updateLoginItem()
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsTracking = true
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsTracking = false
    }

    private func updateLoginItem() {
        let status = login.status
        loginItem.state = status == .enabled ? .on : .off
        loginItem.title = status == .requiresApproval ? "Open at Login (Approval Required)" : "Open at Login"
    }

    @objc private func toggleLogin() {
        do {
            let status = login.status
            if status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
            } else if status == .enabled {
                try login.unregister()
            } else {
                try login.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
        updateLoginItem()
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) {
        app.run()
    }
}
