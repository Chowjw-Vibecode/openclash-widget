import Foundation
import SharedKit

@main
struct OpenClashWidgetTestRunner {
    private static var passed = 0
    private static var failed = 0

    private static func expect(_ condition: Bool, _ message: String, file: String = #file, line: Int = #line) {
        if condition {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [\(URL(fileURLWithPath: file).lastPathComponent):\(line)] \(message)\n", stderr)
        }
    }

    static func main() {
        testResolveLeafAndCycleGuard()
        testSortCandidates()
        testEvaluateHealthAndDelayText()
        testRoutableLANIPv4()
        testVersionCompare()
        testPurityClassifier()
        testNetworkOutputParsers()
        testSnapshotSubstantialEquality()

        if failed > 0 {
            fputs("OpenClashWidgetTests: \(passed) passed, \(failed) FAILED\n", stderr)
            exit(1)
        }
        print("OpenClashWidgetTests: all \(passed) assertions passed.")
    }

    private static func testResolveLeafAndCycleGuard() {
        let proxies: [String: ProxyNodeInfo] = [
            "Proxy": ProxyNodeInfo(name: "Proxy", type: "Selector", now: "SG Auto", all: ["SG Auto", "HK-01"], lastDelay: nil),
            "SG Auto": ProxyNodeInfo(name: "SG Auto", type: "URLTest", now: "SG-Provider-01", all: ["SG-Provider-01"], lastDelay: 120),
            "CycleA": ProxyNodeInfo(name: "CycleA", type: "Selector", now: "CycleB", all: ["CycleB"], lastDelay: nil),
            "CycleB": ProxyNodeInfo(name: "CycleB", type: "Selector", now: "CycleA", all: ["CycleA"], lastDelay: nil)
        ]
        // Provider leaf 不在顶层 proxies 字典中，testableTarget 应回退到最近存在的父组 SG Auto
        let res = ProxyLogic.resolveLeaf(for: "Proxy", proxies: proxies)
        expect(res.selectedChild == "SG Auto", "selectedChild should be SG Auto")
        expect(res.leaf == "SG-Provider-01", "leaf should resolve to SG-Provider-01")
        expect(res.testableTarget == "SG Auto", "testableTarget should fallback to SG Auto")
        expect(res.isNested == true, "should be nested")

        // 防环检测不得死循环
        let cyc = ProxyLogic.resolveLeaf(for: "CycleA", proxies: proxies)
        expect(cyc.selectedChild == "CycleB", "cycle selectedChild should be CycleB")
        expect(cyc.leaf == "CycleB", "cycle should terminate cleanly")
    }

    private static func testSortCandidates() {
        let proxies: [String: ProxyNodeInfo] = [
            "HK Auto": ProxyNodeInfo(name: "HK Auto", type: "URLTest", now: "HK-01", all: ["HK-01"], lastDelay: nil),
            "SG Auto": ProxyNodeInfo(name: "SG Auto", type: "URLTest", now: "SG-01", all: ["SG-01"], lastDelay: nil),
            "IEPL Group": ProxyNodeInfo(name: "IEPL Group", type: "Selector", now: "SG-01", all: ["SG-01"], lastDelay: nil),
            "US-01": ProxyNodeInfo(name: "US-01", type: "Shadowsocks", now: nil, all: [], lastDelay: nil)
        ]
        let input = ["US-01", "DIRECT", "HK Auto", "SG Auto", "IEPL Group", "PASS"]
        let sorted = ProxyLogic.sortCandidates(
            input,
            proxies: proxies,
            priorityKeywords: ["IEPL"],
            regionOrder: ["SG", "HK", "US"],
            customOrder: []
        )
        expect(sorted.first == "IEPL Group", "priority group should rank first, got \(sorted)")
        expect(sorted[1] == "SG Auto", "SG Auto should precede HK Auto")
        expect(sorted[2] == "HK Auto", "HK Auto should follow SG Auto")
        expect(sorted.last == "US-01", "leaf node should rank last")

        // 自定义拖拽顺序优先，新增节点追加在后
        let custom = ProxyLogic.sortCandidates(
            input,
            proxies: proxies,
            priorityKeywords: ["IEPL"],
            regionOrder: ["SG", "HK", "US"],
            customOrder: ["US-01", "HK Auto", "RemovedNode"]
        )
        expect(custom[0] == "US-01" && custom[1] == "HK Auto", "customOrder must lead")
        expect(!custom.contains("RemovedNode"), "removed node must be filtered out")
        expect(custom.count == input.count, "all current candidates preserved")
    }

