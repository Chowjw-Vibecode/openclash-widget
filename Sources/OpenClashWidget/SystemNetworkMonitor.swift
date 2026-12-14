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

    /// 极轻量快检：仅跑一次 `scutil --dns`；若采集超时/失败则返回 nil，避免误判为 DNS 丢失
    func quickCheckGlobalDNS() async -> [String]? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                autoreleasepool {
                    let dnsRun = SubprocessRunner.run("/usr/sbin/scutil", ["--dns"])
                    guard !dnsRun.timedOut && dnsRun.exitCode == 0 else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let (globalDNS, _) = NetworkOutputParsers.parseScutilDNS(dnsRun.stdout)
                    continuation.resume(returning: globalDNS)
                }
            }
        }
    }

    func switchSystemLocation(to locationName: String) async -> (Bool, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let direct = SubprocessRunner.run("/usr/sbin/scselect", [locationName])
                if !direct.timedOut && direct.exitCode == 0 {
                    continuation.resume(returning: (true, "已切换系统网络位置到 \(locationName)"))
                    return
                }

                // 通过 argv + AppleScript 原生 quoted form of 传递参数，彻底杜绝 shell 提权命令注入
                let script = """
                on run argv
                    do shell script "/usr/sbin/scselect " & quoted form of (item 1 of argv) with administrator privileges
                end run
                """
                let auth = SubprocessRunner.run("/usr/bin/osascript", ["-e", script, "--", locationName], timeout: 30.0)
                if !auth.timedOut && auth.exitCode == 0 {
                    continuation.resume(returning: (true, "已切换系统网络位置到 \(locationName)"))
                } else if auth.timedOut {
                    continuation.resume(returning: (false, "切换系统网络位置超时"))
                } else {
                    let msg = auth.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(returning: (false, msg.isEmpty ? "切换系统网络位置失败" : msg))
                }
            }
        }
    }

    // MARK: - Sync Collection

    private static func collectSync(expectedSoftRouterHost: String?) -> NetworkDiagnostics {
        let currentLocation = SubprocessRunner.run("/usr/sbin/networksetup", ["-getcurrentlocation"])
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let allLocationsRaw = SubprocessRunner.run("/usr/sbin/networksetup", ["-listlocations"]).stdout
        let allLocations = allLocationsRaw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let routeRun = SubprocessRunner.run("/sbin/route", ["-n", "get", "default"])
        let route4State: RouteCheckState
        let defaultGateway: String?
        let ipv4Interface: String?
        if !routeRun.timedOut && routeRun.exitCode == 0 {
            let parsed = NetworkOutputParsers.parseDefaultRoute(routeRun.stdout)
            defaultGateway = parsed.gateway
            ipv4Interface = parsed.interface
            // exitCode == 0 但无法解析出接口属于采集/解析失败，不误报为确认无路由
            route4State = (parsed.interface != nil) ? .hasRoute : .failed
        } else {
            defaultGateway = nil
            ipv4Interface = nil
            let combined = (routeRun.stdout + "\n" + routeRun.stderr).lowercased()
            if !routeRun.timedOut && combined.contains("not in table") {
                route4State = .confirmedNoRoute
            } else {
                route4State = .failed
            }
        }

        var defaultInterface = ipv4Interface
        var hasIPv6DefaultRoute = false
        var route6State: RouteCheckState = .notChecked
        if defaultInterface == nil {
            let route6Run = SubprocessRunner.run("/sbin/route", ["-n", "get", "-inet6", "default"])
            if !route6Run.timedOut && route6Run.exitCode == 0 {
                let (_, v6Iface) = NetworkOutputParsers.parseDefaultRoute(route6Run.stdout)
                if let v6Iface {
                    defaultInterface = v6Iface
                    hasIPv6DefaultRoute = true
                    route6State = .hasRoute
                } else {
                    route6State = .failed
                }
            } else {
                let combined6 = (route6Run.stdout + "\n" + route6Run.stderr).lowercased()
                if !route6Run.timedOut && combined6.contains("not in table") {
                    route6State = .confirmedNoRoute
                } else {
                    route6State = .failed
                }
            }
        }

        let routeCheckState: RouteCheckState
        if defaultInterface != nil {
            routeCheckState = .hasRoute
        } else if route4State == .confirmedNoRoute && route6State == .confirmedNoRoute {
            routeCheckState = .confirmedNoRoute
        } else {
            routeCheckState = .failed
        }

        let dnsRun = SubprocessRunner.run("/usr/sbin/scutil", ["--dns"])
        let dnsOK = !dnsRun.timedOut && dnsRun.exitCode == 0
        let (globalDNS, scopedDNSByDevice) = dnsOK
            ? NetworkOutputParsers.parseScutilDNS(dnsRun.stdout)
            : ([], [:])

        let orderOut = SubprocessRunner.run("/usr/sbin/networksetup", ["-listnetworkserviceorder"]).stdout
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

            let ifconfigOut = SubprocessRunner.run("/sbin/ifconfig", [svc.device]).stdout
            let isLinkActive = ifconfigOut.contains("status: active")
            let ipFromIfconfig = NetworkOutputParsers.parseIPv4(from: ifconfigOut)
            let ipv6FromIfconfig = NetworkOutputParsers.parseIPv6(from: ifconfigOut)

            var ipAddress = ipFromIfconfig
            var router: String? = nil
            var manualDNS: [String] = []
            var effectiveDNS: [String] = []

            if isLinkActive {
                let infoOut = SubprocessRunner.run("/usr/sbin/networksetup", ["-getinfo", svc.serviceName]).stdout
                let parsedInfo = NetworkOutputParsers.parseServiceInfo(infoOut)
                if ipAddress == nil { ipAddress = parsedInfo.ip }
                router = parsedInfo.router

                let dnsSrvOut = SubprocessRunner.run("/usr/sbin/networksetup", ["-getdnsservers", svc.serviceName]).stdout
                manualDNS = NetworkOutputParsers.parseManualDNS(dnsSrvOut)

                if let scoped = scopedDNSByDevice[svc.device], !scoped.isEmpty {
                    effectiveDNS = scoped
                } else if !manualDNS.isEmpty {
                    effectiveDNS = manualDNS
                } else {
                    let dhcpDNS = SubprocessRunner.run("/usr/sbin/ipconfig", ["getoption", svc.device, "domain_name_server"])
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

            let hasIPv4 = (ipAddress != nil)
            let effectiveIP = ipAddress ?? ipv6FromIfconfig
            let isDef = (svc.device == defaultInterface)
            if isLinkActive || kind == .wifi || isDef {
                interfaces.append(NetworkInterfaceDiag(
                    serviceName: svc.serviceName,
                    hardwarePort: svc.hardwarePort,
                    device: svc.device,
                    kind: kind,
                    isActive: isLinkActive && (effectiveIP != nil),
                    hasIPv4Address: hasIPv4,
                    ipAddress: effectiveIP,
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

        // 仅在 IPv4/IPv6 路由均确认返回 "not in table" 无路由时才报默认路由丢失；采集超时或命令错误仅提示采集失败
        switch routeCheckState {
        case .failed:
            issues.append("系统路由采集失败或超时，稍后自动重试")
            if severity == .ok { severity = .warning }
        case .confirmedNoRoute:
            issues.append("默认路由丢失：当前无有效默认路由")
            severity = .critical
        case .hasRoute, .notChecked:
            break
        }

        if !dnsOK {
            issues.append("系统 DNS 状态采集超时或失败，稍后自动重试")
            if severity == .ok { severity = .warning }
        } else if globalDNS.isEmpty {
            issues.append("全局 DNS 丢失：系统主解析器无可用 DNS 服务器")
            severity = .critical
        }

        if dnsOK {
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
        }

        if let expected = expectedSoftRouterHost, !expected.isEmpty {
            if let gw = defaultGateway, gw != expected {
                issues.append("当前默认网关为 \(gw)，未指向软路由 \(expected)")
                if severity == .ok { severity = .warning }
            }
            if dnsOK && !globalDNS.isEmpty && !globalDNS.contains(expected) {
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
            dnsCheckState: dnsOK ? .ok : .failed,
            routeCheckState: routeCheckState,
            hasIPv6DefaultRoute: hasIPv6DefaultRoute,
            interfaces: interfaces,
            issues: issues,
            severity: severity
        )
    }
}
