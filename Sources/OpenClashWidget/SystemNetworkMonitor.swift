import Foundation
import Network

final class SystemNetworkMonitor {
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "io.github.openclashwidget.netmonitor")
    private var debounceWorkItem: DispatchWorkItem?
    var onNetworkChanged: (() -> Void)?

    func start() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.onNetworkChanged?()
            }
            self.debounceWorkItem = item
            self.monitorQueue.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func stop() {
        debounceWorkItem?.cancel()
        pathMonitor.cancel()
    }

    func collectDiagnostics(expectedSoftRouterHost: String?) async -> NetworkDiagnostics {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                autoreleasepool {
                    let diag = Self.collectSync(expectedSoftRouterHost: expectedSoftRouterHost)
                    continuation.resume(returning: diag)
                }
            }
        }
    }

    /// 极轻量快检：仅跑一次 `scutil --dns`，用于 5~10 秒高频轮询中实时捕捉 DNS 丢失
    func quickCheckGlobalDNS() async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                autoreleasepool {
                    let dnsOut = Self.runProcess("/usr/sbin/scutil", ["--dns"]).stdout
                    let (globalDNS, _) = Self.parseScutilDNS(dnsOut)
                    continuation.resume(returning: globalDNS)
                }
            }
        }
    }

    func switchSystemLocation(to locationName: String) async -> (Bool, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let direct = Self.runProcess("/usr/sbin/scselect", [locationName])
                if direct.exitCode == 0 {
                    continuation.resume(returning: (true, "已切换系统网络位置到 \(locationName)"))
                    return
                }

                // 如果需要管理员权限，走标准 macOS 系统授权弹窗
                let escaped = locationName
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let script = "do shell script \"/usr/sbin/scselect \\\"\(escaped)\\\"\" with administrator privileges"
                let auth = Self.runProcess("/usr/bin/osascript", ["-e", script])
                if auth.exitCode == 0 {
                    continuation.resume(returning: (true, "已切换系统网络位置到 \(locationName)"))
                } else {
                    let msg = auth.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: (false, msg.isEmpty ? "切换系统网络位置失败" : msg))
                }
            }
        }
    }

    // MARK: - Sync Collection

    private static func collectSync(expectedSoftRouterHost: String?) -> NetworkDiagnostics {
        let currentLocation = runProcess("/usr/sbin/networksetup", ["-getcurrentlocation"])
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let allLocationsRaw = runProcess("/usr/sbin/networksetup", ["-listlocations"]).stdout
        let allLocations = allLocationsRaw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        // Default route
        let routeOut = runProcess("/sbin/route", ["-n", "get", "default"])
        let (defaultGateway, defaultInterface) = parseDefaultRoute(routeOut.stdout)

        // scutil --dns
        let dnsOut = runProcess("/usr/sbin/scutil", ["--dns"]).stdout
        let (globalDNS, scopedDNSByDevice) = parseScutilDNS(dnsOut)

        // Services & hardware ports
        let orderOut = runProcess("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).stdout
        let services = parseNetworkServiceOrder(orderOut)

        var interfaces: [NetworkInterfaceDiag] = []
        for svc in services {
            guard !svc.disabled else { continue }
            guard svc.device.hasPrefix("en") else { continue }

            let kind: InterfaceKind
            if svc.hardwarePort.localizedCaseInsensitiveContains("wi-fi") ||
                svc.serviceName.localizedCaseInsensitiveContains("wi-fi") {
                kind = .wifi
            } else {
                kind = .wired
            }

            let ifconfigOut = runProcess("/sbin/ifconfig", [svc.device]).stdout
            let isActive = ifconfigOut.contains("status: active")
            let ipFromIfconfig = parseIPv4(from: ifconfigOut)

            var ipAddress = ipFromIfconfig
            var router: String? = nil
            var manualDNS: [String] = []
            var effectiveDNS: [String] = []

            if isActive {
                let infoOut = runProcess("/usr/sbin/networksetup", ["-getinfo", svc.serviceName]).stdout
                let parsedInfo = parseServiceInfo(infoOut)
                if ipAddress == nil { ipAddress = parsedInfo.ip }
                router = parsedInfo.router

                let dnsSrvOut = runProcess("/usr/sbin/networksetup", ["-getdnsservers", svc.serviceName]).stdout
                manualDNS = parseManualDNS(dnsSrvOut)

                if let scoped = scopedDNSByDevice[svc.device], !scoped.isEmpty {
                    effectiveDNS = scoped
                } else if !manualDNS.isEmpty {
                    effectiveDNS = manualDNS
                } else {
                    let dhcpDNS = runProcess("/usr/sbin/ipconfig", ["getoption", svc.device, "domain_name_server"])
                        .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !dhcpDNS.isEmpty {
                        effectiveDNS = dhcpDNS
                            .components(separatedBy: CharacterSet(charactersIn: ", \n\t"))
                            .filter { !$0.isEmpty }
                    } else if svc.device == defaultInterface && !globalDNS.isEmpty {
                        effectiveDNS = globalDNS
                    }
                }
            }

            let isDef = (svc.device == defaultInterface)
            if isActive || kind == .wifi || isDef {
                interfaces.append(NetworkInterfaceDiag(
                    serviceName: svc.serviceName,
                    hardwarePort: svc.hardwarePort,
                    device: svc.device,
                    kind: kind,
                    isActive: isActive && (ipAddress != nil),
                    ipAddress: ipAddress,
                    router: router,
                    manualDNS: manualDNS,
                    effectiveDNS: effectiveDNS,
                    isDefaultRouteInterface: isDef
                ))
            }
        }

        // Deduplicate by device (keep active / first)
        var seenDevices = Set<String>()
        interfaces = interfaces.filter { item in
            if seenDevices.contains(item.device) { return false }
            seenDevices.insert(item.device)
            return true
        }

        // Evaluate issues
        var issues: [String] = []
        var severity: NetworkDiagSeverity = .ok

        if defaultGateway == nil || defaultInterface == nil {
            issues.append("默认路由丢失：当前无有效默认网关")
            severity = .critical
        }

        if globalDNS.isEmpty {
            issues.append("全局 DNS 丢失：系统主解析器无可用 DNS 服务器")
            severity = .critical
        }

        for iface in interfaces where iface.isActive {
            if iface.dnsMissing {
                issues.append("\(iface.kind.rawValue)「\(iface.serviceName)」(\(iface.device)) DNS 丢失")
                severity = .critical
            }
            if iface.routerMissing {
                issues.append("\(iface.kind.rawValue)「\(iface.serviceName)」(\(iface.device)) 缺少网关路由")
                if severity == .ok { severity = .warning }
            }
        }

        if let expected = expectedSoftRouterHost, !expected.isEmpty {
            if let gw = defaultGateway, gw != expected {
                issues.append("当前默认网关为 \(gw)，未指向软路由 \(expected)")
                if severity == .ok { severity = .warning }
            }
            if !globalDNS.isEmpty && !globalDNS.contains(expected) {
                issues.append("当前生效 DNS (\(globalDNS.joined(separator: ", "))) 未包含软路由 \(expected)")
                if severity == .ok { severity = .warning }
            }
        }

        return NetworkDiagnostics(
            timestamp: Date(),
            currentLocation: currentLocation.isEmpty ? "未知" : currentLocation,
            allLocations: allLocations,
            defaultGateway: defaultGateway,
            defaultInterface: defaultInterface,
            globalDNSServers: globalDNS,
            interfaces: interfaces,
            issues: issues,
            severity: severity
        )
    }

    // MARK: - Parsers

    private struct RawService {
        let serviceName: String
        let hardwarePort: String
        let device: String
        let disabled: Bool
    }

    private static func parseNetworkServiceOrder(_ text: String) -> [RawService] {
        var result: [RawService] = []
        let lines = text.components(separatedBy: .newlines)
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("("), let closeIdx = line.firstIndex(of: ")") {
                let prefixContent = line[line.index(after: line.startIndex)..<closeIdx]
                let disabled = prefixContent.contains("*")
                let name = line[line.index(after: closeIdx)...].trimmingCharacters(in: .whitespaces)
                if !name.isEmpty, i + 1 < lines.count {
                    let nextLine = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    if nextLine.hasPrefix("(Hardware Port:") {
                        let hw = extractBetween(nextLine, start: "Hardware Port:", end: ", Device:") ?? ""
                        let dev = extractBetween(nextLine, start: "Device:", end: ")") ?? ""
                        result.append(RawService(
                            serviceName: name,
                            hardwarePort: hw.trimmingCharacters(in: .whitespaces),
                            device: dev.trimmingCharacters(in: .whitespaces),
                            disabled: disabled
                        ))
                        i += 2
                        continue
                    }
                }
            }
            i += 1
        }
        return result
    }

    private static func extractBetween(_ text: String, start: String, end: String) -> String? {
        guard let startRange = text.range(of: start) else { return nil }
        let afterStart = text[startRange.upperBound...]
        guard let endRange = afterStart.range(of: end) else { return nil }
        return String(afterStart[..<endRange.lowerBound])
    }

    private static func parseDefaultRoute(_ text: String) -> (gateway: String?, interface: String?) {
        var gw: String?
        var iface: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                gw = trimmed.replacingOccurrences(of: "gateway:", with: "").trimmingCharacters(in: .whitespaces)
            } else if trimmed.hasPrefix("interface:") {
                iface = trimmed.replacingOccurrences(of: "interface:", with: "").trimmingCharacters(in: .whitespaces)
            }
        }
        return (gw, iface)
    }

    private static func parseScutilDNS(_ text: String) -> (global: [String], scoped: [String: [String]]) {
        var globalDNS: [String] = []
        var scopedDNS: [String: [String]] = [:]

        let sections = text.components(separatedBy: "DNS configuration (for scoped queries)")
        let globalSection = sections.first ?? ""
        let scopedSection = sections.count > 1 ? sections[1] : ""

        // Parse global default resolvers (those without a specific domain)
        let globalBlocks = globalSection.components(separatedBy: "resolver #").dropFirst()
        for block in globalBlocks {
            let lines = block.components(separatedBy: .newlines)
            let hasDomain = lines.contains { $0.trimmingCharacters(in: .whitespaces).hasPrefix("domain") }
            if hasDomain { continue }
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("nameserver["), let colon = trimmed.firstIndex(of: ":") {
                    let ip = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !ip.isEmpty && !globalDNS.contains(ip) {
                        globalDNS.append(ip)
                    }
                }
            }
        }

        // Parse scoped resolvers per device
        let scopedBlocks = scopedSection.components(separatedBy: "resolver #").dropFirst()
        for block in scopedBlocks {
            let lines = block.components(separatedBy: .newlines)
            var nameservers: [String] = []
            var devName: String?
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("nameserver["), let colon = trimmed.firstIndex(of: ":") {
                    let ip = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    if !ip.isEmpty { nameservers.append(ip) }
                } else if trimmed.hasPrefix("if_index"),
                          let openParen = trimmed.firstIndex(of: "("),
                          let closeParen = trimmed.firstIndex(of: ")"),
                          openParen < closeParen {
                    devName = String(trimmed[trimmed.index(after: openParen)..<closeParen])
                }
            }
            if let dev = devName, !nameservers.isEmpty {
                var existing = scopedDNS[dev] ?? []
                for ns in nameservers where !existing.contains(ns) {
                    existing.append(ns)
                }
                scopedDNS[dev] = existing
            }
        }

        return (globalDNS, scopedDNS)
    }

    private static func parseIPv4(from ifconfigOut: String) -> String? {
        for line in ifconfigOut.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("inet ") {
                let parts = trimmed.split(separator: " ")
                if parts.count >= 2 {
                    let ip = String(parts[1])
                    if ip != "127.0.0.1" { return ip }
                }
            }
        }
        return nil
    }

    private static func parseServiceInfo(_ text: String) -> (ip: String?, router: String?) {
        var ip: String?
        var router: String?
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("IP address:") {
                let val = trimmed.replacingOccurrences(of: "IP address:", with: "").trimmingCharacters(in: .whitespaces)
                if !val.isEmpty && val != "none" { ip = val }
            } else if trimmed.hasPrefix("Router:") {
                let val = trimmed.replacingOccurrences(of: "Router:", with: "").trimmingCharacters(in: .whitespaces)
                if !val.isEmpty && val != "none" { router = val }
            }
        }
        return (ip, router)
    }

    private static func parseManualDNS(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("There aren't any DNS Servers") || trimmed.isEmpty {
            return []
        }
        return trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.contains(" ") }
    }

    // MARK: - Process Runner

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcess(_ launchPath: String, _ arguments: [String]) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            return ProcessResult(
                exitCode: process.terminationStatus,
                stdout: String(data: outData, encoding: .utf8) ?? "",
                stderr: String(data: errData, encoding: .utf8) ?? ""
            )
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
