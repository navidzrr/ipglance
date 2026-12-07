import AppKit

// Menu bar app: shows flag + city of your public IP, refreshes every 60s.
final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()

    func applicationDidFinishLaunching(_ n: Notification) {
        item.button?.title = "…"
        item.menu = menu
        refresh()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    @objc func refresh() {
        URLSession.shared.dataTask(with: URL(string: "https://ipinfo.io/json")!) { data, _, _ in
            let j = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            DispatchQueue.main.async { self.show(j) }
        }.resume()
    }

    func show(_ j: [String: Any]) {
        let s = { (k: String) in j[k] as? String ?? "?" }
        guard j["ip"] != nil else { item.button?.title = "⚠️ offline"; return rebuild(["No connection"]) }
        item.button?.title = "\(flag(s("country"))) \(s("city"))"
        rebuild(["IP: \(s("ip"))", "\(s("city")), \(s("region")), \(s("country"))", s("org")])
    }

    func rebuild(_ lines: [String]) {
        menu.removeAllItems()
        for l in lines { menu.addItem(NSMenuItem(title: l, action: #selector(copy(_:)), keyEquivalent: "")).target = self }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Refresh", action: #selector(refresh), keyEquivalent: "r")).target = self
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q"))
    }

    // Click a line to copy it (strips the "IP: " label).
    @objc func copy(_ m: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(m.title.replacingOccurrences(of: "IP: ", with: ""), forType: .string)
    }

    func flag(_ cc: String) -> String {
        guard cc.count == 2 else { return "🌐" }
        return String(String.UnicodeScalarView(cc.uppercased().unicodeScalars.compactMap { UnicodeScalar(127397 + $0.value) }))
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory) // no Dock icon
app.run()
