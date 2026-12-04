import Foundation
import Network
import SharedKit

final class SystemNetworkMonitor {
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "io.github.openclashwidget.netmonitor")
    private var debounceWorkItem: DispatchWorkItem?
    private var onNetworkChangedHandler: (@Sendable () -> Void)?

    func setOnNetworkChanged(_ handler: @escaping @Sendable () -> Void) {
        monitorQueue.async { [weak self] in
            self?.onNetworkChangedHandler = handler
        }
    }

    func start() {
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            self.debounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.onNetworkChangedHandler?()
            }
            self.debounceWorkItem = item
            self.monitorQueue.asyncAfter(deadline: .now() + 1.2, execute: item)
        }
        pathMonitor.start(queue: monitorQueue)
    }

    func stop() {
        monitorQueue.async { [weak self] in
            self?.debounceWorkItem?.cancel()
            self?.debounceWorkItem = nil
            self?.onNetworkChangedHandler = nil
        }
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
                    let (globalDNS, _) = NetworkOutputParsers.parseScutilDNS(dnsOut)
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

                // 通过 argv + AppleScript 原生 quoted form of 传递参数，彻底杜绝 shell 提权命令注入
                let script = """
                on run argv
                    do shell script "/usr/sbin/scselect " & quoted form of (item 1 of argv) with administrator privileges
                end run
                """
                let auth = Self.runProcess("/usr/bin/osascript", ["-e", script, "--", locationName], timeout: 30.0)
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

        let routeOut = runProcess("/sbin/route", ["-n", "get", "default"])
        let (defaultGateway, defaultInterface) = NetworkOutputParsers.parseDefaultRoute(routeOut.stdout)

        let dnsOut = runProcess("/usr/sbin/scutil", ["--dns"]).stdout
        let (globalDNS, scopedDNSByDevice) = NetworkOutputParsers.parseScutilDNS(dnsOut)

        let orderOut = runProcess("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).stdout
        let services = NetworkOutputParsers.parseNetworkServiceOrder(orderOut)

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
            let ipFromIfconfig = NetworkOutputParsers.parseIPv4(from: ifconfigOut)

            var ipAddress = ipFromIfconfig
            var router: String? = nil
            var manualDNS: [String] = []
            var effectiveDNS: [String] = []

            if isActive {
                let infoOut = runProcess("/usr/sbin/networksetup", ["-getinfo", svc.serviceName]).stdout
                let parsedInfo = NetworkOutputParsers.parseServiceInfo(infoOut)
                if ipAddress == nil { ipAddress = parsedInfo.ip }
                router = parsedInfo.router

                let dnsSrvOut = runProcess("/usr/sbin/networksetup", ["-getdnsservers", svc.serviceName]).stdout
                manualDNS = NetworkOutputParsers.parseManualDNS(dnsSrvOut)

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

        var seenDevices = Set<String>()
        interfaces = interfaces.filter { item in
            if seenDevices.contains(item.device) { return false }
            seenDevices.insert(item.device)
            return true
        }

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

    // MARK: - Process Runner (Deadlock-Free + Timeout Watchdog + Locale-Invariant)

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private static func runProcess(_ launchPath: String, _ arguments: [String], timeout: TimeInterval = 5.0) -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        process.environment = [
            "LC_ALL": "C",
            "LANG": "C",
            "PATH": "/usr/sbin:/sbin:/usr/bin:/bin"
        ]

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()

            // 超时看门狗：防止子进程挂起永久锁死轮询
            let watchdog = DispatchWorkItem { [weak process] in
                guard let process, process.isRunning else { return }
                process.terminate()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

            // 必须在 waitUntilExit() 之前并发排空 stdout/stderr，消除 64KB 管道缓冲死锁
            final class DataBox: @unchecked Sendable { var data = Data() }
            let outBox = DataBox()
            let errBox = DataBox()
            let group = DispatchGroup()

            group.enter()
            DispatchQueue.global(qos: .utility).async {
                outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            group.enter()
            DispatchQueue.global(qos: .utility).async {
                errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }

            process.waitUntilExit()
            group.wait()
            watchdog.cancel()

            return ProcessResult(
                exitCode: process.terminationStatus,
                stdout: String(data: outBox.data, encoding: .utf8) ?? "",
                stderr: String(data: errBox.data, encoding: .utf8) ?? ""
            )
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }
    }
}
