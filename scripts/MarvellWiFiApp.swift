import Cocoa
import Darwin

final class DaemonClient {
    static let socketPath = "/var/run/marvellw8897.sock"

    static func send(_ payload: [String: Any], timeoutSec: Int = 35) -> [String: Any]? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: bytes)
            buf[bytes.count] = 0
        }

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { return nil }

        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }

        var respData = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            respData.append(contentsOf: chunk[0..<n])
            if respData.contains(0x0A) { break }
        }
        return (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
    }
}

struct ScannedNetwork {
    let ssid: String
    let rssi: Int
    let channel: Int
    let security: Int
    let securityName: String
    let has5G: Bool
    let has24G: Bool
    let saved: Bool
    let connected: Bool

    var isOpen: Bool { security == 0 }
    var bandLabel: String {
        if has5G && has24G { return "5G/2.4G" }
        return has5G ? "5G" : "2.4G"
    }
}

struct SavedEntry {
    let ssid: String
    let mode: String
}

final class NetworkClickPayload: NSObject {
    let ssid: String
    let mode: String
    let saved: Bool
    init(ssid: String, mode: String, saved: Bool) {
        self.ssid = ssid
        self.mode = mode
        self.saved = saved
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private var pollTimer: Timer?

    private var daemonReachable = false
    private var driverReady = false
    private var supportsSwitching = false
    private var associated = false
    private var currentSsid = ""
    private var currentChannel = 0
    private var currentRssi = 0
    private var currentInterface = ""
    private var currentIp = ""
    private var manualDisconnect = false
    private var busyAction = ""
    private var connectingSsid = ""
    private var lastError = ""
    private var savedNetworks: [SavedEntry] = []
    private var scannedNetworks: [ScannedNetwork] = []
    private var isScanning = false
    private var lastScanTime: Date = .distantPast
    private var menuIsOpen = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        updateIcon()
        rebuildMenu()
        refreshStatus(triggerScanIfStale: false)

        pollTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            self?.refreshStatus(triggerScanIfStale: false)
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        refreshStatus(triggerScanIfStale: true)
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
    }

