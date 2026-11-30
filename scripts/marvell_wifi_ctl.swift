import Foundation
import Darwin

// Non-root CLI client for MarvellW8897 daemon (/var/run/marvellw8897.sock)

let socketPath = "/var/run/marvellw8897.sock"

func sendRequest(_ payload: [String: Any], timeoutSec: Int = 40) -> [String: Any]? {
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
        fputs("错误：无法创建 Unix Socket\n", stderr)
        return nil
    }
    defer { Darwin.close(fd) }

    var tv = timeval(tv_sec: timeoutSec, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { buf in
        buf.copyBytes(from: pathBytes)
        buf[pathBytes.count] = 0
    }

    let rc = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else {
        fputs("错误：无法连接到 Marvell Wi-Fi 后台服务（请先运行 安装随切WiFi工具.command）。\n", stderr)
        return nil
    }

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
    var buf = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n <= 0 { break }
        respData.append(contentsOf: buf[0..<n])
        if respData.contains(0x0A) { break }
    }
    return (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any]
}

func readHiddenPassword(prompt: String) -> String? {
    var oldTerm = termios()
    let isTty = isatty(STDIN_FILENO) != 0
    if isTty {
        tcgetattr(STDIN_FILENO, &oldTerm)
        var noEcho = oldTerm
        noEcho.c_lflag &= ~UInt(ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &noEcho)
        fputs(prompt, stderr)
        fflush(stderr)
    }
    let line = readLine(strippingNewline: true)
    if isTty {
        tcsetattr(STDIN_FILENO, TCSANOW, &oldTerm)
        fputs("\n", stderr)
    }
    return line
}