    private static func testEvaluateHealthAndDelayText() {
        expect(ProxyLogic.evaluateHealth(for: "SG-01", delayMs: 120) == .healthy, "<300ms healthy")
        expect(ProxyLogic.evaluateHealth(for: "SG-01", delayMs: 300) == .slow, "300ms slow")
        expect(ProxyLogic.evaluateHealth(for: "SG-01", delayMs: 800) == .slow, "800ms slow")
        expect(ProxyLogic.evaluateHealth(for: "SG-01", delayMs: 801) == .error, ">800ms error")
        expect(ProxyLogic.evaluateHealth(for: "SG-01", delayMs: nil) == .error, "nil delay error")
        expect(ProxyLogic.evaluateHealth(for: "DIRECT", delayMs: nil) == .direct, "DIRECT is .direct")
        expect(ProxyLogic.evaluateHealth(for: "PASS", delayMs: nil) == .direct, "PASS is .direct")
        expect(ProxyLogic.delayBadgeText(leafName: "PASS", delayMs: nil, status: .direct) == "放行", "PASS badge text")
        expect(ProxyLogic.delayBadgeText(leafName: "SG-01", delayMs: nil, status: .error) == "超时", "timeout badge text")
    }

    private static func testRoutableLANIPv4() {
        expect(ProxyLogic.isRoutableLANIPv4("192.168.1.2") == true, "192.168.1.2 valid")
        expect(ProxyLogic.isRoutableLANIPv4("10.0.0.1") == true, "10.0.0.1 valid")
        expect(ProxyLogic.isRoutableLANIPv4("172.16.0.1") == true, "172.16.0.1 valid")
        expect(ProxyLogic.isRoutableLANIPv4("172.32.0.1") == false, "172.32.0.1 is public")
        expect(ProxyLogic.isRoutableLANIPv4("100.100.100.100") == false, "Tailscale MagicDNS rejected")
        expect(ProxyLogic.isRoutableLANIPv4("198.18.0.1") == false, "Fake-IP rejected")
        expect(ProxyLogic.isRoutableLANIPv4("127.0.0.1") == false, "loopback rejected")
        expect(ProxyLogic.isRoutableLANIPv4("link#14") == false, "link# rejected")
        expect(ProxyLogic.isRoutableLANIPv4("192.168.1.999") == false, "out-of-range octet rejected")
    }

    private static func testVersionCompare() {
        expect(VersionCompare.isNewer("1.2.6", than: "1.2.5") == true, "1.2.6 > 1.2.5")
        expect(VersionCompare.isNewer("v1.2.10", than: "1.2.9") == true, "1.2.10 > 1.2.9")
        expect(VersionCompare.isNewer("1.2.6-beta1", than: "1.2.5") == true, "pre-release suffix stripped cleanly")
        expect(VersionCompare.isNewer("1.2.5", than: "1.2.5") == false, "equal not newer")
        expect(VersionCompare.isNewer("1.2.4", than: "1.2.5") == false, "older not newer")
    }

    private static func testPurityClassifier() {
        let residential = PurityClassifier.buildPurityInfo(
            ip: "203.0.113.10",
            countryCode: "SG",
            city: "Singapore",
            isp: "Example Fiber Pte Ltd",
            org: "Example Fiber",
            asn: "AS64512 Example Fiber",
            isMobile: false,
            isProxy: false,
            isVPN: false,
            isTor: false,
            isAbuser: false,
            isHosting: false,
            explicitASNType: "isp"
        )
        expect(residential.levelRaw == "clean", "residential ISP should be clean")
        expect(residential.levelLabel == "住宅", "label should be 住宅")

        let dc = PurityClassifier.buildPurityInfo(
            ip: "203.0.113.20",
            countryCode: "JP",
            city: "Tokyo",
            isp: "DigitalOcean LLC",
            org: "DigitalOcean",
            asn: "AS14061 DigitalOcean",
            isMobile: false,
            isProxy: false,
            isVPN: false,
            isTor: false,
            isAbuser: false,
            isHosting: false,
            explicitASNType: nil
        )
        expect(dc.levelRaw == "hosting", "cloud keyword should classify as hosting")
        expect(dc.riskFlags.contains("机房托管"), "hosting risk flag expected")

        let risky = PurityClassifier.buildPurityInfo(
            ip: "203.0.113.30",
            countryCode: "US",
            city: "LA",
            isp: "Example Net",
            org: "",
            asn: "",
            isMobile: false,
            isProxy: true,
            isVPN: false,
            isTor: false,
            isAbuser: true,
            isHosting: true,
            explicitASNType: nil
        )
        expect(risky.levelRaw == "risk", "abuser/proxy should classify as risk")
    }

