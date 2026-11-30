import Foundation
import Darwin

// Root LaunchDaemon for MarvellW8897:
// - Boot-time & multi-network auto-join with DHCP verification
// - Unix socket IPC (/var/run/marvellw8897.sock, root:admin 0660) for MarvellWiFi.app & marvell-wifi CLI

struct SavedNetwork: Codable, Equatable {
    var ssid: String
    var mode: String // "wpa2" | "open"
}

struct CommandResult {
    let status: Int32
    let stdout: String
    let stderr: String
}

final class MarvellWifiDaemon {
    let agentDir = "/Library/Application Support/MarvellW8897"
    var loaderPath: String { "\(agentDir)/marvell_fwupload" }
    var keychainPath: String { "\(agentDir)/marvell_wifi_keychain" }
    var networksFile: String { "\(agentDir)/networks.json" }
    var credentialsFile: String { "\(agentDir)/credentials.json" }
    var legacySsidFile: String { "\(agentDir)/ssid" }
    var legacyModeFile: String { "\(agentDir)/mode" }
    let socketPath = "/var/run/marvellw8897.sock"

    let wifiQueue = DispatchQueue(label: "org.marvellw8897.wifi", qos: .userInitiated)
    let stateLock = NSLock()

    var manualDisconnect: Bool = false
    var busyAction: String? = nil
    var connectingSsid: String? = nil
    var lastError: String? = nil
    var cachedScanNetworks: [[String: Any]] = []
    var lastScanTimestamp: Double = 0
    var savedNetworks: [SavedNetwork] = []
    var credentials: [String: String] = [:]
    var serverFd: Int32 = -1

    func log(_ msg: String) {
        let ts = ISO8601DateFormatter().string(from: Date())
        let line = "[\(ts)] marvell_wifi_daemon: \(msg)\n"
        fputs(line, stderr)
        fflush(stderr)
    }

    func runProcess(_ path: String, args: [String], stdinData: Data? = nil, timeout: TimeInterval = 15.0) -> CommandResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe? = nil
        if stdinData != nil {
            inPipe = Pipe()
            proc.standardInput = inPipe
        }

        do {
            try proc.run()
        } catch {
            return CommandResult(status: 127, stdout: "", stderr: error.localizedDescription)
        }

        if let data = stdinData, let ip = inPipe {
            ip.fileHandleForWriting.write(data)
            try? ip.fileHandleForWriting.close()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            usleep(20_000)
        }
        if proc.isRunning {
            proc.terminate()
            usleep(100_000)
            if proc.isRunning {
                kill(proc.processIdentifier, SIGKILL)
            }
        }
        proc.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return CommandResult(
            status: proc.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }

    func loadSavedNetworks() {
        let fm = FileManager.default
        if let credData = fm.contents(atPath: credentialsFile),
           let decodedCreds = try? JSONDecoder().decode([String: String].self, from: credData) {
            stateLock.lock()
            credentials = decodedCreds
            stateLock.unlock()
        }
        if let data = fm.contents(atPath: networksFile),
           let decoded = try? JSONDecoder().decode([SavedNetwork].self, from: data) {
            stateLock.lock()
            savedNetworks = decoded
            stateLock.unlock()
            return
        }
        // Migrate legacy single-SSID configuration if present
        if let rawSsid = try? String(contentsOfFile: legacySsidFile, encoding: .utf8),
           let rawMode = try? String(contentsOfFile: legacyModeFile, encoding: .utf8) {
            let ssid = rawSsid.trimmingCharacters(in: .whitespacesAndNewlines)
            let mode = rawMode.trimmingCharacters(in: .whitespacesAndNewlines)
            if !ssid.isEmpty && (mode == "wpa2" || mode == "open") {
                stateLock.lock()
                savedNetworks = [SavedNetwork(ssid: ssid, mode: mode)]
                stateLock.unlock()
                persistSavedNetworks()
                log("Migrated legacy autojoin SSID: \(ssid) (\(mode))")
            }
        }
    }

