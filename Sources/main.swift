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
    let country: String?
    let countryName: String?
    let provider: String?

    private enum CodingKeys: String, CodingKey {
        case type, country, org, asn
        case countryName = "country_name"
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        type = try fields.decode(String.self, forKey: .type)
        // bash.ws may send false for unavailable metadata.
        country = try? fields.decode(String.self, forKey: .country)
        countryName = try? fields.decode(String.self, forKey: .countryName)
        provider = nonblank(try? fields.decode(String.self, forKey: .org))
            ?? nonblank(try? fields.decode(String.self, forKey: .asn))
    }
}

private struct DNSResult {
    let matches: Bool
    let rows: [String]

    init(entries: [DNSResolver], vpnCountry: String?) {
        let resolvers = entries.filter { $0.type == "dns" }
        let country = vpnCountry?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        matches = country?.isEmpty == false && !resolvers.isEmpty && resolvers.allSatisfy {
            $0.country?.uppercased() == country
        }
        let groups = Dictionary(grouping: resolvers) { $0.provider ?? "Unknown organization" }
        rows = groups.sorted { lhs, rhs in
            if lhs.value.count == rhs.value.count { return lhs.key < rhs.key }
            return lhs.value.count > rhs.value.count
        }.prefix(3).map { org, entries in
            let countries = Set(entries.map { $0.countryName ?? $0.country ?? "Unknown country" })
            return "\(org) · \(countries.sorted().joined(separator: ", ")) (\(entries.count))"
        }
    }
}

private enum DNSState {
    case idle, running, done(DNSResult), failed
}