func usage() {
    let msg = """
    用法: marvell-wifi <命令> [参数]
      status                      查看当前连接状态与 IP
      scan                        扫描附近 Wi-Fi 网络
      connect [--open] <SSID>     连接或切换到指定 Wi-Fi（未保存时提示输入密码）
      disconnect                  断开当前 Wi-Fi
      autojoin                    恢复自动连接已保存网络
      list                        查看已保存的 Wi-Fi 列表（按优先级排序）
      forget <SSID>               忘记指定 Wi-Fi 及钥匙串密码
    """
    print(msg)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let cmd = args.first else {
    usage()
    exit(2)
}

switch cmd {
case "status":
    guard let resp = sendRequest(["cmd": "status"], timeoutSec: 10) else { exit(1) }
    let ready = (resp["driverReady"] as? Bool) ?? false
    let sw = (resp["supportsSwitching"] as? Bool) ?? false
    let assoc = (resp["associated"] as? Bool) ?? false
    let ssid = (resp["ssid"] as? String) ?? ""
    let iface = (resp["interface"] as? String) ?? ""
    let ip = (resp["ip"] as? String) ?? ""
    let ch = (resp["channel"] as? Int) ?? 0
    let rssi = (resp["rssi"] as? Int) ?? 0
    let manual = (resp["manualDisconnect"] as? Bool) ?? false
    print("驱动就绪: \(ready ? "是" : "否")（热切换支持: \(sw ? "1.0.3+" : "否，当前 1.0.2")）")
    if assoc {
        let band = ch > 14 ? "5 GHz" : (ch > 0 ? "2.4 GHz" : "")
        let extra = ch > 0 ? " · \(band) 信道 \(ch) · \(rssi) dBm" : ""
        print("当前网络: \(ssid.isEmpty ? "(已连接)" : ssid)\(extra)")
        print("接口 / IP: \(iface) / \(ip.isEmpty ? "获取中" : ip)")
    } else {
        print("当前状态: 未连接\(manual ? "（已手动断开）" : "")")
    }

case "scan":
    print("正在扫描附近 Wi-Fi...")
    guard let resp = sendRequest(["cmd": "scan"], timeoutSec: 15) else { exit(1) }
    guard (resp["ok"] as? Bool) == true, let nets = resp["networks"] as? [[String: Any]] else {
        fputs("扫描失败: \((resp["error"] as? String) ?? "未知错误")\n", stderr)
        exit(1)
    }
    if nets.isEmpty {
        print("未扫描到附近网络。")
    } else {
        print("   SSID\t信号\t频段\t加密\t备注")
        for n in nets {
            let ssid = (n["ssid"] as? String) ?? ""
            let rssi = (n["rssi"] as? Int) ?? 0
            let has5 = (n["has5G"] as? Bool) ?? false
            let has24 = (n["has24G"] as? Bool) ?? false
            let band = (has5 && has24) ? "双频" : (has5 ? "5G" : "2.4G")
            let sec = (n["securityName"] as? String) ?? ""
            let conn = (n["connected"] as? Bool) ?? false
            let saved = (n["saved"] as? Bool) ?? false
            let mark = conn ? "*" : (saved ? "+" : " ")
            let note = conn ? "当前已连接" : (saved ? "已保存" : "")
            print("\(mark)  \(ssid)\t\(rssi) dBm\t\(band)\t\(sec)\t\(note)")
        }
    }

case "connect":
    var mode = "wpa2"
    var ssid = ""
    if args.count == 2 {
        ssid = args[1]
    } else if args.count == 3 && args[1] == "--open" {
        mode = "open"
        ssid = args[2]
    } else {
        usage()
        exit(2)
    }
    print("正在连接 \(ssid)...")
    var payload: [String: Any] = ["cmd": "connect", "ssid": ssid, "mode": mode]
    guard var resp = sendRequest(payload, timeoutSec: 45) else { exit(1) }
    if (resp["ok"] as? Bool) != true && (resp["error"] as? String) == "NEEDS_PASSWORD" {
        guard let pw = readHiddenPassword(prompt: "请输入 \(ssid) 的 Wi-Fi 密码: "), !pw.isEmpty else {
            fputs("已取消。\n", stderr)
            exit(1)
        }
        payload["passphrase"] = pw
        guard let resp2 = sendRequest(payload, timeoutSec: 45) else { exit(1) }
        resp = resp2
    }
    if (resp["ok"] as? Bool) == true {
        let iface = (resp["interface"] as? String) ?? ""
        let ip = (resp["ip"] as? String) ?? ""
        print("已连接到 \(ssid)（\(iface): \(ip.isEmpty ? "等待 DHCP" : ip)）")
    } else {
        fputs("连接失败: \((resp["error"] as? String) ?? "未知错误")\n", stderr)
        exit(1)
    }

case "disconnect":
    guard let resp = sendRequest(["cmd": "disconnect"], timeoutSec: 15) else { exit(1) }
    if (resp["ok"] as? Bool) == true {
        print("已断开 Wi-Fi。")
    } else {
        fputs("断开失败: \((resp["error"] as? String) ?? "未知错误")\n", stderr)
        exit(1)
    }

case "autojoin":
    guard let resp = sendRequest(["cmd": "autojoin"], timeoutSec: 10) else { exit(1) }
    if (resp["ok"] as? Bool) == true {
        print("已恢复自动连接。")
    } else {
        fputs("操作失败: \((resp["error"] as? String) ?? "未知错误")\n", stderr)
        exit(1)
    }

case "list":
    guard let resp = sendRequest(["cmd": "status"], timeoutSec: 10),
          let saved = resp["savedNetworks"] as? [[String: Any]] else { exit(1) }
    if saved.isEmpty {
        print("暂无已保存网络。")
    } else {
        for (idx, item) in saved.enumerated() {
            let ssid = (item["ssid"] as? String) ?? ""
            let mode = (item["mode"] as? String) ?? "wpa2"
            print("\(idx + 1). \(ssid) (\(mode.uppercased()))")
        }
    }

case "forget":
    guard args.count == 2 else { usage(); exit(2) }
    let ssid = args[1]
    guard let resp = sendRequest(["cmd": "forget", "ssid": ssid], timeoutSec: 10) else { exit(1) }
    if (resp["ok"] as? Bool) == true {
        print("已忘记 \(ssid)。")
    } else {
        fputs("操作失败: \((resp["error"] as? String) ?? "未知错误")\n", stderr)
        exit(1)
    }

default:
    usage()
    exit(2)
}