    func persistCredentials() {
        stateLock.lock()
        let copy = credentials
        stateLock.unlock()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(copy) {
            let tmpPath = "\(credentialsFile).tmp"
            FileManager.default.createFile(atPath: tmpPath, contents: data, attributes: [.posixPermissions: 0o600])
            chown(tmpPath, 0, 0)
            chmod(tmpPath, 0o600)
            rename(tmpPath, credentialsFile)
        }
    }

    func persistSavedNetworks() {
        stateLock.lock()
        let list = savedNetworks
        stateLock.unlock()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(list) {
            let tmpPath = "\(networksFile).tmp"
            FileManager.default.createFile(atPath: tmpPath, contents: data, attributes: [.posixPermissions: 0o600])
            chown(tmpPath, 0, 0)
            rename(tmpPath, networksFile)
        }
        if let top = list.first {
            try? "\(top.ssid)\n".write(toFile: legacySsidFile, atomically: true, encoding: .utf8)
            try? "\(top.mode)\n".write(toFile: legacyModeFile, atomically: true, encoding: .utf8)
            chmod(legacySsidFile, 0o600)
            chmod(legacyModeFile, 0o600)
            chown(legacySsidFile, 0, 0)
            chown(legacyModeFile, 0, 0)
        } else {
            unlink(legacySsidFile)
            unlink(legacyModeFile)
        }
    }

    func promoteNetwork(ssid: String, mode: String) {
        stateLock.lock()
        savedNetworks.removeAll { $0.ssid == ssid }
        savedNetworks.insert(SavedNetwork(ssid: ssid, mode: mode), at: 0)
        stateLock.unlock()
        persistSavedNetworks()
    }

    func removeNetwork(ssid: String) {
        stateLock.lock()
        savedNetworks.removeAll { $0.ssid == ssid }
        stateLock.unlock()
        persistSavedNetworks()
    }

