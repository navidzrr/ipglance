import AppKit
import Network
import ServiceManagement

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

    private func nonblank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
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

@MainActor
private final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private let monitor = NWPathMonitor()
    private let clock = ContinuousClock()
    private let login = SMAppService.mainApp
    private let copyItem = NSMenuItem(title: "Copy IP Address", action: #selector(copyIP), keyEquivalent: "c")
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")

    private let flag = NSTextField(labelWithString: "")
    private let city = NSTextField(labelWithString: "")
    private let location = NSTextField(labelWithString: "")
    private let address = NSTextField(wrappingLabelWithString: "")
    private let organization = NSTextField(labelWithString: "")
    private let copyButton = NSButton(title: "Copy", target: nil, action: #selector(copyIP))
    private let details = NSStackView()

    private var hasNetwork = false
    private var lastRequest: ContinuousClock.Instant?
    private var scheduledRefresh: Task<Void, Never>?
    private var request: Task<Void, Never>?
    private var info: IPInfo?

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
        scheduleRefresh(after: .seconds(2))
    }

    @objc private func periodicRefresh() {
        if scheduledRefresh == nil {
            scheduleRefresh(after: .zero)
        }
    }

    private func scheduleRefresh(after delay: Duration) {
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
                fetch()
            } else {
                request?.cancel()
                show(nil)
            }
        }
    }

    @objc private func refresh() {
        fetch()
    }

    private let session = URLSession(configuration: .ephemeral) // ephemeral: nothing about the lookup is written to disk


    private func fetch() {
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
                show(result)
            } catch {
                if !Task.isCancelled {
                    show(nil)
                }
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

        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 4
        for view in [location, ipRow, organization] {
            details.addArrangedSubview(view)
            view.widthAnchor.constraint(lessThanOrEqualTo: details.widthAnchor).isActive = true
        }

        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 174))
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
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q").target = NSApp
    }

    private func show(_ info: IPInfo?) {
        self.info = info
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
        statusTitle.append(NSAttributedString(string: title, attributes: [.font: cityFont]))
        let globe = info == nil ? NSImage(systemSymbolName: "globe", accessibilityDescription: nil) : nil
        globe?.isTemplate = true
        item.button?.image = globe
        item.button?.attributedTitle = statusTitle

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