@MainActor
private final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let monitor = NWPathMonitor()
    private let clock = ContinuousClock()
    private let login = SMAppService.mainApp
    private let copyItem = NSMenuItem(title: "Copy IP Address", action: #selector(copyIP), keyEquivalent: "c")
    private let retestItem = NSMenuItem(title: "Retest DNS", action: #selector(retestDNS), keyEquivalent: "t")
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")

    private let flag = NSTextField(labelWithString: "")
    private let city = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private let address = NSTextField(wrappingLabelWithString: "")
    private let organization = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: #selector(copyIP))
    private let details = NSStackView()
    private let dnsLabel = NSTextField(labelWithString: "")
    private let dnsRows = NSStackView()
    private let retestButton = NSButton(title: "Retest", target: nil, action: #selector(retestDNS))

    private var hasNetwork = false
    private var lastRequest: ContinuousClock.Instant?
    private var scheduledRefresh: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var info: IPInfo?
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
        let timer = Timer(timeInterval: 300, target: self, selector: #selector(periodicRefresh), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
    }

    private func networkChanged(isConnected: Bool) {
        hasNetwork = isConnected
        request?.cancel()
        dnsTestPending = isConnected
        stopDNSTest()
        renderDNS()
        scheduleRefresh(after: .seconds(2), networkTriggered: true)
    }

    @objc private func periodicRefresh() {
        if scheduledRefresh == nil {
            scheduleRefresh(after: .zero)
        }
    }

    private func scheduleRefresh(after delay: Duration, networkTriggered: Bool = false) {
        scheduledRefresh?.cancel()
        scheduledRefresh = Task {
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
                if shouldTest { retestDNS() }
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
    }

    @objc private func retestDNS() {
        guard hasNetwork, !dnsTestPending, let info, info.isVPN else { return }
        stopDNSTest()
        dnsState = .running
        renderDNS()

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
            dnsState = .failed
            renderDNS()
        }
        dnsTest = Task {
            do {
                let idData = try await dnsData(from: URL(string: "https://bash.ws/id")!)
                let id = String(decoding: idData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard (1...63).contains(id.utf8.count),
                      id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
                else { throw URLError(.cannotParseResponse) }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                await resolveDNSProbes(id: id, before: deadline, cancelled: probesCancelled)
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                let url = URL(string: "https://bash.ws/dnsleak/test/\(id)?json")!
                let data = try await dnsData(from: url)
                let entries = try JSONDecoder().decode([DNSResolver].self, from: data)
                guard !entries.contains(where: { $0.type == "error" }) else {
                    throw URLError(.badServerResponse)
                }
                try Task.checkCancellation()
                guard clock.now < deadline else { throw URLError(.timedOut) }
                dnsState = .done(DNSResult(entries: entries, vpnCountry: info.country))
            } catch {
                guard !Task.isCancelled else { return }
                dnsState = .failed
            }
            dnsTimeout?.cancel()
            renderDNS()
        }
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
        flag.font = .systemFont(ofSize: 32)
        city.font = .systemFont(ofSize: 22, weight: .semibold)
        location.textColor = .secondaryLabelColor
        address.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        organization.textColor = .secondaryLabelColor
        address.lineBreakMode = .byCharWrapping
        address.preferredMaxLayoutWidth = 220
        address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for label in [city, location, organization] {
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        copyButton.target = self
        copyButton.bezelStyle = .rounded
        let ipRow = NSStackView(views: [address, copyButton])
        ipRow.spacing = 8

        dnsLabel.textColor = .secondaryLabelColor
        dnsLabel.lineBreakMode = .byTruncatingTail
        dnsLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        retestButton.target = self
        retestButton.bezelStyle = .rounded
        let dnsSummary = NSStackView(views: [dnsLabel, retestButton])
        dnsRows.orientation = .vertical
        dnsRows.alignment = .leading
        dnsRows.spacing = 4

        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 4
        for view in [location, ipRow, organization, dnsSummary, dnsRows] {
            details.addArrangedSubview(view)
            view.widthAnchor.constraint(lessThanOrEqualTo: details.widthAnchor).isActive = true
        }

        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 260))
        let stack = NSStackView(views: [flag, city, details])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.detachesHiddenViews = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10),
            city.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
            details.widthAnchor.constraint(lessThanOrEqualTo: stack.widthAnchor),
        ])

        copyItem.target = self
        copyItem.keyEquivalentModifierMask = .command
        copyItem.view = panel
        menu.addItem(copyItem)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Refresh", action: #selector(refresh), keyEquivalent: "r").target = self
        retestItem.target = self
        retestItem.keyEquivalentModifierMask = .command
        menu.addItem(retestItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
    }

    private func show(_ info: IPInfo?) {
        if self.info?.ip != info?.ip || self.info?.country != info?.country || self.info?.isVPN != info?.isVPN {
            stopDNSTest()
        }
        self.info = info
        let title = info?.placeName ?? "Offline"
        flag.stringValue = info == nil ? "🌐" : (info?.flag ?? "")
        city.stringValue = title
        details.isHidden = info == nil
        copyItem.isEnabled = info != nil
        copyButton.isEnabled = info != nil
        if let info {
            location.stringValue = info.locationParts.joined(separator: ", ")
            address.stringValue = info.ip
            organization.stringValue = (info.org ?? "") + (info.isVPN ? " · VPN" : "")
        }
        renderDNS()
    }

    private func renderDNS() {
        let isVPN = info?.isVPN == true
        let result: DNSResult?
        switch dnsState {
        case .idle:
            result = nil
            dnsLabel.stringValue = isVPN ? "DNS: not tested" : "DNS: no VPN detected"
            retestButton.isHidden = !isVPN || !hasNetwork || dnsTestPending
        case .running:
            result = nil
            dnsLabel.stringValue = "DNS: testing…"
            retestButton.isHidden = true
        case .done(let completed):
            result = completed
            dnsLabel.stringValue = completed.matches ? "DNS: same country as VPN" : "DNS: different country from VPN"
            retestButton.isHidden = false
        case .failed:
            result = nil
            dnsLabel.stringValue = "DNS: test unavailable"
            retestButton.isHidden = false
        }
        retestItem.isHidden = retestButton.isHidden
        retestItem.isEnabled = !retestButton.isHidden

        for row in dnsRows.arrangedSubviews {
            row.removeFromSuperview()
        }
        for text in result?.rows ?? [] {
            let label = NSTextField(labelWithString: text)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            dnsRows.addArrangedSubview(label)
            label.widthAnchor.constraint(lessThanOrEqualTo: dnsRows.widthAnchor).isActive = true
        }
        renderStatusItem(result: result)
    }

    private func renderStatusItem(result: DNSResult?) {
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
        guard let info else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(info.ip, forType: .string)
        menu.cancelTracking()
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateLoginItem()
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