    func getSavedNetworksSnapshot() -> [SavedNetwork] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return savedNetworks
    }

    func isCoreReady() -> Bool {
        let res = runProcess(loaderPath, args: ["--status"], timeout: 3.0)
        return res.status == 0 && res.stdout.contains("registered=1 initComplete=1 initStatus=0")
    }

    func getInterface() -> String? {
        let res = runProcess(loaderPath, args: ["--interface"], timeout: 3.0)
        guard res.status == 0 else { return nil }
        let iface = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard iface.hasPrefix("en"), iface.count >= 3 else { return nil }
        return iface
    }

    func getIpv4Address(_ iface: String) -> String? {
        let res = runProcess("/usr/sbin/ipconfig", args: ["getifaddr", iface], timeout: 3.0)
        guard res.status == 0 else { return nil }
        let ip = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if ip.isEmpty || ip == "0.0.0.0" || ip.hasPrefix("169.254.") {
            return nil
        }
        return ip
    }

    func hasValidDhcpLease(_ iface: String) -> Bool {
        guard getIpv4Address(iface) != nil else { return false }
        let res = runProcess("/usr/sbin/ipconfig", args: ["getoption", iface, "server_identifier"], timeout: 3.0)
        return res.status == 0 && !res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func getRouter(_ iface: String) -> String? {
        let res = runProcess("/usr/sbin/ipconfig", args: ["getoption", iface, "router"], timeout: 3.0)
        guard res.status == 0 else { return nil }
        let gw = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return gw.isEmpty ? nil : gw
    }

    func ensureDhcp(_ iface: String, waitSeconds: Int = 12) -> String? {
        if hasValidDhcpLease(iface), let ip = getIpv4Address(iface) {
            return ip
        }
        _ = runProcess("/sbin/ifconfig", args: [iface, "up"], timeout: 3.0)
        _ = runProcess("/usr/sbin/ipconfig", args: ["set", iface, "DHCP"], timeout: 5.0)
        for _ in 0..<waitSeconds {
            if hasValidDhcpLease(iface), let ip = getIpv4Address(iface) {
                return ip
            }
            usleep(1_000_000)
        }
        return getIpv4Address(iface)
    }

    func readDriverConnectionInfo() -> (supportsSwitching: Bool, info: [String: Any]) {
        let res = runProcess(loaderPath, args: ["--connection-info-json"], timeout: 3.0)
        if res.status == 0,
           let data = res.stdout.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return (true, obj)
        }
        // Fallback for 1.0.2 driver (selector 19 returns kIOReturnUnsupported -> exit 3)
        let st = runProcess(loaderPath, args: ["--connect-status"], timeout: 3.0)
        var assoc = false
        var phase = 0
        var mlanStatus = 0
        if st.status == 0 {
            for part in st.stdout.split(whereSeparator: { $0.isWhitespace }) {
                let kv = part.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    if kv[0] == "associated" { assoc = (kv[1] == "1") }
                    if kv[0] == "connectPhase" { phase = Int(kv[1]) ?? 0 }
                    if kv[0] == "mlanStatus" { mlanStatus = Int(kv[1]) ?? 0 }
                }
            }
        }
        let fallbackSsid = assoc ? (getSavedNetworksSnapshot().first?.ssid ?? "") : ""
        return (false, [
            "associated": assoc,
            "connectPhase": phase,
            "disconnectPending": false,
            "mlanStatus": mlanStatus,
            "ssid": fallbackSsid,
            "channel": 0,
            "rssi": 0,
            "security": 0,
            "securityName": assoc ? "WPA2" : "Unknown",
            "bssid": "00:00:00:00:00:00"
        ])
    }

    func buildStatusResponse() -> [String: Any] {
        let ready = isCoreReady()
        let iface = ready ? getInterface() : nil
        let (supportsSwitching, conn) = ready ? readDriverConnectionInfo() : (false, [:] as [String: Any])
        let associated = (conn["associated"] as? Bool) ?? false
        let ip = (iface != nil && associated) ? getIpv4Address(iface!) : nil
        let router = (iface != nil && associated) ? getRouter(iface!) : nil

        stateLock.lock()
        let manual = manualDisconnect
        let busy = busyAction
        let connSsid = connectingSsid
        let err = lastError
        let saved = savedNetworks.map { ["ssid": $0.ssid, "mode": $0.mode] }
        let cached = cachedScanNetworks
        let scanTs = lastScanTimestamp
        stateLock.unlock()

        var resp: [String: Any] = [
            "ok": true,
            "driverReady": ready,
            "supportsSwitching": supportsSwitching,
            "associated": associated,
            "connectPhase": (conn["connectPhase"] as? Int) ?? 0,
            "disconnectPending": (conn["disconnectPending"] as? Bool) ?? false,
            "ssid": (conn["ssid"] as? String) ?? "",
            "channel": (conn["channel"] as? Int) ?? 0,
            "rssi": (conn["rssi"] as? Int) ?? 0,
            "securityName": (conn["securityName"] as? String) ?? "",
            "bssid": (conn["bssid"] as? String) ?? "",
            "interface": iface ?? "",
            "ip": ip ?? "",
            "router": router ?? "",
            "manualDisconnect": manual,
            "busyAction": busy ?? "",
            "connectingSsid": connSsid ?? "",
            "lastError": err ?? "",
            "savedNetworks": saved,
            "cachedNetworks": cached,
            "lastScanTimestamp": scanTs
        ]
        if !ready {
            resp["error"] = "Marvell 网卡驱动未就绪"
        }
        return resp
    }

    func performScan() -> [String: Any] {
        guard isCoreReady() else {
            return ["ok": false, "error": "Marvell 网卡驱动未就绪"]
        }
        let (supportsSwitching, conn) = readDriverConnectionInfo()
        guard supportsSwitching else {
            return ["ok": false, "error": "当前加载的是旧版驱动（1.0.2），需要从含 1.0.3 的测试 U 盘引导后才能扫描和热切换"]
        }

        let trigger = runProcess(loaderPath, args: ["--scan"], timeout: 5.0)
        if trigger.status != 0 {
            // Even if busy, wait briefly and read results
            usleep(500_000)
        }

        // Wait up to 7 seconds for scan completion
        for _ in 0..<28 {
            usleep(250_000)
            let st = runProcess(loaderPath, args: ["--scan-status"], timeout: 3.0)
            if st.status == 0 && st.stdout.contains("scanPhase=2") && st.stdout.contains("resultPhase=2") {
                break
            }
        }

        let res = runProcess(loaderPath, args: ["--scan-results-json"], timeout: 5.0)
        guard res.status == 0,
              let data = res.stdout.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawList = parsed["networks"] as? [[String: Any]] else {
            return ["ok": false, "error": "读取扫描结果失败：\(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"]
        }

        let savedSet = Set(getSavedNetworksSnapshot().map { $0.ssid })
        let currentSsid = ((conn["associated"] as? Bool) == true) ? ((conn["ssid"] as? String) ?? "") : ""

        let annotated: [[String: Any]] = rawList.map { item in
            var copy = item
            let ssid = (item["ssid"] as? String) ?? ""
            let isSaved = savedSet.contains(ssid) && (
                (item["security"] as? Int) == 0 || hasKeychainPassword(ssid: ssid)
            )
            copy["saved"] = isSaved
            copy["connected"] = (!currentSsid.isEmpty && ssid == currentSsid)
            return copy
        }

        stateLock.lock()
        cachedScanNetworks = annotated
        lastScanTimestamp = Date().timeIntervalSince1970
        stateLock.unlock()

        return ["ok": true, "networks": annotated]
    }

    func disconnectSync() -> Bool {
        let res = runProcess(loaderPath, args: ["--disconnect"], timeout: 5.0)
        if res.status == 3 {
            return false
        }
        for _ in 0..<25 {
            let (_, info) = readDriverConnectionInfo()
            let assoc = (info["associated"] as? Bool) ?? false
            let pend = (info["disconnectPending"] as? Bool) ?? false
            if !assoc && !pend {
                return true
            }
            usleep(200_000)
        }
        return false
    }

    func performDisconnect() -> [String: Any] {
        guard isCoreReady() else {
            return ["ok": false, "error": "Marvell 网卡驱动未就绪"]
        }
        let (supportsSwitching, _) = readDriverConnectionInfo()
        guard supportsSwitching else {
            return ["ok": false, "error": "当前加载的是 1.0.2 驱动，不支持主动断开，请使用 1.0.3 驱动"]
        }

        stateLock.lock()
        manualDisconnect = true
        busyAction = "disconnecting"
        connectingSsid = nil
        lastError = nil
        stateLock.unlock()
        defer {
            stateLock.lock()
            busyAction = nil
            stateLock.unlock()
        }

        let ok = disconnectSync()
        if ok {
            log("Disconnected by user request")
            return ["ok": true]
        } else {
            stateLock.lock()
            lastError = "断开超时"
            stateLock.unlock()
            return ["ok": false, "error": "断开连接超时"]
        }
    }

    func storeKeychainPassword(ssid: String, passphrase: String) -> Bool {
        stateLock.lock()
        credentials[ssid] = passphrase
        stateLock.unlock()
        persistCredentials()
        // Best-effort sync to System Keychain as well (ignore ACL conflicts on legacy items)
        if let data = "\(passphrase)\n".data(using: .utf8) {
            _ = runProcess(keychainPath, args: ["store-stdin", ssid], stdinData: data, timeout: 5.0)
        }
        return true
    }

    func hasKeychainPassword(ssid: String) -> Bool {
        stateLock.lock()
        let hasLocal = (credentials[ssid]?.isEmpty == false)
        stateLock.unlock()
        if hasLocal { return true }
        let res = runProcess(keychainPath, args: ["read", ssid], timeout: 5.0)
        if res.status == 0 {
            let pw = res.stdout.trimmingCharacters(in: .newlines)
            if pw.utf8.count >= 8 && pw.utf8.count <= 63 {
                stateLock.lock()
                credentials[ssid] = pw
                stateLock.unlock()
                persistCredentials()
                return true
            }
        }
        return false
    }

    func readKeychainPassword(ssid: String) -> Data? {
        stateLock.lock()
        let localPw = credentials[ssid]
        stateLock.unlock()
        if let pw = localPw, !pw.isEmpty {
            return "\(pw)\n".data(using: .utf8)
        }
        let res = runProcess(keychainPath, args: ["read", ssid], timeout: 5.0)
        guard res.status == 0, !res.stdout.isEmpty else { return nil }
        let pw = res.stdout.trimmingCharacters(in: .newlines)
        if pw.utf8.count >= 8 && pw.utf8.count <= 63 {
            stateLock.lock()
            credentials[ssid] = pw
            stateLock.unlock()
            persistCredentials()
            return "\(pw)\n".data(using: .utf8)
        }
        return nil
    }

    func performConnect(ssid: String, mode: String, passphrase: String?) -> [String: Any] {
        guard isCoreReady() else {
            return ["ok": false, "error": "Marvell 网卡驱动未就绪"]
        }
        let ssidBytes = ssid.utf8.count
        guard ssidBytes >= 1 && ssidBytes <= 32 && !ssid.contains("\n") else {
            return ["ok": false, "error": "Wi-Fi 名称长度需在 1~32 字节之间"]
        }
        let cleanMode = (mode == "open") ? "open" : "wpa2"

        if cleanMode == "wpa2" {
            if let pw = passphrase, !pw.isEmpty {
                let pwLen = pw.utf8.count
                guard pwLen >= 8 && pwLen <= 63 && !pw.contains("\n") else {
                    return ["ok": false, "error": "WPA2 密码长度需在 8~63 字符之间"]
                }
                guard storeKeychainPassword(ssid: ssid, passphrase: pw) else {
                    return ["ok": false, "error": "写入系统钥匙串失败"]
                }
            } else if !hasKeychainPassword(ssid: ssid) {
                return ["ok": false, "error": "NEEDS_PASSWORD"]
            }
        }

        let (supportsSwitching, conn) = readDriverConnectionInfo()
        let currentlyAssoc = (conn["associated"] as? Bool) ?? false
        let currentPhase = (conn["connectPhase"] as? Int) ?? 0

        if currentlyAssoc && !supportsSwitching {
            return ["ok": false, "error": "当前加载的是 1.0.2 驱动，已连接时无法热切换；请先重启从含 1.0.3 的测试 U 盘引导"]
        }

        stateLock.lock()
        manualDisconnect = false
        busyAction = "connecting"
        connectingSsid = ssid
        lastError = nil
        stateLock.unlock()

        defer {
            stateLock.lock()
            busyAction = nil
            connectingSsid = nil
            stateLock.unlock()
        }

        // Save/promote to top priority immediately so boot auto-join matches user's intent
        promoteNetwork(ssid: ssid, mode: cleanMode)

        if currentlyAssoc || currentPhase == 10 {
            log("Disconnecting current Wi-Fi before switching to \(ssid)")
            guard disconnectSync() else {
                stateLock.lock()
                lastError = "断开当前网络失败"
                stateLock.unlock()
                return ["ok": false, "error": "断开当前网络失败，请重试"]
            }
            usleep(350_000)
        } else if currentPhase >= 1 && currentPhase <= 9 {
            for _ in 0..<20 {
                let (_, st) = readDriverConnectionInfo()
                let ph = (st["connectPhase"] as? Int) ?? 0
                if ph == 0 || ph >= 11 { break }
                usleep(250_000)
            }
        }

        let connectRes: CommandResult
        if cleanMode == "open" {
            connectRes = runProcess(loaderPath, args: ["--connect-open", ssid], timeout: 8.0)
        } else {
            guard let pwData = readKeychainPassword(ssid: ssid) else {
                stateLock.lock()
                lastError = "无法从系统钥匙串读取密码"
                stateLock.unlock()
                return ["ok": false, "error": "无法从系统钥匙串读取密码"]
            }
            connectRes = runProcess(loaderPath, args: ["--connect", ssid], stdinData: pwData, timeout: 8.0)
        }

        if connectRes.status != 0 {
            let msg = "发起连接失败：\(connectRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
            stateLock.lock()
            lastError = msg
            stateLock.unlock()
            return ["ok": false, "error": msg]
        }

        log("Association requested for \(ssid) (\(cleanMode))")

        var associated = false
        var failed = false
        for _ in 0..<60 {
            usleep(400_000)
            let st = runProcess(loaderPath, args: ["--connect-status"], timeout: 3.0)
            if st.status == 0 {
                if st.stdout.contains("associated=1") {
                    associated = true
                    break
                }
                if st.stdout.contains("connectPhase=12") {
                    failed = true
                    break
                }
            }
        }

        guard associated else {
            let msg = failed ? "连接 \(ssid) 失败（密码错误或目标网络不可达）" : "连接 \(ssid) 超时"
            stateLock.lock()
            lastError = msg
            stateLock.unlock()
            log(msg)
            return ["ok": false, "error": msg]
        }

        guard let iface = getInterface() else {
            return ["ok": true, "ssid": ssid, "interface": "", "ip": ""]
        }

        // Force fresh DHCP lease on the newly associated network
        _ = runProcess("/sbin/ifconfig", args: [iface, "up"], timeout: 3.0)
        _ = runProcess("/usr/sbin/ipconfig", args: ["set", iface, "DHCP"], timeout: 5.0)
        var ip: String? = nil
        for _ in 0..<15 {
            if hasValidDhcpLease(iface), let addr = getIpv4Address(iface) {
                ip = addr
                break
            }
            usleep(1_000_000)
        }

        log("Connected to \(ssid) on \(iface), ip=\(ip ?? "pending")")
        return [
            "ok": true,
            "ssid": ssid,
            "interface": iface,
            "ip": ip ?? ""
        ]
    }

    func performForget(ssid: String) -> [String: Any] {
        removeNetwork(ssid: ssid)
        stateLock.lock()
        credentials.removeValue(forKey: ssid)
        stateLock.unlock()
        persistCredentials()
        _ = runProcess(keychainPath, args: ["delete", ssid], timeout: 5.0)
        log("Forgot network \(ssid)")
        return ["ok": true]
    }

    func autoJoinTick() {
        stateLock.lock()
        let skip = manualDisconnect || (busyAction != nil)
        stateLock.unlock()
        if skip { return }

        guard isCoreReady(), let iface = getInterface() else { return }

        let (supportsSwitching, conn) = readDriverConnectionInfo()
        let assoc = (conn["associated"] as? Bool) ?? false
        let phase = (conn["connectPhase"] as? Int) ?? 0
        let discPending = (conn["disconnectPending"] as? Bool) ?? false

        if assoc {
            if !hasValidDhcpLease(iface) {
                log("Associated on \(iface) without DHCP lease; requesting DHCP")
                _ = ensureDhcp(iface, waitSeconds: 10)
            }
            return
        }

        if discPending || (phase >= 1 && phase <= 10) {
            return
        }

        let saved = getSavedNetworksSnapshot().filter {
            $0.mode == "open" || hasKeychainPassword(ssid: $0.ssid)
        }
        guard !saved.isEmpty else { return }

        var chosen: SavedNetwork = saved[0]
        if saved.count > 1 && supportsSwitching {
            let scanResp = performScan()
            if let nets = scanResp["networks"] as? [[String: Any]], !nets.isEmpty {
                let visible = Set(nets.compactMap { $0["ssid"] as? String })
                if let match = saved.first(where: { visible.contains($0.ssid) }) {
                    chosen = match
                }
            }
        }

        log("Auto-joining \(chosen.ssid) (\(chosen.mode))")
        _ = performConnect(ssid: chosen.ssid, mode: chosen.mode, passphrase: nil)
    }

    func isPeerAuthorized(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return false }
        if uid == 0 { return true }
        guard let adminGrp = getgrnam("admin") else { return false }
        let adminGid = adminGrp.pointee.gr_gid
        if gid == adminGid { return true }
        guard let pw = getpwuid(uid) else { return false }
        var ngroups: Int32 = 64
        var groups = [Int32](repeating: 0, count: 64)
        if getgrouplist(pw.pointee.pw_name, Int32(pw.pointee.pw_gid), &groups, &ngroups) >= 0 {
            for i in 0..<Int(ngroups) {
                if UInt32(bitPattern: groups[i]) == adminGid {
                    return true
                }
            }
        }
        return false
    }

    func writeJsonResponse(_ fd: Int32, obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    func handleClient(_ clientFd: Int32) {
        defer { Darwin.close(clientFd) }

        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        guard isPeerAuthorized(clientFd) else {
            writeJsonResponse(clientFd, obj: ["ok": false, "error": "仅管理员用户可控制 Marvell Wi-Fi"])
            return
        }

        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while buffer.count < 16384 {
            let n = Darwin.read(clientFd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk[0..<n])
            if buffer.contains(0x0A) { break }
        }
        guard !buffer.isEmpty,
              let req = try? JSONSerialization.jsonObject(with: buffer) as? [String: Any],
              let cmd = req["cmd"] as? String else {
            writeJsonResponse(clientFd, obj: ["ok": false, "error": "无效请求"])
            return
        }

        switch cmd {
        case "status":
            let resp = buildStatusResponse()
            writeJsonResponse(clientFd, obj: resp)

        case "scan":
            var resp: [String: Any] = [:]
            wifiQueue.sync { resp = self.performScan() }
            writeJsonResponse(clientFd, obj: resp)

        case "connect":
            let ssid = (req["ssid"] as? String) ?? ""
            let mode = (req["mode"] as? String) ?? "wpa2"
            let pass = req["passphrase"] as? String
            var resp: [String: Any] = [:]
            wifiQueue.sync { resp = self.performConnect(ssid: ssid, mode: mode, passphrase: pass) }
            writeJsonResponse(clientFd, obj: resp)

        case "disconnect":
            var resp: [String: Any] = [:]
            wifiQueue.sync { resp = self.performDisconnect() }
            writeJsonResponse(clientFd, obj: resp)

        case "forget":
            let ssid = (req["ssid"] as? String) ?? ""
            var resp: [String: Any] = [:]
            wifiQueue.sync { resp = self.performForget(ssid: ssid) }
            writeJsonResponse(clientFd, obj: resp)

        case "autojoin":
            stateLock.lock()
            manualDisconnect = false
            stateLock.unlock()
            wifiQueue.async { self.autoJoinTick() }
            writeJsonResponse(clientFd, obj: ["ok": true])

        default:
            writeJsonResponse(clientFd, obj: ["ok": false, "error": "未知命令：\(cmd)"])
        }
    }

    func startSocketServer() -> Bool {
        unlink(socketPath)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            log("socket() failed: \(errno)")
            return false
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.copyBytes(from: pathBytes)
            buf[pathBytes.count] = 0
        }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0 else {
            log("bind() failed: \(errno)")
            Darwin.close(fd)
            return false
        }

        let adminGid: gid_t = getgrnam("admin")?.pointee.gr_gid ?? 80
        chown(socketPath, 0, adminGid)
        chmod(socketPath, 0o660)

        guard Darwin.listen(fd, 16) == 0 else {
            log("listen() failed: \(errno)")
            Darwin.close(fd)
            return false
        }

        serverFd = fd
        log("Listening on \(socketPath) (root:admin 0660)")

        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let client = Darwin.accept(fd, nil, nil)
                if client < 0 {
                    if errno == EINTR { continue }
                    usleep(50_000)
                    continue
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    self.handleClient(client)
                }
            }
        }
        return true
    }

    func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        loadSavedNetworks()
        _ = startSocketServer()

        // Boot-time quick trigger after 2 seconds
        wifiQueue.asyncAfter(deadline: .now() + 2.0) {
            self.autoJoinTick()
        }

        // Periodic auto-join & DHCP health check every 15 seconds
        let timer = DispatchSource.makeTimerSource(queue: wifiQueue)
        timer.schedule(deadline: .now() + 15.0, repeating: 15.0)
        timer.setEventHandler {
            self.autoJoinTick()
        }
        timer.resume()

        dispatchMain()
    }
}

let daemon = MarvellWifiDaemon()
daemon.run()