    private func symbolImage(_ name: String, description: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: description)
        img?.isTemplate = true
        return img
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        if !daemonReachable || !driverReady {
            button.image = symbolImage("wifi.exclamationmark", description: "Marvell Wi-Fi 不可用")
            button.title = ""
            button.toolTip = daemonReachable ? "Marvell 网卡驱动未就绪" : "Marvell Wi-Fi 后台服务未运行"
        } else if !busyAction.isEmpty {
            button.image = symbolImage("wifi", description: "正在切换 Wi-Fi")
            button.title = " …"
            button.toolTip = connectingSsid.isEmpty ? "正在切换网络..." : "正在连接 \(connectingSsid)..."
        } else if associated {
            button.image = symbolImage("wifi", description: "Marvell Wi-Fi 已连接")
            button.title = ""
            let ipText = currentIp.isEmpty ? "" : " (\(currentIp))"
            button.toolTip = "Marvell Wi-Fi: \(currentSsid.isEmpty ? "已连接" : currentSsid)\(ipText)"
        } else {
            button.image = symbolImage("wifi.slash", description: "Marvell Wi-Fi 未连接")
            button.title = ""
            button.toolTip = "Marvell Wi-Fi: 未连接"
        }
    }

    private func parseNetworks(_ list: [[String: Any]]) -> [ScannedNetwork] {
        return list.compactMap { item in
            guard let ssid = item["ssid"] as? String, !ssid.isEmpty else { return nil }
            return ScannedNetwork(
                ssid: ssid,
                rssi: (item["rssi"] as? Int) ?? -90,
                channel: (item["channel"] as? Int) ?? 0,
                security: (item["security"] as? Int) ?? 3,
                securityName: (item["securityName"] as? String) ?? "WPA2",
                has5G: (item["has5G"] as? Bool) ?? false,
                has24G: (item["has24G"] as? Bool) ?? false,
                saved: (item["saved"] as? Bool) ?? false,
                connected: (item["connected"] as? Bool) ?? false
            )
        }
    }

    private func refreshStatus(triggerScanIfStale: Bool) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = DaemonClient.send(["cmd": "status"], timeoutSec: 6)
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let r = resp, (r["ok"] as? Bool) == true {
                    self.daemonReachable = true
                    self.driverReady = (r["driverReady"] as? Bool) ?? false
                    self.supportsSwitching = (r["supportsSwitching"] as? Bool) ?? false
                    self.associated = (r["associated"] as? Bool) ?? false
                    self.currentSsid = (r["ssid"] as? String) ?? ""
                    self.currentChannel = (r["channel"] as? Int) ?? 0
                    self.currentRssi = (r["rssi"] as? Int) ?? 0
                    self.currentInterface = (r["interface"] as? String) ?? ""
                    self.currentIp = (r["ip"] as? String) ?? ""
                    self.manualDisconnect = (r["manualDisconnect"] as? Bool) ?? false
                    self.busyAction = (r["busyAction"] as? String) ?? ""
                    self.connectingSsid = (r["connectingSsid"] as? String) ?? ""
                    self.lastError = (r["lastError"] as? String) ?? ""

                    if let savedRaw = r["savedNetworks"] as? [[String: Any]] {
                        self.savedNetworks = savedRaw.compactMap {
                            guard let s = $0["ssid"] as? String else { return nil }
                            return SavedEntry(ssid: s, mode: ($0["mode"] as? String) ?? "wpa2")
                        }
                    }
                    if let cachedRaw = r["cachedNetworks"] as? [[String: Any]], !cachedRaw.isEmpty {
                        self.scannedNetworks = self.parseNetworks(cachedRaw)
                    }
                    if let ts = r["lastScanTimestamp"] as? Double, ts > 0 {
                        self.lastScanTime = Date(timeIntervalSince1970: ts)
                    }
                } else {
                    self.daemonReachable = false
                    self.driverReady = false
                }
                self.updateIcon()
                self.rebuildMenu()

                if triggerScanIfStale && self.daemonReachable && self.driverReady &&
                    self.supportsSwitching && !self.isScanning && self.busyAction.isEmpty &&
                    Date().timeIntervalSince(self.lastScanTime) > 15.0 {
                    self.triggerScan()
                }
            }
        }
    }

    private func triggerScan() {
        guard !isScanning else { return }
        isScanning = true
        rebuildMenu()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = DaemonClient.send(["cmd": "scan"], timeoutSec: 15)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.isScanning = false
                if let r = resp, (r["ok"] as? Bool) == true,
                   let list = r["networks"] as? [[String: Any]] {
                    self.scannedNetworks = self.parseNetworks(list)
                    self.lastScanTime = Date()
                }
                self.rebuildMenu()
            }
        }
    }

    private func signalBarsText(_ rssi: Int) -> String {
        if rssi >= -55 { return "强" }
        if rssi >= -70 { return "良" }
        if rssi >= -82 { return "中" }
        return "弱"
    }

    private func addDisabledItem(_ title: String, bold: Bool = false) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        if bold {
            item.attributedTitle = NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.boldSystemFont(ofSize: 13),
                    .foregroundColor: NSColor.labelColor
                ]
            )
        }
        menu.addItem(item)
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        if !daemonReachable {
            addDisabledItem("Marvell Wi-Fi · 后台服务未运行", bold: true)
            addDisabledItem("请双击运行「安装随切WiFi工具.command」")
            menu.addItem(.separator())
            let retryItem = NSMenuItem(title: "重新检测服务", action: #selector(onRefreshStatus), keyEquivalent: "r")
            retryItem.target = self
            menu.addItem(retryItem)
            menu.addItem(.separator())
            let quitItem = NSMenuItem(title: "退出 Marvell Wi-Fi", action: #selector(onQuit), keyEquivalent: "q")
            quitItem.target = self
            menu.addItem(quitItem)
            return
        }

        if !driverReady {
            addDisabledItem("Marvell Wi-Fi · 驱动未就绪", bold: true)
        } else if !busyAction.isEmpty {
            let title = busyAction == "disconnecting"
                ? "Marvell Wi-Fi · 正在断开..."
                : "Marvell Wi-Fi · 正在连接 \(connectingSsid)..."
            addDisabledItem(title, bold: true)
        } else if associated {
            let ssidTitle = currentSsid.isEmpty ? "已连接" : currentSsid
            addDisabledItem("已连接：\(ssidTitle)", bold: true)
            var details: [String] = []
            if currentChannel > 0 {
                details.append(currentChannel > 14 ? "5 GHz (ch \(currentChannel))" : "2.4 GHz (ch \(currentChannel))")
            }
            if currentRssi < 0 {
                details.append("\(currentRssi) dBm")
            }
            if !currentIp.isEmpty {
                details.append(currentIp)
            }
            if !currentInterface.isEmpty {
                details.append(currentInterface)
            }
            if !details.isEmpty {
                addDisabledItem("  " + details.joined(separator: " · "))
            }
        } else {
            addDisabledItem("Marvell Wi-Fi · 未连接", bold: true)
            if !lastError.isEmpty {
                addDisabledItem("  \(lastError)")
            }
        }

        if driverReady && !supportsSwitching {
            addDisabledItem("  当前为 1.0.2 驱动：请重启从含 1.0.3 的测试 U 盘引导启用切网")
        }

        menu.addItem(.separator())

        if driverReady && supportsSwitching {
            if associated && busyAction.isEmpty {
                let disc = NSMenuItem(title: "断开当前网络", action: #selector(onDisconnect), keyEquivalent: "")
                disc.target = self
                menu.addItem(disc)
            } else if !associated && manualDisconnect && !savedNetworks.isEmpty && busyAction.isEmpty {
                let auto = NSMenuItem(title: "自动连接已保存网络", action: #selector(onResumeAutojoin), keyEquivalent: "")
                auto.target = self
                menu.addItem(auto)
            }

            let scanTitle = isScanning ? "正在扫描附近网络..." : "扫描附近网络"
            let scanItem = NSMenuItem(title: scanTitle, action: isScanning ? nil : #selector(onScan), keyEquivalent: "r")
            scanItem.target = self
            scanItem.isEnabled = !isScanning && busyAction.isEmpty
            menu.addItem(scanItem)

            menu.addItem(.separator())
            addDisabledItem("附近的网络")

            if scannedNetworks.isEmpty {
                addDisabledItem(isScanning ? "  正在搜索..." : "  暂无结果，点击「扫描附近网络」刷新")
            } else {
                for net in scannedNetworks.prefix(20) {
                    let isCurr = associated && !currentSsid.isEmpty && net.ssid == currentSsid
                    let lockMark = net.isOpen ? "开放" : "加密"
                    let savedMark = (net.saved && !isCurr) ? " · 已保存" : ""
                    let title = "\(net.ssid)   [\(net.bandLabel) · \(signalBarsText(net.rssi)) \(net.rssi)dBm · \(lockMark)\(savedMark)]"
                    let item = NSMenuItem(title: title, action: #selector(onSelectScannedNetwork(_:)), keyEquivalent: "")
                    item.target = self
                    item.state = isCurr ? .on : .off
                    item.isEnabled = busyAction.isEmpty && !isCurr
                    item.representedObject = NetworkClickPayload(
                        ssid: net.ssid,
                        mode: net.isOpen ? "open" : "wpa2",
                        saved: net.saved
                    )
                    if !net.isOpen {
                        item.image = symbolImage("lock.fill", description: "WPA2")
                    } else {
                        item.image = symbolImage("wifi", description: "Open")
                    }
                    menu.addItem(item)
                }
            }

            menu.addItem(.separator())

            let otherItem = NSMenuItem(title: "加入其他网络...", action: #selector(onJoinOther), keyEquivalent: "")
            otherItem.target = self
            otherItem.isEnabled = busyAction.isEmpty
            menu.addItem(otherItem)
        }

        // Saved networks submenu
        if !savedNetworks.isEmpty {
            let savedRoot = NSMenuItem(title: "已保存的网络 (\(savedNetworks.count))", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            for entry in savedNetworks {
                let isCurr = associated && entry.ssid == currentSsid
                let connectItem = NSMenuItem(
                    title: "\(entry.ssid) (\(entry.mode.uppercased()))",
                    action: (supportsSwitching && !isCurr) ? #selector(onSelectScannedNetwork(_:)) : nil,
                    keyEquivalent: ""
                )
                connectItem.target = self
                connectItem.state = isCurr ? .on : .off
                connectItem.representedObject = NetworkClickPayload(ssid: entry.ssid, mode: entry.mode, saved: true)
                sub.addItem(connectItem)
            }
            sub.addItem(.separator())
            let forgetRoot = NSMenuItem(title: "忘记已保存的网络", action: nil, keyEquivalent: "")
            let forgetSub = NSMenu()
            for entry in savedNetworks {
                let fItem = NSMenuItem(title: "忘记「\(entry.ssid)」", action: #selector(onForgetNetwork(_:)), keyEquivalent: "")
                fItem.target = self
                fItem.representedObject = entry.ssid
                forgetSub.addItem(fItem)
            }
            forgetRoot.submenu = forgetSub
            sub.addItem(forgetRoot)
            savedRoot.submenu = sub
            menu.addItem(savedRoot)
        }

        if !currentIp.isEmpty {
            let copyIp = NSMenuItem(title: "复制 IP：\(currentIp)", action: #selector(onCopyIp), keyEquivalent: "")
            copyIp.target = self
            menu.addItem(copyIp)
        }

        menu.addItem(.separator())
        let quitItem = NSMenuItem(title: "退出 Marvell Wi-Fi", action: #selector(onQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func onRefreshStatus() {
        refreshStatus(triggerScanIfStale: false)
    }

    @objc private func onScan() {
        triggerScan()
    }

    @objc private func onDisconnect() {
        busyAction = "disconnecting"
        updateIcon()
        rebuildMenu()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = DaemonClient.send(["cmd": "disconnect"], timeoutSec: 15)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busyAction = ""
                if (resp?["ok"] as? Bool) != true {
                    self.showAlert(title: "断开失败", message: (resp?["error"] as? String) ?? "无法断开当前网络")
                }
                self.refreshStatus(triggerScanIfStale: false)
            }
        }
    }

    @objc private func onResumeAutojoin() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = DaemonClient.send(["cmd": "autojoin"], timeoutSec: 10)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self?.refreshStatus(triggerScanIfStale: false)
            }
        }
    }

    @objc private func onCopyIp() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentIp, forType: .string)
    }

    @objc private func onForgetNetwork(_ sender: NSMenuItem) {
        guard let ssid = sender.representedObject as? String else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "忘记网络「\(ssid)」？"
        alert.informativeText = "将从自动连接列表和系统钥匙串中删除该网络的密码。"
        alert.addButton(withTitle: "忘记")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            _ = DaemonClient.send(["cmd": "forget", "ssid": ssid], timeoutSec: 10)
            DispatchQueue.main.async {
                self?.refreshStatus(triggerScanIfStale: false)
            }
        }
    }

    @objc private func onSelectScannedNetwork(_ sender: NSMenuItem) {
        guard let payload = sender.representedObject as? NetworkClickPayload else { return }
        if payload.mode == "open" || payload.saved {
            connectTo(ssid: payload.ssid, mode: payload.mode, passphrase: nil)
        } else {
            promptPasswordAndConnect(ssid: payload.ssid)
        }
    }

    private func promptPasswordAndConnect(ssid: String, errorHint: String? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "连接到「\(ssid)」"
        alert.informativeText = errorHint ?? "请输入 WPA2 Wi-Fi 密码（8~63 位），连接后将安全保存到系统钥匙串。"
        alert.addButton(withTitle: "连接")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 54))
        let pwField = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 280, height: 24))
        pwField.placeholderString = "Wi-Fi 密码"
        let plainField = NSTextField(frame: NSRect(x: 0, y: 28, width: 280, height: 24))
        plainField.placeholderString = "Wi-Fi 密码"
        plainField.isHidden = true

        let toggle = NSButton(checkboxWithTitle: "显示密码", target: nil, action: nil)
        toggle.frame = NSRect(x: 0, y: 2, width: 120, height: 20)

        final class ToggleHelper: NSObject {
            weak var secure: NSSecureTextField?
            weak var plain: NSTextField?
            @objc func toggled(_ sender: NSButton) {
                let show = (sender.state == .on)
                if show {
                    plain?.stringValue = secure?.stringValue ?? ""
                    secure?.isHidden = true
                    plain?.isHidden = false
                } else {
                    secure?.stringValue = plain?.stringValue ?? ""
                    plain?.isHidden = true
                    secure?.isHidden = false
                }
            }
        }
        let helper = ToggleHelper()
        helper.secure = pwField
        helper.plain = plainField
        toggle.target = helper
        toggle.action = #selector(ToggleHelper.toggled(_:))

        container.addSubview(pwField)
        container.addSubview(plainField)
        container.addSubview(toggle)
        alert.accessoryView = container
        alert.window.initialFirstResponder = pwField

        let res = alert.runModal()
        _ = helper // keep alive through modal
        guard res == .alertFirstButtonReturn else { return }

        let password = toggle.state == .on ? plainField.stringValue : pwField.stringValue
        guard password.utf8.count >= 8 && password.utf8.count <= 63 else {
            promptPasswordAndConnect(ssid: ssid, errorHint: "密码长度必须在 8~63 个字符之间，请重新输入：")
            return
        }
        connectTo(ssid: ssid, mode: "wpa2", passphrase: password)
    }

    @objc private func onJoinOther() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "加入其他网络"
        alert.informativeText = "输入目标 Wi-Fi 名称（支持隐藏网络）和加密方式。"
        alert.addButton(withTitle: "连接")
        alert.addButton(withTitle: "取消")

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 96))
        let ssidLabel = NSTextField(labelWithString: "名称:")
        ssidLabel.frame = NSRect(x: 0, y: 70, width: 52, height: 20)
        let ssidField = NSTextField(frame: NSRect(x: 56, y: 68, width: 244, height: 24))
        ssidField.placeholderString = "Wi-Fi 名称 (SSID)"

        let secLabel = NSTextField(labelWithString: "加密:")
        secLabel.frame = NSRect(x: 0, y: 38, width: 52, height: 20)
        let secPopup = NSPopUpButton(frame: NSRect(x: 56, y: 34, width: 244, height: 26))
        secPopup.addItems(withTitles: ["WPA2 个人", "无密码（开放网络）"])

        let pwLabel = NSTextField(labelWithString: "密码:")
        pwLabel.frame = NSRect(x: 0, y: 6, width: 52, height: 20)
        let pwField = NSSecureTextField(frame: NSRect(x: 56, y: 4, width: 244, height: 24))
        pwField.placeholderString = "8~63 位密码（开放网络可留空）"

        container.addSubview(ssidLabel)
        container.addSubview(ssidField)
        container.addSubview(secLabel)
        container.addSubview(secPopup)
        container.addSubview(pwLabel)
        container.addSubview(pwField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = ssidField

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let ssid = ssidField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ssid.isEmpty else { return }
        let mode = secPopup.indexOfSelectedItem == 1 ? "open" : "wpa2"
        let pw = pwField.stringValue
        connectTo(ssid: ssid, mode: mode, passphrase: pw.isEmpty ? nil : pw)
    }

    private func connectTo(ssid: String, mode: String, passphrase: String?) {
        busyAction = "connecting"
        connectingSsid = ssid
        updateIcon()
        rebuildMenu()

        var payload: [String: Any] = ["cmd": "connect", "ssid": ssid, "mode": mode]
        if let pw = passphrase {
            payload["passphrase"] = pw
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resp = DaemonClient.send(payload, timeoutSec: 45)
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.busyAction = ""
                self.connectingSsid = ""
                if (resp?["ok"] as? Bool) == true {
                    self.refreshStatus(triggerScanIfStale: false)
                } else {
                    let err = (resp?["error"] as? String) ?? "连接失败"
                    if err == "NEEDS_PASSWORD" {
                        self.promptPasswordAndConnect(ssid: ssid)
                    } else {
                        self.refreshStatus(triggerScanIfStale: false)
                        self.showAlert(title: "无法连接到「\(ssid)」", message: err)
                    }
                }
            }
        }
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "好")
        alert.runModal()
    }

    @objc private func onQuit() {
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