    private static func testNetworkOutputParsers() {
        let vpnRoute = """
           route to: default
        destination: default
            gateway: link#14
          interface: utun4
        """
        let parsedVPN = NetworkOutputParsers.parseDefaultRoute(vpnRoute)
        expect(parsedVPN.gateway == nil, "link#14 must not be treated as IPv4 gateway")
        expect(parsedVPN.interface == "utun4", "interface utun4 parsed")

        let lanRoute = """
           route to: default
            gateway: 192.168.1.2
          interface: en0
        """
        let parsedLAN = NetworkOutputParsers.parseDefaultRoute(lanRoute)
        expect(parsedLAN.gateway == "192.168.1.2" && parsedLAN.interface == "en0", "LAN route parsed")

        let splitDNS = """
        DNS configuration
        resolver #1
          domain : corp.example
          nameserver[0] : 192.168.1.2
        DNS configuration (for scoped queries)
        resolver #1
          nameserver[0] : 192.168.1.2
          if_index : 4 (en0)
        """
        let dns = NetworkOutputParsers.parseScutilDNS(splitDNS)
        expect(dns.global == ["192.168.1.2"], "split-DNS fallback should extract resolver #1 nameserver")
        expect(dns.scoped["en0"] == ["192.168.1.2"], "scoped DNS parsed for en0")

        let noManual = NetworkOutputParsers.parseManualDNS("There aren't any DNS Servers set on Wi-Fi.")
        expect(noManual.isEmpty, "localized prose must return empty manual DNS")
    }

    private static func testSnapshotSubstantialEquality() {
        let now = Date()
        let base = WidgetSnapshot(
            updatedAt: now,
            activeLocation: "Office",
            systemLocation: "Office",
            followSystemLocation: true,
            resolvedAPIURL: "http://192.168.1.2:9090",
            kernelVersion: "Mihomo",
            overallStatusRaw: "healthy",
            lastError: nil,
            networkSummary: "有线 en0 · GW/DNS 192.168.1.2",
            diagSeverityRaw: "ok",
            hasDNSMissing: false,
            issues: [],
            groups: [
                WidgetRuleItem(groupName: "Proxy", selectedChild: "SG-01", resolvedLeaf: "SG-01", isNested: false, delayMs: 110, statusRaw: "healthy", quickCandidates: ["SG-01"])
            ],
            actionToken: "tok123"
        )
        let minorJitter = WidgetSnapshot(
            updatedAt: now.addingTimeInterval(10),
            activeLocation: "Office",
            systemLocation: "Office",
            followSystemLocation: true,
            resolvedAPIURL: "http://192.168.1.2:9090",
            kernelVersion: "Mihomo",
            overallStatusRaw: "healthy",
            lastError: nil,
            networkSummary: "有线 en0 · GW/DNS 192.168.1.2",
            diagSeverityRaw: "ok",
            hasDNSMissing: false,
            issues: [],
            groups: [
                WidgetRuleItem(groupName: "Proxy", selectedChild: "SG-01", resolvedLeaf: "SG-01", isNested: false, delayMs: 118, statusRaw: "healthy", quickCandidates: ["SG-01"])
            ],
            actionToken: "tok123"
        )
        let statusChanged = WidgetSnapshot(
            updatedAt: now.addingTimeInterval(10),
            activeLocation: "Office",
            systemLocation: "Office",
            followSystemLocation: true,
            resolvedAPIURL: "http://192.168.1.2:9090",
            kernelVersion: "Mihomo",
            overallStatusRaw: "error",
            lastError: nil,
            networkSummary: "有线 en0 · GW/DNS 192.168.1.2",
            diagSeverityRaw: "ok",
            hasDNSMissing: false,
            issues: [],
            groups: [
                WidgetRuleItem(groupName: "Proxy", selectedChild: "SG-01", resolvedLeaf: "SG-01", isNested: false, delayMs: nil, statusRaw: "error", quickCandidates: ["SG-01"])
            ],
            actionToken: "tok123"
        )
        expect(base.isSubstantiallyEqual(to: minorJitter) == true, "minor 8ms jitter should deduplicate")
        expect(base.isSubstantiallyEqual(to: statusChanged) == false, "status change must publish immediately")
    }
}
