import CryptoKit
import Darwin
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
        testControllerURLPrefixPreservation()
        testSubprocessRunnerPipesAndTimeout()
        testAtomicSecretFileStoreProtection()
        testAtomicBundleSwapper()
        testReleaseSignatureVerifier()
        testLegacyPurityInfoDefaultsUnverified()
        testEquivalentIPAddresses()
        testKernelFileLockBusyAndRelease()
        testProtectedJSONFileStoreTwoSaveRecovery()
        testParentDirInaccessibleAndCorruptedPrivacyFallback()
        testControllerTokenTrackerSameLocationSwitch()
        testControllerPortMatchingAndPurityGroupBoundaries()
        testRound8SecurityAndReliabilityRegressions()
        testRound9FaultInjectionRegressions()
        testRound10LockAndFreezeRegressions()
        testRound11HardeningRegressions()
        testLiveDiskAuthorization()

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
        expect(ProxyLogic.isRoutableLANIPv4("192.168..1.2") == false, "double-dot IPv4 rejected")
        expect(ProxyLogic.isValidIPv4("192.168..1.2") == false, "double-dot must fail isValidIPv4")
        expect(ProxyLogic.isValidIPv4("192.168.01.2") == false, "leading-zero octet rejected")
        expect(ProxyLogic.isValidIPv4("+1.2.3.4") == false, "signed octet rejected")
    }

    private static func testVersionCompare() {
        expect(VersionCompare.isNewer("1.2.6", than: "1.2.5") == true, "1.2.6 > 1.2.5")
        expect(VersionCompare.isNewer("v1.2.10", than: "1.2.9") == true, "1.2.10 > 1.2.9")
        expect(VersionCompare.isNewer("1.2.6-beta1", than: "1.2.5") == true, "pre-release > older release")
        expect(VersionCompare.isNewer("1.2.6", than: "1.2.6-rc.1") == true, "release > same-core pre-release")
        expect(VersionCompare.isNewer("1.2.6-rc.1", than: "1.2.6") == false, "pre-release < same-core release")
        expect(VersionCompare.isNewer("1.2.6-rc.2", than: "1.2.6-rc.1") == true, "rc.2 > rc.1")
        expect(VersionCompare.isNewer("1.2.5", than: "1.2.5") == false, "equal not newer")
        expect(VersionCompare.isNewer("1.2.4", than: "1.2.5") == false, "older not newer")
        expect(VersionCompare.isNewer("2.bad.0", than: "1.2.6") == false, "malformed core version must be rejected")
        expect(VersionCompare.isNewer("1.2.6", than: "2.bad.0") == false, "malformed local version must be rejected")
        expect(VersionCompare.isNewer("1..2", than: "1.0.0") == false, "empty core segment must be rejected")
        expect(VersionCompare.isNewer("", than: "1.0.0") == false, "empty string must be rejected")
        expect(VersionCompare.isNewer("1.2.7+build1", than: "1.2.6") == true, "SemVer build metadata allowed")
        expect(VersionCompare.isNewer("02.0.0", than: "1.2.6") == false, "leading zero in major must be rejected")
        expect(VersionCompare.isNewer("2", than: "1.2.6") == false, "single-segment version must be rejected")
        expect(VersionCompare.isNewer("1.2.7.1", than: "1.2.6") == false, "4-segment version must be rejected")
        expect(VersionCompare.isNewer("2.0.0-01", than: "1.2.6") == false, "leading zero numeric prerelease must be rejected")
        expect(VersionCompare.isValid("02.0.0") == false && VersionCompare.isValid("1.2.7") == true, "isValid strict SemVer check")
        // 超长十进制核心段与预发布数字段不得溢出 Int 或按字典序错排
        let twentyNines = String(repeating: "9", count: 20)
        let oneTwentyZeros = "1" + String(repeating: "0", count: 20)
        expect(VersionCompare.isNewer("1.2.\(oneTwentyZeros)", than: "1.2.\(twentyNines)") == true, "21-digit core > 20-digit core")
        expect(VersionCompare.isNewer("1.2.7-\(oneTwentyZeros)", than: "1.2.7-\(twentyNines)") == true, "21-digit prerelease > 20-digit prerelease")
        expect(VersionCompare.isNewer("1.2.7-\(twentyNines)", than: "1.2.7-\(oneTwentyZeros)") == false, "20-digit prerelease < 21-digit prerelease")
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

        let unverified = PurityClassifier.buildPurityInfo(
            ip: "203.0.113.40",
            countryCode: "SG",
            city: "Singapore",
            isp: "Example Fiber",
            org: "",
            asn: "AS64512",
            isMobile: false,
            isProxy: false,
            isVPN: false,
            isTor: false,
            isAbuser: false,
            isHosting: false,
            explicitASNType: nil,
            riskVerified: false
        )
        expect(unverified.riskVerified == false, "riskVerified flag should be preserved")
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

        let supplementalOnly = """
        DNS configuration
        resolver #1
          domain : corp.test
          nameserver[0] : 10.0.0.5
          flags : Request A records, Supplemental
        """
        let supDNS = NetworkOutputParsers.parseScutilDNS(supplementalOnly)
        expect(supDNS.global.isEmpty, "Supplemental split-DNS resolver must not become global DNS")

        let supplementalNoDomain = """
        DNS configuration
        resolver #1
          nameserver[0] : 10.0.0.6
          flags : Supplemental
        """
        let supNoDomainDNS = NetworkOutputParsers.parseScutilDNS(supplementalNoDomain)
        expect(supNoDomainDNS.global.isEmpty, "Supplemental resolver without domain line must be excluded from global DNS")

        let domainNamedSupplemental = """
        DNS configuration
        resolver #1
          domain : supplemental.corp.test
          nameserver[0] : 192.168.1.2
          flags : Request A records
        """
        let domainSupDNS = NetworkOutputParsers.parseScutilDNS(domainNamedSupplemental)
        expect(domainSupDNS.global == ["192.168.1.2"], "domain containing 'supplemental' must not be misclassified as Supplemental flag")

        let ipv6Ifconfig = """
        en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
            inet6 ::1 prefixlen 128
            inet6 fe80::1%en0 prefixlen 64 secured scopeid 0x4
            inet6 2001:db8:85a3::8a2e:370:7334 prefixlen 64 autoconf secured
            status: active
        """
        expect(NetworkOutputParsers.parseIPv6(from: ipv6Ifconfig) == "2001:db8:85a3::8a2e:370:7334", "global IPv6 preferred over link-local")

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

    private static func testControllerURLPrefixPreservation() {
        let url1 = ProxyLogic.buildControllerURL(
            baseURL: "https://router.example.local/clash/",
            encodedSubpath: "/proxies/SG%20Auto/delay",
            queryItems: [URLQueryItem(name: "timeout", value: "2000")]
        )
        expect(url1?.absoluteString == "https://router.example.local/clash/proxies/SG%20Auto/delay?timeout=2000", "reverse proxy prefix must be preserved, got \(url1?.absoluteString ?? "nil")")

        let url2 = ProxyLogic.buildControllerURL(
            baseURL: "192.168.1.2:9090",
            encodedSubpath: "/version"
        )
        expect(url2?.absoluteString == "http://192.168.1.2:9090/version", "host:port without scheme normalized")
    }

    private static func testSubprocessRunnerPipesAndTimeout() {
        // 1. 超过 64KB 的 stdout + stderr 必须完整读回且不死锁
        let big = SubprocessRunner.run(
            "/bin/sh",
            ["-c", "python3 -c 'import sys; sys.stdout.write(\"A\"*131072); sys.stderr.write(\"B\"*131072)'"],
            timeout: 5.0
        )
        expect(!big.timedOut && big.exitCode == 0, "128KB pipe test should exit 0")
        expect(big.stdout.count == 131072 && big.stderr.count == 131072, "128KB stdout/stderr must drain completely")

        // 2. 超时进程必须被终止且快速返回
        let start = Date()
        let hung = SubprocessRunner.run("/bin/sleep", ["5"], timeout: 0.2)
        let elapsed = Date().timeIntervalSince(start)
        expect(hung.timedOut == true, "sleep 5 with 0.2s timeout must report timedOut")
        expect(elapsed < 2.0, "timeout kill should return promptly, took \(elapsed)s")

        // 3. 孙进程持续占用 stdout/stderr FD 时也必须受统一 deadline 约束
        let grandStart = Date()
        let grand = SubprocessRunner.run("/bin/sh", ["-c", "(sleep 5 &)"], timeout: 0.25)
        let grandElapsed = Date().timeIntervalSince(grandStart)
        expect(grand.timedOut == true, "grandchild holding pipe open must hit unified deadline")
        expect(grand.exitCode == -9, "grandchild timeout should report exitCode -9, got \(grand.exitCode)")
        expect(grandElapsed < 0.9, "grandchild timeout should return promptly, took \(grandElapsed)s")
    }

    private static func testAtomicSecretFileStoreProtection() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-secret-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fileURL = dir.appendingPathComponent(".secrets.json")

        // 正常保存并校验 0600 权限
        let r1 = AtomicSecretFileStore.saveSecret("s1", for: "Home", in: fileURL)
        expect((try? r1.get()) != nil, "initial secret save should succeed")
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs?[.posixPermissions] as? NSNumber)?.intValue
        expect(perms == 0o600, "secrets file must have 0600 permissions")

        // 写入损坏 JSON 后尝试保存第二个位置：必须报错并保留原损坏文件不被静默清空覆盖
        let corruptBytes = Data("{corrupted-json".utf8)
        try? corruptBytes.write(to: fileURL)
        let r2 = AtomicSecretFileStore.saveSecret("s2", for: "Office", in: fileURL)
        if case .failure = r2 {
            expect(true, "corrupt secrets file rejected overwrite")
        } else {
            expect(false, "corrupt secrets file MUST NOT be silently overwritten")
        }
        let afterData = try? Data(contentsOf: fileURL)
        expect(afterData == corruptBytes, "original corrupt secrets file bytes must remain intact")

        // 0 字节损坏文件同样必须拒绝覆写并保持原样
        try? Data().write(to: fileURL)
        let r3 = AtomicSecretFileStore.saveSecret("s3", for: "Travel", in: fileURL)
        if case .failure = r3 {
            expect(true, "0-byte secrets file rejected overwrite")
        } else {
            expect(false, "0-byte secrets file MUST NOT be silently overwritten")
        }
        let afterZero = try? Data(contentsOf: fileURL)
        expect(afterZero?.isEmpty == true, "0-byte secrets file must remain untouched")

        // 16 个不同位置并发写入不得丢记录
        let concDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-secret-conc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: concDir) }
        try? FileManager.default.createDirectory(at: concDir, withIntermediateDirectories: true)
        let concURL = concDir.appendingPathComponent(".secrets.json")
        let group = DispatchGroup()
        let q = DispatchQueue(label: "ocw.secret.conc", attributes: .concurrent)
        for i in 0..<16 {
            group.enter()
            q.async {
                _ = AtomicSecretFileStore.saveSecret("secret-\(i)", for: "Loc-\(i)", in: concURL)
                group.leave()
            }
        }
        group.wait()
        if case .success(let all) = AtomicSecretFileStore.loadAll(from: concURL) {
            expect(all.count == 16, "all 16 concurrent secret writes must be preserved, got \(all.count)")
            expect((0..<16).allSatisfy { all["Loc-\($0)"] == "secret-\($0)" }, "all 16 concurrent secret values must match")
        } else {
            expect(false, "concurrent secrets file should load cleanly")
        }

        // 锁文件无法打开（例如被同名目录占据）时必须失败拒绝写入，绝不无锁继续写
        let lockFailDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-secret-lockfail-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: lockFailDir) }
        try? FileManager.default.createDirectory(at: lockFailDir, withIntermediateDirectories: true)
        let lockFailFile = lockFailDir.appendingPathComponent(".secrets.json")
        let blockingLockDir = lockFailDir.appendingPathComponent(".secrets.json.lock", isDirectory: true)
        try? FileManager.default.createDirectory(at: blockingLockDir, withIntermediateDirectories: true)
        let rLockFail = AtomicSecretFileStore.saveSecret("should-fail", for: "Home", in: lockFailFile)
        if case .failure = rLockFail {
            expect(true, "lock open failure must fail closed")
        } else {
            expect(false, "lock open failure MUST NOT write unlocked")
        }
        expect(!FileManager.default.fileExists(atPath: lockFailFile.path), "secrets file must not be created when lock fails")

        // 另一描述符持锁时，有界非阻塞锁必须在超时内返回失败而不死锁
        let busyDir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-secret-busy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: busyDir) }
        try? FileManager.default.createDirectory(at: busyDir, withIntermediateDirectories: true)
        let busyFile = busyDir.appendingPathComponent(".secrets.json")
        let busyLockPath = busyFile.path + ".lock"
        let heldFD = open(busyLockPath, O_CREAT | O_RDWR, mode_t(0o600))
        expect(heldFD >= 0 && flock(heldFD, LOCK_EX | LOCK_NB) == 0, "test harness acquired exclusive flock")
        defer {
            if heldFD >= 0 {
                _ = flock(heldFD, LOCK_UN)
                _ = close(heldFD)
            }
        }
        let busyStart = Date()
        let busyRes = AtomicSecretFileStore.saveSecret("x", for: "Home", in: busyFile, lockTimeout: 0.15)
        let busyElapsed = Date().timeIntervalSince(busyStart)
        if case .failure = busyRes {
            expect(true, "contended secret lock returned failure within timeout")
        } else {
            expect(false, "contended secret lock MUST NOT succeed while another FD holds LOCK_EX")
        }
        expect(busyElapsed < 1.0, "bounded secret lock should return promptly, took \(busyElapsed)s")
    }

    private static func seedMockAppBundle(at bundleURL: URL, bundleID: String, marker: String) {
        let contents = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macos = contents.appendingPathComponent("MacOS", isDirectory: true)
        try? FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": "OpenClashWidget"
        ]
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        try? Data(marker.utf8).write(to: bundleURL.appendingPathComponent("marker.txt"))
    }

    private static func testAtomicBundleSwapper() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-swap-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1. 合法同 BundleID 应用包原子交换
        let stage = dir.appendingPathComponent("Stage.app", isDirectory: true)
        let dest = dir.appendingPathComponent("Dest.app", isDirectory: true)
        seedMockAppBundle(at: stage, bundleID: "io.github.openclashwidget", marker: "new")
        seedMockAppBundle(at: dest, bundleID: "io.github.openclashwidget", marker: "old")

        do {
            try AtomicBundleSwapper.swapOrMove(stagePath: stage.path, destPath: dest.path)
            let destText = try? String(contentsOf: dest.appendingPathComponent("marker.txt"), encoding: .utf8)
            let stageText = try? String(contentsOf: stage.appendingPathComponent("marker.txt"), encoding: .utf8)
            expect(destText == "new", "Dest should contain new bundle after RENAME_SWAP")
            expect(stageText == "old", "Stage should hold old bundle backup after RENAME_SWAP")
        } catch {
            expect(false, "AtomicBundleSwapper.swapOrMove threw unexpectedly: \(error)")
        }

        // 2. 目标路径是普通用户资料目录时必须拒绝交换，严禁移入暂存区被后续误删
        let stage2 = dir.appendingPathComponent("Stage2.app", isDirectory: true)
        seedMockAppBundle(at: stage2, bundleID: "io.github.openclashwidget", marker: "new2")
        let unrelatedDir = dir.appendingPathComponent("UserFolder.app", isDirectory: true)
        try? FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)
        try? Data("precious-user-data".utf8).write(to: unrelatedDir.appendingPathComponent("notes.txt"))

        func expectRejected(_ target: URL, reason: String) {
            do {
                try AtomicBundleSwapper.verifyBundleStructure(at: stage2.path, expectedBundleID: "io.github.openclashwidget")
                let marker = try String(contentsOf: stage2.appendingPathComponent("marker.txt"), encoding: .utf8)
                expect(marker == "new2",
                       "valid stage must be present before testing \(target.lastPathComponent)")
            } catch {
                expect(false, "invalid stage for \(target.lastPathComponent): \(error)")
                return
            }
            do {
                try AtomicBundleSwapper.swapOrMove(stagePath: stage2.path, destPath: target.path)
                expect(false, "swap must reject \(target.lastPathComponent)")
            } catch AtomicBundleSwapError.invalidBundle(let detail) {
                expect(detail.contains(reason) && detail.hasSuffix("：\(target.path)"), "unexpected rejection: \(detail)")
            } catch {
                expect(false, "wrong error for \(target.lastPathComponent): \(error)")
            }
        }
        expectRejected(unrelatedDir, reason: "拒绝替换普通目录")
        let preserved = try? String(contentsOf: unrelatedDir.appendingPathComponent("notes.txt"), encoding: .utf8)
        expect(preserved == "precious-user-data", "ordinary user directory contents MUST remain untouched")

        // 3. 目标路径是其他 BundleID 的异构应用或符号链接时必须拒绝交换
        let foreignApp = dir.appendingPathComponent("Foreign.app", isDirectory: true)
        seedMockAppBundle(at: foreignApp, bundleID: "com.example.otherapp", marker: "foreign")
        expectRejected(foreignApp, reason: "CFBundleIdentifier 与预期 (io.github.openclashwidget) 不匹配")
        let foreignText = try? String(contentsOf: foreignApp.appendingPathComponent("marker.txt"), encoding: .utf8)
        expect(foreignText == "foreign", "foreign app bundle must remain untouched")

        let symlinkDest = dir.appendingPathComponent("Symlink.app")
        try? FileManager.default.createSymbolicLink(atPath: symlinkDest.path, withDestinationPath: dest.path)
        expectRejected(symlinkDest, reason: "拒绝替换符号链接或普通文件")
        let linkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: symlinkDest.path)
        expect(linkTarget == dest.path, "symlink must remain intact")
    }

    private static func testLiveDiskAuthorization() {
        struct Binding: Codable, Equatable {
            var endpoint = "https://controller.invalid"
            var key: String? = "scoped"
            var enabled = true
            var signature: String {
                ControllerBinding.signature(location: "Office", enabled: enabled, automatic: true,
                                            port: 443, base: "", authorized: endpoint, secretKey: key)
            }
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("config.json")
        let lock = file.path + ".lock"
        let store = ProtectedJSONFileStore(fileURL: file, makeDefault: { Binding() })
        let writer = ProtectedJSONFileStore(fileURL: file, makeDefault: { Binding() })
        let expected = Binding().signature
        func check() -> DiskBindingCheck<Binding> {
            store.verifyDiskBinding(expected: expected) { $0.signature }
        }
        func expectUnavailable(_ reason: String) {
            if case .unavailable = check() { expect(true, reason) }
            else { expect(false, reason) }
        }
        expectUnavailable("missing path must fail closed")
        expect(probePOSIXFilePresence(root.path) == .confirmedMissing, "verification must not create a parent directory")
        // 首启未保存默认档案显式传 allowMissingAsDefault: true 时，匹配默认签名放行，旧已授权签名仍拦截且不创建任何文件
        if case .matched = store.verifyDiskBinding(expected: expected, allowMissingAsDefault: true, signature: { $0.signature }) {
            expect(true, "first-launch unsaved default profile matches when allowMissingAsDefault is enabled")
        } else {
            expect(false, "first-launch unsaved default profile should match with allowMissingAsDefault")
        }
        if case .changed = store.verifyDiskBinding(expected: Binding(endpoint: "https://old.invalid").signature, allowMissingAsDefault: true, signature: { $0.signature }) {
            expect(true, "deleted disk config must still reject stale saved endpoint even with allowMissingAsDefault")
        } else {
            expect(false, "deleted disk config must never accept stale saved endpoint")
        }
        expect(probePOSIXFilePresence(root.path) == .confirmedMissing, "allowMissingAsDefault must not create any directory or file")
        do {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            let original = try JSONEncoder().encode(Binding())
            try original.write(to: file)
            expectUnavailable("missing transaction lock must fail closed")
            expect(probePOSIXFilePresence(lock) == .confirmedMissing, "verification must not create a lock file")
            expect(writer.save(Binding()), "seed live controller")
            if case .matched = check() { expect(true, "matching disk binding permits authentication") }
            else { expect(false, "valid binding rejected") }
            if case .changed(let latest) = store.verifyDiskBinding(expected: expected, signature: { _ in nil }) {
                expect(latest == Binding(), "missing profile or changed active location must revoke the binding")
            } else { expect(false, "missing signature must never authorize") }
            for changed in [Binding(endpoint: ""), Binding(endpoint: "https://other.invalid"),
                            Binding(key: nil), Binding(key: ""), Binding(key: "rotated"), Binding(enabled: false)] {
                expect(writer.save(changed), "external writer changes authorization")
                if case .changed(let latest) = check() {
                    expect(latest == changed, "bound request must reject and return the exact current disk profile")
                } else { expect(false, "bound request reused stale authorization") }
            }
            expect(Binding(key: nil).signature != Binding(key: "<nil>").signature, "legacy key has distinct identity")
            expect(writer.save(Binding()), "restore authorized controller")
            let fd = Darwin.open(lock, O_RDWR)
            guard fd >= 0 else { expect(false, "open existing configuration lock"); return }
            defer { _ = Darwin.close(fd) }
            expect(flock(fd, LOCK_EX | LOCK_NB) == 0, "hold real writer lock")
            expectUnavailable("lock timeout must not allow authentication")
            expect(!store.autoSaveBlocked, "lock timeout must not set protection")
            expect(flock(fd, LOCK_UN) == 0, "release writer lock")
            let corrupt = Data("{".utf8)
            try corrupt.write(to: file, options: .atomic)
            expectUnavailable("corruption must block authentication")
            let contents = try fm.contentsOfDirectory(atPath: root.path).sorted()
            let bytes = try Data(contentsOf: file)
            expect(contents == ["config.json", "config.json.lock"] && bytes == corrupt && !store.autoSaveBlocked,
                   "corrupt read must not create backups, rewrite bytes, or change protection")
            try fm.removeItem(at: file)
            expectUnavailable("deleted configuration must not synthesize an authorized default")
            try fm.createDirectory(at: file, withIntermediateDirectories: false)
            if case .readFailed = store.loadOutcome() { expect(store.autoSaveBlocked, "enter real protected state") }
            else { expect(false, "directory must trigger protection") }
            try fm.removeItem(at: file)
            try original.write(to: file)
            expectUnavailable("protected state must deny even after the file is repaired")
            expect(store.autoSaveBlocked, "verification must never clear protection")
            expect(store.tryRecoverIfProtected() == Binding(), "explicit recovery succeeds")
            if case .matched = check() { expect(true, "restored authorization passes after recovery") }
            else { expect(false, "authorization did not recover") }
        } catch { expect(false, "live authorization fixture failed: \(error)") }
    }

    private static func testReleaseSignatureVerifier() {
        let privKey = Curve25519.Signing.PrivateKey()
        let privHex = privKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let pubHex = privKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
        let asset = "OpenClashWidget-1.2.7-macos-arm64.zip"
        let sha = String(repeating: "a", count: 64)

        guard let sigHex = try? ReleaseSignatureVerifier.sign(assetName: asset, sha256Hex: sha, privateKeyHex: privHex) else {
            expect(false, "Ed25519 signing should succeed")
            return
        }
        expect(ReleaseSignatureVerifier.verify(signatureHex: sigHex, assetName: asset, sha256Hex: sha, publicKeyHex: pubHex) == true, "valid Ed25519 signature must verify")
        expect(ReleaseSignatureVerifier.verify(signatureHex: sigHex, assetName: asset, sha256Hex: String(repeating: "b", count: 64), publicKeyHex: pubHex) == false, "tampered SHA-256 must fail verification")
        expect(ReleaseSignatureVerifier.verify(signatureHex: sigHex, assetName: "Other-1.2.7.zip", sha256Hex: sha, publicKeyHex: pubHex) == false, "tampered asset name must fail verification")
        expect(ReleaseSignatureVerifier.verify(signatureHex: sigHex, assetName: asset, sha256Hex: sha) == false, "pinned maintainer public key must reject foreign key signature")
    }

    private static func testLegacyPurityInfoDefaultsUnverified() {
        let legacyJSON = """
        {
          "ip": "203.0.113.55",
          "countryCode": "SG",
          "city": "Singapore",
          "isp": "Example ISP",
          "asn": "AS64512",
          "ispType": "住宅宽带 (ISP)",
          "riskFlags": [],
          "levelRaw": "clean",
          "checkedAt": 0
        }
        """
        let decoded = try? JSONDecoder().decode(IPPurityInfo.self, from: Data(legacyJSON.utf8))
        expect(decoded != nil, "legacy IPPurityInfo JSON should decode cleanly")
        expect(decoded?.riskVerified == false, "missing riskVerified field in legacy JSON must default to false")
        expect(decoded?.levelLabel == "未核验", "unverified clean IP must show 未核验 instead of 住宅, got \(decoded?.levelLabel ?? "nil")")
        expect(decoded?.shortBadgeText == "未核验·SG", "unverified short badge must not claim 住宅")
        if let d = decoded {
            expect(PurityClassifier.color(for: d) == .secondary, "unverified clean IP must use neutral color")
            expect(d.isExpired(referenceDate: Date()) == true, "epoch-0 purity record must be marked expired")
        }
        let freshPurity = IPPurityInfo(ip: "203.0.113.55", countryCode: "SG", city: "Singapore", isp: "ISP", levelRaw: "clean", checkedAt: Date(), riskVerified: true)
        expect(freshPurity.isExpired() == false, "fresh purity record must not be expired")
        let exactBoundary = freshPurity.checkedAt.addingTimeInterval(900)
        expect(freshPurity.isExpired(referenceDate: exactBoundary) == true, "purity record at exact 900s boundary must be expired")
        let missingCheckedAtJSON = """
        {"ip":"203.0.113.56","countryCode":"SG","levelRaw":"clean","riskVerified":true}
        """
        let decodedMissingDate = try? JSONDecoder().decode(IPPurityInfo.self, from: Data(missingCheckedAtJSON.utf8))
        expect(decodedMissingDate?.isExpired() == true, "missing checkedAt must default to expired")
        expect(WidgetSnapshot.emptyNeutral.overallStatusRaw == "standby" && WidgetSnapshot.emptyNeutral.groups.isEmpty, "emptyNeutral snapshot must be standby with no fake groups")
    }

    private static func testEquivalentIPAddresses() {
        expect(ProxyLogic.areEquivalentIPAddresses("2001:db8::1", "2001:0db8:0000:0000:0000:0000:0000:0001") == true, "compressed & expanded IPv6 must match")
        expect(ProxyLogic.areEquivalentIPAddresses("[2001:db8::1]", "2001:db8::1") == true, "bracketed IPv6 must match")
        expect(ProxyLogic.areEquivalentIPAddresses("2001:db8::1", "2001:db8::2") == false, "different IPv6 must not match")
        expect(ProxyLogic.areEquivalentIPAddresses("203.0.113.10", "203.0.113.10") == true, "identical IPv4 must match")
        expect(ProxyLogic.areEquivalentIPAddresses("203.0.113.10", "203.0.113.11") == false, "different IPv4 must not match")
    }

    private static func testKernelFileLockBusyAndRelease() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-kflock-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let lockPath = dir.appendingPathComponent("test.flock").path

        let fd = open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
        expect(fd >= 0 && flock(fd, LOCK_EX | LOCK_NB) == 0, "parent acquired test flock")
        let t0 = Date()
        let busyRC = KernelFileLock.runWithExclusiveLock(lockPath: lockPath, timeout: 0.15, command: "/usr/bin/true", arguments: [])
        let dt = Date().timeIntervalSince(t0)
        expect(busyRC == KernelFileLock.lockBusyExitCode, "contended KernelFileLock must return 75, got \(busyRC)")
        expect(dt < 1.0, "contended KernelFileLock should return promptly, took \(dt)s")

        _ = flock(fd, LOCK_UN)
        _ = close(fd)

        let okRC = KernelFileLock.runWithExclusiveLock(lockPath: lockPath, timeout: 0.5, command: "/usr/bin/true", arguments: [])
        expect(okRC == 0, "released KernelFileLock should execute command and return 0, got \(okRC)")

        // P2-5 & P2-E: 仅新建锁文件初始化 0666，绝不扩大已有文件或硬链接权限
        var existingSt = Darwin.stat()
        expect(Darwin.lstat(lockPath, &existingSt) == 0 && (existingSt.st_mode & 0o777) == 0o600, "pre-existing file mode must NOT be widened")

        let freshLockPath = dir.appendingPathComponent("fresh.flock").path
        let freshRC = KernelFileLock.runWithExclusiveLock(lockPath: freshLockPath, timeout: 0.5, command: "/usr/bin/true", arguments: [])
        var freshSt = Darwin.stat()
        expect(freshRC == 0 && Darwin.lstat(freshLockPath, &freshSt) == 0 && (freshSt.st_mode & 0o777) == 0o666, "newly created lock file must initialize 0666 mode")

        let secretTargetPath = dir.appendingPathComponent("private.txt").path
        try? Data("secret".utf8).write(to: URL(fileURLWithPath: secretTargetPath))
        _ = chmod(secretTargetPath, mode_t(0o600))
        let hardLinkLockPath = dir.appendingPathComponent("hardlink.flock").path
        _ = link(secretTargetPath, hardLinkLockPath)
        let hlRC = KernelFileLock.runWithExclusiveLock(lockPath: hardLinkLockPath, timeout: 0.2, command: "/usr/bin/true", arguments: [])
        var targetSt = Darwin.stat()
        expect(hlRC == KernelFileLock.lockPermissionExitCode && Darwin.lstat(secretTargetPath, &targetSt) == 0 && (targetSt.st_mode & 0o777) == 0o600, "hardlinked lock file must be rejected with 77 and preserve target 0600")

        let roLockPath = dir.appendingPathComponent("readonly.flock").path
        try? Data().write(to: URL(fileURLWithPath: roLockPath))
        _ = chmod(roLockPath, mode_t(0o444))
        let roRC = KernelFileLock.runWithExclusiveLock(lockPath: roLockPath, timeout: 0.5, command: "/usr/bin/true", arguments: [])
        expect(roRC == 0, "read-only shared lock file must succeed via O_RDONLY flock fallback, got \(roRC)")

        let symLockPath = dir.appendingPathComponent("symlink.flock").path
        try? FileManager.default.createSymbolicLink(atPath: symLockPath, withDestinationPath: lockPath)
        let symRC = KernelFileLock.runWithExclusiveLock(lockPath: symLockPath, timeout: 0.2, command: "/usr/bin/true", arguments: [])
        expect(symRC == KernelFileLock.lockPermissionExitCode, "symlink lock target must be rejected with 77, got \(symRC)")
    }

    private struct MockProtectedConfig: Codable, Equatable {
        var enablePurity: Bool = true
        var profiles: [String: String] = [:]
    }

    private static func testProtectedJSONFileStoreTwoSaveRecovery() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ocw-prot-cfg-\(UUID().uuidString)", isDirectory: true)
        defer {
            _ = chmod(dir.path, mode_t(0o700))
            let f = dir.appendingPathComponent("config.json").path
            _ = chmod(f, mode_t(0o600))
            try? FileManager.default.removeItem(at: dir)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfgURL = dir.appendingPathComponent("config.json")

        let store = ProtectedJSONFileStore<MockProtectedConfig>(fileURL: cfgURL, makeDefault: { MockProtectedConfig() })
        let initial = MockProtectedConfig(enablePurity: true, profiles: ["Office": "http://192.168.1.2:9090", "Home": "http://10.0.0.1:9090"])
        expect(store.save(initial) == true, "initial save should succeed")

        // 1. 模拟启动时文件权限暂不可读 (000)
        _ = chmod(cfgURL.path, mode_t(0o000))
        var memConfig = MockProtectedConfig()
        if case .readFailed = store.loadOutcome() {
            expect(store.autoSaveBlocked == true, "read failure must engage autoSaveBlocked")
        } else {
            expect(false, "chmod 000 must trigger .readFailed")
        }

        // 2. 仍不可读时调用 saveMergedIfProtected 必须拒绝写入且保持保护态
        let blockedSave = store.saveMergedIfProtected({ $0.enablePurity = false }, fallbackValue: memConfig)
        expect(blockedSave == nil && store.autoSaveBlocked == true, "unreadable file must not be overwritten or unblocked")

        // 3. 文件恢复可读但只读目录导致原子写失败时，保护态同样不得提前解除
        _ = chmod(cfgURL.path, mode_t(0o600))
        _ = chmod(dir.path, mode_t(0o500))
        let writeFailSave = store.saveMergedIfProtected({ $0.enablePurity = false }, fallbackValue: memConfig)
        expect(writeFailSave == nil && store.autoSaveBlocked == true, "atomic write failure must keep autoSaveBlocked true")
        _ = chmod(dir.path, mode_t(0o700))

        // 4. 恢复可读写后，连续两次切换开关并同步内存配置：两次保存后 Office 与 Home 档案均不得丢失
        if let committed1 = store.saveMergedIfProtected({ $0.enablePurity = false }, fallbackValue: memConfig) {
            memConfig = committed1
            expect(store.autoSaveBlocked == false, "successful merge write must clear autoSaveBlocked")
            expect(memConfig.profiles.count == 2, "first merged save must return recovered profiles to memory")
        } else {
            expect(false, "first merged save after recovery should succeed")
        }

        if let committed2 = store.saveMergedIfProtected({ $0.enablePurity = true }, fallbackValue: memConfig) {
            memConfig = committed2
        } else {
            expect(false, "second consecutive save should succeed")
        }

        if case .loaded(let finalOnDisk) = store.loadOutcome() {
            expect(finalOnDisk.enablePurity == true, "second toggle value persisted")
            expect(finalOnDisk.profiles["Office"] == "http://192.168.1.2:9090" && finalOnDisk.profiles["Home"] == "http://10.0.0.1:9090", "both profiles MUST survive two consecutive saves after recovery")
        } else {
            expect(false, "final config on disk must decode cleanly")
        }
    }

    private static func testParentDirInaccessibleAndCorruptedPrivacyFallback() {
        struct MockPrivacyConfig: Codable, Equatable {
            var enablePurity: Bool = true
            var profiles: [String: String] = [:]
        }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ocw-parent-perm-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cfgURL = dir.appendingPathComponent("config.json")
        let secURL = dir.appendingPathComponent(".secrets.json")
        defer {
            _ = chmod(dir.path, mode_t(0o700))
            _ = chmod(cfgURL.path, mode_t(0o600))
            _ = chmod(secURL.path, mode_t(0o600))
            try? FileManager.default.removeItem(at: dir)
        }

        let makeSafeFallback: () -> MockPrivacyConfig = {
            MockPrivacyConfig(enablePurity: false, profiles: [:])
        }
        let store = ProtectedJSONFileStore<MockPrivacyConfig>(
            fileURL: cfgURL,
            makeDefault: { MockPrivacyConfig(enablePurity: true, profiles: [:]) },
            makeCorruptedFallback: makeSafeFallback
        )

        // 0. 首次安装文件确实不存在（ENOENT）时允许保持默认 enablePurity == true
        if case .loaded(let freshCfg) = store.loadOutcome() {
            expect(freshCfg.enablePurity == true && !store.autoSaveBlocked, "genuine ENOENT first install keeps default enablePurity=true")
        } else {
            expect(false, "genuine ENOENT should load default")
        }

        // 1. 写入 Office 档案与密钥后，取消父目录访问权限 (chmod 000 dir)
        expect(store.save(MockPrivacyConfig(enablePurity: true, profiles: ["Office": "http://192.168.1.1:9090"])) == true, "seed Office config")
        if case .failure = AtomicSecretFileStore.saveSecret("sec-office", for: "Office#1", in: secURL) {
            expect(false, "seed secret should succeed")
        }

        _ = chmod(dir.path, mode_t(0o000))
        if case .readFailed = store.loadOutcome() {
            expect(store.autoSaveBlocked == true, "inaccessible parent dir MUST engage autoSaveBlocked, never treat as missing")
        } else {
            expect(false, "chmod 000 parent dir must return .readFailed")
        }
        // 父目录不可访问时 tryRecoverIfProtected 与 AtomicSecretFileStore.loadAll 同样不得误判为空文件
        expect(store.tryRecoverIfProtected() == nil && store.autoSaveBlocked == true, "tryRecoverIfProtected must stay blocked while parent dir is 000")
        if case .failure = AtomicSecretFileStore.loadAll(from: secURL) {
            expect(true, "AtomicSecretFileStore.loadAll must fail closed when parent dir is 000")
        } else {
            expect(false, "AtomicSecretFileStore.loadAll must NOT return empty dict when parent dir is 000")
        }

        // 2. 恢复父目录权限后新增 Home 档案：原 Office 档案必须无损保留
        _ = chmod(dir.path, mode_t(0o700))
        let fallbackMem = makeSafeFallback()
        if let merged = store.saveMergedIfProtected({ $0.profiles["Home"] = "http://10.0.0.1:9090" }, fallbackValue: fallbackMem) {
            expect(merged.profiles["Office"] == "http://192.168.1.1:9090" && merged.profiles["Home"] == "http://10.0.0.1:9090", "Office MUST survive parent dir permission outage + subsequent Home save")
            expect(store.autoSaveBlocked == false, "protection clears after verified merge save")
        } else {
            expect(false, "merge save after restoring parent dir permission must succeed")
        }

        // 3. 先由文件 000 进入保护态，再使父目录 000，调用 tryRecoverIfProtected 绝不能解除保护覆盖原配置
        _ = chmod(cfgURL.path, mode_t(0o000))
        _ = store.loadOutcome()
        expect(store.autoSaveBlocked == true, "file 000 enters protected state")
        _ = chmod(dir.path, mode_t(0o000))
        expect(store.tryRecoverIfProtected() == nil && store.autoSaveBlocked == true, "parent dir 000 while already protected must NOT unblock")
        _ = chmod(dir.path, mode_t(0o700))
        _ = chmod(cfgURL.path, mode_t(0o600))
        let recovered = store.tryRecoverIfProtected()
        expect(recovered?.profiles["Office"] == "http://192.168.1.1:9090" && store.autoSaveBlocked == false, "restoring permissions recovers Office intact")

        // 4. 配置文件损坏并备份重建时，必须采用隐私安全默认值 enablePurity == false
        try? Data("{truncated".utf8).write(to: cfgURL)
        if case .corruptedBackedUp(let rebuilt, let bakName) = store.loadOutcome() {
            expect(rebuilt.enablePurity == false, "corrupted config rebuild MUST pause IP purity check by default")
            expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(bakName).path), "corrupted config backup file must exist")
        } else {
            expect(false, "corrupted config in writable dir must return .corruptedBackedUp")
        }
    }

    private static func testControllerTokenTrackerSameLocationSwitch() {
        struct MockTargetID: Equatable, Sendable {
            let location: String
            let baseURL: String
            let requiresAuth: Bool
        }

        var seq = 0
        var tracker = ControllerTokenTracker<MockTargetID>(initialToken: "tok-init") {
            seq += 1
            return "tok-\(seq)"
        }
        let targetA = MockTargetID(location: "Office", baseURL: "http://192.168.1.1:9090", requiresAuth: false)
        let targetB = MockTargetID(location: "Office", baseURL: "http://192.168.1.2:9090", requiresAuth: false)

        // 未绑定任何控制器时拒绝所有令牌
        expect(!tracker.accepts(token: "tok-init", expectedTargetID: targetA), "unbound tracker must reject select token")

        // 绑定同位置控制器 A
        expect(tracker.bind(to: targetA) == true, "initial bind to controller A rotates token")
        let tokA = tracker.currentToken
        expect(tracker.accepts(token: tokA, expectedTargetID: targetA), "tokA valid while bound to controller A")
        expect(tracker.bind(to: targetA) == false && tracker.currentToken == tokA, "steady poll on same controller A keeps token stable")

        // 同一网络位置自动切换到控制器 B（分组与节点即使同名）：旧 tokA 必须立即失效
        expect(tracker.bind(to: targetB) == true, "same-location switch A -> B MUST rotate token")
        let tokB = tracker.currentToken
        expect(tokB != tokA, "new token issued for controller B")
        expect(!tracker.accepts(token: tokA, expectedTargetID: targetB), "stale tokA from controller A MUST be rejected on controller B")
        expect(tracker.accepts(token: tokB, expectedTargetID: targetB), "tokB accepted on controller B")

        // 断线解绑后再重连：断线期间与重连后旧 tokB 均失效
        expect(tracker.unbind() == true, "unbind on disconnect")
        expect(!tracker.accepts(token: tokB, expectedTargetID: targetB), "tokB rejected after disconnect")
        expect(tracker.bind(to: targetB) == true && tracker.currentToken != tokB, "reconnect after disconnect issues fresh token")
    }

    private static func testControllerPortMatchingAndPurityGroupBoundaries() {
        // P2-N1: 控制器端口提取与端口变更校验
        expect(ProxyLogic.controllerURLMatchesPort("http://192.168.1.1:9090", expectedPort: 9090) == true, "9090 matches 9090")
        expect(ProxyLogic.controllerURLMatchesPort("http://192.168.1.1:9090", expectedPort: 9091) == false, "stale 9090 authorization must NOT match port 9091")
        expect(ProxyLogic.controllerURLMatchesPort("192.168.1.1:9091/", expectedPort: 9091) == true, "unprefixed host:port normalizes and matches 9091")
        expect(ProxyLogic.controllerURLMatchesPort("http://router.lan/clash", expectedPort: 80) == true, "implicit http port 80")
        expect(ProxyLogic.controllerURLMatchesPort("https://router.lan/clash", expectedPort: 443) == true, "implicit https port 443")

        // P2-N2 & P2-12: AI / Discord / CDN 专属分流词边界识别，按服务精确匹配且杜绝跨服务误记
        for validAI in ["AI", "AI代理", "🤖 AI 专线", "AI-Node", "OpenAI", "ChatGPT", "Claude", "GPT-4o", "人工智能"] {
            expect(!PurityGroupClassifier.traceURLs(for: validAI).isEmpty, "\(validAI) must be recognized as AI group")
            expect(!PurityGroupClassifier.isDefaultLikeGroup(validAI), "\(validAI) must not be treated as default group")
        }
        expect(PurityGroupClassifier.traceURLs(for: "ChatGPT") == ["https://chatgpt.com/cdn-cgi/trace"], "ChatGPT group MUST only probe chatgpt.com")
        expect(PurityGroupClassifier.traceURLs(for: "Claude") == ["https://claude.ai/cdn-cgi/trace"], "Claude group MUST only probe claude.ai")
        expect(PurityGroupClassifier.traceURLs(for: "Copilot").isEmpty && PurityGroupClassifier.traceURLs(for: "Gemini").isEmpty,
               "Copilot/Gemini MUST NOT probe Claude and misattribute exit risk")
        for name in ["Gemini 节点选择", "Copilot 节点选择", "默认 GEMINI", "copilot 漏网之鱼", "Gemini ChatGPT 节点选择"] {
            expect(PurityGroupClassifier.traceURLs(for: name).isEmpty, "\(name) must not reuse another trace")
            expect(!PurityGroupClassifier.isDefaultLikeGroup(name), "\(name) must not share the default purity cache")
        }
        expect(PurityGroupClassifier.isDefaultLikeGroup("节点选择"), "ordinary default selection stays testable")

        for host in ["chatgpt.com", "ipwho.is", "ipinfo.io", "api.ipapi.is"] {
            let endpoint = URL(string: "https://\(host)/")!
            func accepts(_ final: String) -> Bool {
                let response = HTTPURLResponse(url: URL(string: final)!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return PurityProbePolicy.accepts(response, for: endpoint)
            }
            expect(accepts(endpoint.absoluteString), "\(host) accepts direct HTTPS response")
            expect(!accepts("https://\(host).example.invalid/"), "\(host) rejects cross-host 200")
            expect(!accepts("http://\(host)/"), "\(host) rejects downgraded 200")
            expect(!accepts("https://\(host):8443/"), "\(host) rejects a different origin port")
        }
        expect(PurityGroupClassifier.traceURLs(for: "Discord代理") == ["https://discord.com/cdn-cgi/trace"], "Discord group trace URL")
        expect(PurityGroupClassifier.traceURLs(for: "CDN加速") == ["https://www.cloudflare.com/cdn-cgi/trace"], "CDN group trace URL")

        for nonSpecial in ["Taiwan", "🇹🇼 Taiwan 01", "Thailand", "Spain", "Bahrain", "Main", "Gmail", "Domain", "Container", "Failover", "Daily"] {
            expect(PurityGroupClassifier.traceURLs(for: nonSpecial).isEmpty, "\(nonSpecial) MUST NOT false-positive as AI/CDN group")
        }
        expect(PurityGroupClassifier.isDefaultLikeGroup("🚀 默认策略") == true, "默认策略 is default-like")
        expect(PurityGroupClassifier.isDefaultLikeGroup("GLOBAL") == true, "GLOBAL is default-like")

        // P3-1: 严格 1–65535 整数端口校验，拒绝非法文本静默回退 9090
        expect(ProxyLogic.parseValidPort("9090") == 9090, "valid port 9090")
        expect(ProxyLogic.parseValidPort(" 1 ") == 1 && ProxyLogic.parseValidPort("65535") == 65535, "boundary ports 1 and 65535")
        for invalidPort in ["", "   ", "0", "-1", "65536", "99999", "abc", "9090a", "12.3"] {
            expect(ProxyLogic.parseValidPort(invalidPort) == nil, "invalid port '\(invalidPort)' MUST return nil")
        }

        // P2-2: 已存在配置文件缺失 enableIPPurityCheck 字段或值为 null 时，默认关闭外联探测
        struct ExistingConfigProbe: Decodable {
            let enableIPPurityCheck: Bool
            enum CodingKeys: String, CodingKey { case enableIPPurityCheck }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                enableIPPurityCheck = try ConfigDecodingPolicy.decodeExistingPurityEnabled(from: c, forKey: .enableIPPurityCheck)
            }
        }
        let emptyObj = try? JSONDecoder().decode(ExistingConfigProbe.self, from: Data("{}".utf8))
        let nullField = try? JSONDecoder().decode(ExistingConfigProbe.self, from: Data("{\"enableIPPurityCheck\":null}".utf8))
        let trueField = try? JSONDecoder().decode(ExistingConfigProbe.self, from: Data("{\"enableIPPurityCheck\":true}".utf8))
        let falseField = try? JSONDecoder().decode(ExistingConfigProbe.self, from: Data("{\"enableIPPurityCheck\":false}".utf8))
        expect(emptyObj?.enableIPPurityCheck == false, "existing {} config MUST default enableIPPurityCheck to false")
        expect(nullField?.enableIPPurityCheck == false, "existing null field MUST default enableIPPurityCheck to false")
        expect(trueField?.enableIPPurityCheck == true, "explicit true preserved")
        expect(falseField?.enableIPPurityCheck == false, "explicit false preserved")

        // P1-E: 大小写无关的 HTTP/HTTPS 协议解析、非法协议/端口拒绝与 user:pass/query 剥离
        expect(ProxyLogic.normalizeControllerURL("HTTPS://router.lan:9090/") == "https://router.lan:9090", "uppercase HTTPS:// must normalize without prepending http://")
        expect(ProxyLogic.normalizeControllerURL("Http://192.168.1.2:9090/clash/") == "http://192.168.1.2:9090/clash", "mixed-case Http:// normalized")
        let builtUpper = ProxyLogic.buildControllerURL(baseURL: "HTTPS://router.lan:9090", encodedSubpath: "/version")
        expect(builtUpper?.scheme == "https" && builtUpper?.host == "router.lan" && builtUpper?.port == 9090, "HTTPS://router.lan:9090 must keep host=router.lan and scheme=https")
        expect(ProxyLogic.normalizeControllerURL("http://admin:topsecret@router.lan:9090/clash/?token=abc#frag") == "http://router.lan:9090/clash", "userinfo, query and fragment stripped from controller base URL")
        for invalidURL in ["ftp://router.lan:9090", "file:///etc/passwd", "http://router.lan:99999", "http://router.lan:abc", "https:///nohost", "http:router.lan"] {
            expect(!ProxyLogic.isValidControllerBaseURL(invalidURL), "invalid controller URL '\(invalidURL)' MUST be rejected")
        }

        // P2-J & P2-07: 共享快照写入与历史快照解码双层脱敏
        let sanitized = ProxyLogic.sanitizeSnapshotErrorMessage("Auth failed: Bearer super-secret-123 at https://user:pw@router.lan:9090/api?key=xyz")
        expect(sanitized?.contains("super-secret-123") == false && sanitized?.contains("user:pw") == false && sanitized?.contains("key=xyz") == false, "snapshot error must strip Bearer token, userinfo and query params")

        let legacySnapshotJSON = """
        {
          "updatedAt": "2026-12-14T00:00:00Z",
          "activeLocation": "Office",
          "systemLocation": "Office",
          "followSystemLocation": true,
          "resolvedAPIURL": "HTTPS://admin:secretpw@router.lan:9090?token=leak#frag",
          "overallStatusRaw": "offline",
          "lastError": "HTTP 401 Bearer secret-token-999 from http://u:p@router.lan:9090/version?secret=1",
          "networkSummary": "ok",
          "diagSeverityRaw": "ok",
          "hasDNSMissing": false,
          "issues": [],
          "groups": [],
          "actionToken": "tok"
        }
        """
        let snapDec = JSONDecoder()
        snapDec.dateDecodingStrategy = .iso8601
        let decodedSnap = try? snapDec.decode(WidgetSnapshot.self, from: Data(legacySnapshotJSON.utf8))
        expect(decodedSnap?.resolvedAPIURL == "https://router.lan:9090", "legacy snapshot resolvedAPIURL must strip userinfo, query and fragment on decode")
        expect(decodedSnap?.lastError?.contains("secret-token-999") == false && decodedSnap?.lastError?.contains("u:p") == false && decodedSnap?.lastError?.contains("secret=1") == false, "legacy snapshot lastError must sanitize credentials on decode")

        // P2-06: 显式端口后直接跟 ?query 或 #fragment（无斜杠）的合法 IPv4/域名与 IPv6 地址必须正确解析
        expect(ProxyLogic.normalizeControllerURL("HTTPS://router.lan:9090?token=dummy") == "https://router.lan:9090", "port followed directly by ?query must normalize cleanly")
        expect(ProxyLogic.normalizeControllerURL("https://[::1]:9090#foo") == "https://[::1]:9090", "IPv6 port followed directly by #fragment must normalize cleanly")

        // P1-01: moveExclusive (RENAME_EXCL) 首次安装遇目标在暂存期间出现时必须拒绝覆盖交换
        let r7Dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ocw-r7-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: r7Dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(r7Dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: r7Dir)
        }
        let freshStage = r7Dir.appendingPathComponent("FreshStage.app", isDirectory: true)
        let freshDest = r7Dir.appendingPathComponent("FreshDest.app", isDirectory: true)
        seedMockAppBundle(at: freshStage, bundleID: "io.github.openclashwidget", marker: "staged-new")
        try? AtomicBundleSwapper.moveExclusive(stagePath: freshStage.path, destPath: freshDest.path)
        expect((try? String(contentsOf: freshDest.appendingPathComponent("marker.txt"), encoding: .utf8)) == "staged-new", "moveExclusive succeeds when destination is absent")

        let raceStage = r7Dir.appendingPathComponent("RaceStage.app", isDirectory: true)
        seedMockAppBundle(at: raceStage, bundleID: "io.github.openclashwidget", marker: "race-staged")
        do {
            try AtomicBundleSwapper.moveExclusive(stagePath: raceStage.path, destPath: freshDest.path)
            expect(false, "moveExclusive MUST fail with EEXIST if another app appeared at dest during staging")
        } catch {
            expect((try? String(contentsOf: freshDest.appendingPathComponent("marker.txt"), encoding: .utf8)) == "staged-new", "newly appeared app at dest must NOT be swapped into stage")
            expect((try? String(contentsOf: raceStage.appendingPathComponent("marker.txt"), encoding: .utf8)) == "race-staged", "stage bundle remains in stage dir")
        }

        // P1-03: unlinkRegularFileOnly 仅允许删除普通文件，严禁删除非空目录或符号链接
        let nonEmptyDir = r7Dir.appendingPathComponent("snapshot.json", isDirectory: true)
        try? FileManager.default.createDirectory(at: nonEmptyDir, withIntermediateDirectories: true)
        try? Data("keep".utf8).write(to: nonEmptyDir.appendingPathComponent("child.txt"))
        if case .failure = unlinkRegularFileOnly(at: nonEmptyDir.path) {
            expect(FileManager.default.fileExists(atPath: nonEmptyDir.appendingPathComponent("child.txt").path), "non-empty directory at legacy snapshot.json MUST NOT be deleted")
        } else {
            expect(false, "unlinkRegularFileOnly MUST reject directory")
        }
        let regFile = r7Dir.appendingPathComponent("legacy.plist")
        try? Data("plist".utf8).write(to: regFile)
        if case .success(let removed) = unlinkRegularFileOnly(at: regFile.path) {
            expect(removed == true && !FileManager.default.fileExists(atPath: regFile.path), "regular file unlinked cleanly")
        } else {
            expect(false, "unlinkRegularFileOnly should unlink regular file")
        }

        // P2-08: 密钥文件路径被 0700 目录占据时，loadAll 必须拒绝读取且绝不将目录权限改为 0600
        let secAsDir = r7Dir.appendingPathComponent(".secrets-dir.json", isDirectory: true)
        try? FileManager.default.createDirectory(at: secAsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = chmod(secAsDir.path, mode_t(0o700))
        if case .failure = AtomicSecretFileStore.loadAll(from: secAsDir) {
            var dirSt = Darwin.stat()
            expect(Darwin.lstat(secAsDir.path, &dirSt) == 0 && (dirSt.st_mode & 0o777) == 0o700, "directory occupying secret path MUST keep 0700 mode")
        } else {
            expect(false, "directory at secret path must return failure")
        }
    }

    private static func testRound8SecurityAndReliabilityRegressions() {
        let r8Dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ocw-r8-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: r8Dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(r8Dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: r8Dir)
        }

        // 1. P1-01: 换包已完成后若助手异常返回非 0，目录身份核验必须判定为 swappedDespiteHelperFailure（严禁把暂存目录中的旧版备份当垃圾删掉）
        let oldDest = r8Dir.appendingPathComponent("Installed.app", isDirectory: true)
        let newStage = r8Dir.appendingPathComponent("Staged.app", isDirectory: true)
        seedMockAppBundle(at: oldDest, bundleID: "io.github.openclashwidget", marker: "old-v1.2.6")
        seedMockAppBundle(at: newStage, bundleID: "io.github.openclashwidget", marker: "new-v1.2.7")

        func inodeKey(_ url: URL) -> String {
            var st = Darwin.stat()
            guard Darwin.lstat(url.path, &st) == 0 else { return "" }
            return "\(st.st_dev):\(st.st_ino)"
        }
        let preDestIno = inodeKey(oldDest)
        let preStageIno = inodeKey(newStage)
        expect(!preDestIno.isEmpty && !preStageIno.isEmpty && preDestIno != preStageIno, "pre-swap bundle inodes distinct")
        expect(
            AtomicBundleSwapper.classifyPostSwapState(
                preDestInode: preDestIno,
                preStageInode: preStageIno,
                curDestInode: preDestIno,
                curStageInode: preStageIno,
                helperSucceeded: false
            ) == .notSwapped,
            "unchanged inodes with helper failure classified as notSwapped (safe to clean staging)"
        )
        try? AtomicBundleSwapper.swapOrMove(stagePath: newStage.path, destPath: oldDest.path)
        let curDestIno = inodeKey(oldDest)
        let curStageIno = inodeKey(newStage)
        expect(
            AtomicBundleSwapper.classifyPostSwapState(
                preDestInode: preDestIno,
                preStageInode: preStageIno,
                curDestInode: curDestIno,
                curStageInode: curStageIno,
                helperSucceeded: false
            ) == .swappedDespiteHelperFailure,
            "swapped inodes with abnormal helper exit MUST be classified as swappedDespiteHelperFailure (MUST preserve staging backup)"
        )
        expect(
            AtomicBundleSwapper.classifyPostSwapState(
                preDestInode: preDestIno,
                preStageInode: preStageIno,
                curDestInode: curDestIno,
                curStageInode: curStageIno,
                helperSucceeded: true
            ) == .swappedCleanly,
            "swapped inodes with exit 0 classified as swappedCleanly"
        )
        expect(
            AtomicBundleSwapper.classifyPostSwapState(
                preDestInode: preDestIno,
                preStageInode: preStageIno,
                curDestInode: preDestIno,
                curStageInode: preStageIno,
                helperSucceeded: true
            ) == .indeterminate,
            "unchanged inodes despite exit 0 MUST be classified as indeterminate"
        )

        // 2. P1-02: 两个独立配置存储实例交错修改不同位置密钥时，后保存实例不得用旧内存把另一位置回指到已删除密钥
        struct MultiLocEntry: Codable, Equatable {
            var locationName: String
            var secretKey: String?
            var apiPort: Int
        }
        struct MultiLocConfig: Codable, Equatable {
            var profiles: [String: MultiLocEntry]
        }
        let multiCfgURL = r8Dir.appendingPathComponent("multi-config.json")
        let multiSecURL = r8Dir.appendingPathComponent(".multi-secrets.json")
        _ = AtomicSecretFileStore.saveSecret("home-secret-0", for: "K0", in: multiSecURL)
        _ = AtomicSecretFileStore.saveSecret("office-secret-0", for: "J0", in: multiSecURL)
        let initialMulti = MultiLocConfig(profiles: [
            "Home": MultiLocEntry(locationName: "Home", secretKey: "K0", apiPort: 9090),
            "Office": MultiLocEntry(locationName: "Office", secretKey: "J0", apiPort: 9090)
        ])

        let storeA = ProtectedJSONFileStore<MultiLocConfig>(fileURL: multiCfgURL, makeDefault: { initialMulti })
        let storeB = ProtectedJSONFileStore<MultiLocConfig>(fileURL: multiCfgURL, makeDefault: { initialMulti })
        expect(storeA.save(initialMulti), "seed initial multi-location config")

        var staleMemA: MultiLocConfig? = nil
        if case .loaded(let loadedA) = storeA.loadOutcome() { staleMemA = loadedA }
        var staleMemB: MultiLocConfig? = nil
        if case .loaded(let loadedB) = storeB.loadOutcome() { staleMemB = loadedB }
        expect(staleMemA?.profiles["Home"]?.secretKey == "K0" && staleMemB?.profiles["Home"]?.secretKey == "K0", "both instances hold K0 initially")

        // 实例 A 修改 Home 密钥为 home-secret-1（生成 K1 并删除 K0）
        let txA = storeA.commitProfileSecretTransaction(
            secretsURL: multiSecURL,
            fallbackValue: staleMemA!,
            locationName: "Home",
            explicitSecret: "home-secret-1",
            extractLiveSecretKey: { $0.profiles[$1]?.secretKey },
            applyProfileMutation: { liveCfg, resolvedKey in
                liveCfg.profiles["Home"] = MultiLocEntry(locationName: "Home", secretKey: resolvedKey, apiPort: 9090)
            },
            isSecretKeyReferenced: { cfg, key in
                cfg.profiles.values.contains { ($0.secretKey ?? $0.locationName) == key }
            }
        )
        var keyK1: String? = nil
        if case .success(let resA) = txA {
            keyK1 = resA.committed.profiles["Home"]?.secretKey
        }
        expect(keyK1 != nil && keyK1 != "K0", "instance A rotated Home secret key to K1")
        let k0Reload = AtomicSecretFileStore.loadSecret(for: "K0", from: multiSecURL)
        if case .success(let oldK0Val) = k0Reload {
            expect(oldK0Val.isEmpty, "obsolete K0 removed after instance A commit")
        } else {
            expect(false, "reloading K0 after instance A commit MUST succeed (got \(k0Reload))")
        }

        // 实例 B 仍持有旧内存（Home -> K0），仅修改 Office 密钥为 office-secret-1
        let txB = storeB.commitProfileSecretTransaction(
            secretsURL: multiSecURL,
            fallbackValue: staleMemB!,
            locationName: "Office",
            explicitSecret: "office-secret-1",
            extractLiveSecretKey: { $0.profiles[$1]?.secretKey },
            applyProfileMutation: { liveCfg, resolvedKey in
                liveCfg.profiles["Office"] = MultiLocEntry(locationName: "Office", secretKey: resolvedKey, apiPort: 9091)
            },
            isSecretKeyReferenced: { cfg, key in
                cfg.profiles.values.contains { ($0.secretKey ?? $0.locationName) == key }
            }
        )
        if case .success(let resB) = txB {
            expect(resB.committed.profiles["Home"]?.secretKey == keyK1, "instance B MUST preserve Home -> K1 from disk instead of reverting to deleted K0")
            let keyJ1 = resB.committed.profiles["Office"]?.secretKey ?? ""
            expect(!keyJ1.isEmpty && keyJ1 != "J0", "instance B rotated Office secret key to J1")
            if case .success(let homeVal) = AtomicSecretFileStore.loadSecret(for: keyK1 ?? "", from: multiSecURL),
               case .success(let officeVal) = AtomicSecretFileStore.loadSecret(for: keyJ1, from: multiSecURL) {
                expect(homeVal == "home-secret-1", "Home secret K1 remains intact and readable after instance B save")
                expect(officeVal == "office-secret-1", "Office secret J1 readable after instance B save")
            } else {
                expect(false, "both Home K1 and Office J1 secrets must load cleanly")
            }
        } else {
            expect(false, "instance B transaction must succeed")
        }

        // 3. P1-03: 无写端命名管道（FIFO）作为密钥文件、配置文件或锁文件时，必须在有界时间内立即拒绝（绝不永久阻塞）
        let fifoSecretURL = r8Dir.appendingPathComponent("fifo-secrets.json")
        expect(Darwin.mkfifo(fifoSecretURL.path, mode_t(0o600)) == 0, "create writerless FIFO for secret store test")
        let t0 = Date()
        let fifoLoadRes = AtomicSecretFileStore.loadSecret(for: "Home", from: fifoSecretURL, lockTimeout: 0.1)
        AtomicSecretFileStore.enforcePermissions(at: fifoSecretURL)
        let fifoCfgStore = ProtectedJSONFileStore<MultiLocConfig>(fileURL: fifoSecretURL, makeDefault: { initialMulti })
        let fifoCfgOut = fifoCfgStore.loadOutcome()
        let fifoLockCode = KernelFileLock.runWithExclusiveLock(
            lockPath: fifoSecretURL.path,
            timeout: 0.1,
            command: "/usr/bin/true",
            arguments: []
        )
        let fifoElapsed = Date().timeIntervalSince(t0)
        expect(fifoElapsed < 0.8, "all FIFO operations MUST return non-blockingly (<0.8s, actual=\(fifoElapsed)s)")
        if case .failure = fifoLoadRes {
            expect(true, "loadSecret on FIFO rejected immediately")
        } else {
            expect(false, "loadSecret on FIFO MUST fail closed")
        }
        if case .readFailed = fifoCfgOut {
            expect(fifoCfgStore.autoSaveBlocked == true, "ProtectedJSONFileStore on FIFO enters autoSaveBlocked")
        } else {
            expect(false, "ProtectedJSONFileStore on FIFO MUST return readFailed")
        }
        expect(fifoLockCode == KernelFileLock.lockPermissionExitCode, "KernelFileLock on FIFO MUST reject with 77")

        // 4. P2-03: 同一出口自动轮询与手动测速乱序返回时，单调序号仲裁器必须保留较新发起的采样值
        var delayTracker = MonotonicDelayTracker()
        let pollSeq = delayTracker.issueRequestSequence()
        let manualSeq = delayTracker.issueRequestSequence()
        let firstCommit = delayTracker.recordOrKeepNewer(target: "SG-Leaf-01", delay: 86, requestSeq: manualSeq)
        expect(firstCommit.accepted == true && firstCommit.effectiveDelay == 86, "newer manual test commits 86ms")
        let latePollCommit = delayTracker.recordOrKeepNewer(target: "SG-Leaf-01", delay: 390, requestSeq: pollSeq)
        expect(latePollCommit.accepted == false && latePollCommit.effectiveDelay == 86, "older late-returning poll MUST NOT overwrite newer 86ms")

        let oldManualSeq = delayTracker.issueRequestSequence()
        let newerPollSeq = delayTracker.issueRequestSequence()
        let newerPollCommit = delayTracker.recordOrKeepNewer(target: "SG-Leaf-01", delay: 95, requestSeq: newerPollSeq)
        expect(newerPollCommit.accepted == true && newerPollCommit.effectiveDelay == 95, "newer poll commits 95ms")
        let lateManualCommit = delayTracker.recordOrKeepNewer(target: "SG-Leaf-01", delay: nil, requestSeq: oldManualSeq)
        expect(lateManualCommit.accepted == false && lateManualCommit.effectiveDelay == 95, "older late-returning manual test MUST NOT overwrite newer 95ms")

        // 5. P2-04: 查询参数包含邮箱 @ 时，单次与重复脱敏均必须完整剥离全部查询参数且保留正确主机名
        let trickyError = "https://router.lan?email=a@b.example&token=dummy"
        let onceSanitized = ProxyLogic.sanitizeSnapshotErrorMessage(trickyError)
        let twiceSanitized = ProxyLogic.sanitizeSnapshotErrorMessage(onceSanitized)
        expect(onceSanitized == "https://router.lan", "query containing @ must strip query first and preserve router.lan (got \(onceSanitized ?? "nil"))")
        expect(twiceSanitized == "https://router.lan", "double sanitization must remain https://router.lan")

        let trickyWithAuth = "Error at https://admin:p@ss@router.lan:9090/api?email=a@b.example&token=dummy#sec@frag"
        expect(
            ProxyLogic.sanitizeSnapshotErrorMessage(trickyWithAuth) == "Error at https://router.lan:9090/api",
            "both userinfo with @ and query/fragment with @ stripped cleanly"
        )

        // 6. P2-05: 历史快照缺失 updatedAt 或携带超前未来时间戳时，必须确定性判定为过期（绝不每次重读刷新当前时间）
        let noTimestampJSON = """
        {
          "activeLocation": "Office",
          "systemLocation": "Office",
          "followSystemLocation": true,
          "overallStatusRaw": "healthy",
          "networkSummary": "ok",
          "diagSeverityRaw": "ok",
          "hasDNSMissing": false,
          "issues": [],
          "groups": []
        }
        """
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let snapFirst = try? dec.decode(WidgetSnapshot.self, from: Data(noTimestampJSON.utf8))
        Thread.sleep(forTimeInterval: 0.02)
        let snapSecond = try? dec.decode(WidgetSnapshot.self, from: Data(noTimestampJSON.utf8))
        let refNow = Date()
        expect(snapFirst?.updatedAt == .distantPast && snapFirst?.updatedAt == snapSecond?.updatedAt, "missing updatedAt MUST decode deterministically to distantPast")
        expect(snapFirst?.isStale(at: refNow) == true, "snapshot missing updatedAt MUST be marked stale")

        let futureSnap = WidgetSnapshot(
            updatedAt: refNow.addingTimeInterval(3600),
            activeLocation: "Office",
            systemLocation: "Office",
            followSystemLocation: true,
            resolvedAPIURL: nil,
            kernelVersion: nil,
            overallStatusRaw: "healthy",
            lastError: nil,
            networkSummary: "ok",
            diagSeverityRaw: "ok",
            hasDNSMissing: false,
            issues: [],
            groups: []
        )
        expect(futureSnap.isStale(at: refNow) == true, "future-skewed snapshot (>60s ahead) MUST be marked stale")
        let freshSnap = WidgetSnapshot(
            updatedAt: refNow.addingTimeInterval(-30),
            activeLocation: "Office",
            systemLocation: "Office",
            followSystemLocation: true,
            resolvedAPIURL: nil,
            kernelVersion: nil,
            overallStatusRaw: "healthy",
            lastError: nil,
            networkSummary: "ok",
            diagSeverityRaw: "ok",
            hasDNSMissing: false,
            issues: [],
            groups: []
        )
        expect(freshSnap.isStale(at: refNow) == false, "fresh snapshot (-30s) is not stale")
    }

    private static func testRound9FaultInjectionRegressions() {
        let r9Dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ocw-r9-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: r9Dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(r9Dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: r9Dir)
        }

        // 1. P1-01: 宿主单实例锁路径被 FIFO 或硬链接占据时，两次获取均不得返回 .acquired（宿主入口严格要求 == .acquired 才放行启动）
        let fifoHostLock = r9Dir.appendingPathComponent(".fifo-host.lock")
        expect(Darwin.mkfifo(fifoHostLock.path, mode_t(0o600)) == 0, "create FIFO at host lock path")
        let fifoAttempt1 = HostSingleInstanceLock.tryAcquireIsolated(lockPath: fifoHostLock.path, timeout: 0.05)
        let fifoAttempt2 = HostSingleInstanceLock.tryAcquireIsolated(lockPath: fifoHostLock.path, timeout: 0.05)
        expect(fifoAttempt1.outcome == .lockUnavailable && fifoAttempt1.outcome != .acquired, "FIFO host lock attempt 1 MUST NOT acquire")
        expect(fifoAttempt2.outcome == .lockUnavailable && fifoAttempt2.outcome != .acquired, "FIFO host lock attempt 2 MUST NOT acquire")

        let realHostLock = r9Dir.appendingPathComponent(".real-host.lock")
        let firstHost = HostSingleInstanceLock.tryAcquireIsolated(lockPath: realHostLock.path, timeout: 0.05)
        expect(firstHost.outcome == .acquired && firstHost.fd >= 0, "first host acquires single-instance lock")
        let secondHost = HostSingleInstanceLock.tryAcquireIsolated(lockPath: realHostLock.path, timeout: 0.05)
        expect(secondHost.outcome == .alreadyRunning && secondHost.fd < 0, "second host rejected with alreadyRunning")
        if firstHost.fd >= 0 {
            _ = flock(firstHost.fd, LOCK_UN)
            _ = Darwin.close(firstHost.fd)
        }
        let thirdHost = HostSingleInstanceLock.tryAcquireIsolated(lockPath: realHostLock.path, timeout: 0.05)
        expect(thirdHost.outcome == .acquired && thirdHost.fd >= 0, "new host acquires lock cleanly after previous instance exits")
        if thirdHost.fd >= 0 {
            _ = flock(thirdHost.fd, LOCK_UN)
            _ = Darwin.close(thirdHost.fd)
        }

        // 2. P1-02: 切直连请求超时前已启动（读到旧 rule 模式并在测速途中）的轮询，绝不得在超时发生后提前解除外联冻结
        var freezeGate = DirectModePurityFreezeGate()
        var mutGen: UInt64 = 0
        expect(!freezeGate.isBlocked(currentMode: "rule"), "initial rule mode allows purity probe")

        // 发起切直连请求（mutGen: 0 -> 1）
        freezeGate.beginDirectTransition(mutationGeneration: &mutGen)
        expect(mutGen == 1 && freezeGate.isBlocked(currentMode: "rule"), "purity immediately blocked when direct transition begins")

        // 请求尚未超时前，新轮询以 preTimeoutPollGen = 1 启动并读到了旧的 rule 模式
        let preTimeoutPollGen = mutGen
        freezeGate.reconcileVerifiedControllerMode("rule", cycleMutationGeneration: preTimeoutPollGen)
        expect(freezeGate.isBlocked(currentMode: "rule"), "in-flight direct transition MUST NOT be unfrozen by concurrent poll")

        // 切直连请求发生超时，结果不明（mutGen: 1 -> 2，锁定解冻门槛 >= 2）
        freezeGate.markDirectTransitionUncertain(mutationGeneration: &mutGen)
        expect(mutGen == 2 && freezeGate.isBlocked(currentMode: "rule"), "timeout keeps purity frozen awaiting post-timeout verification")

        // 超时前启动的旧轮询（preTimeoutPollGen = 1）此时才完成测速并尝试回写旧 rule 模式 -> 必须拒绝解冻！
        freezeGate.reconcileVerifiedControllerMode("rule", cycleMutationGeneration: preTimeoutPollGen)
        expect(freezeGate.isBlocked(currentMode: "rule"), "pre-timeout poll (gen=1) MUST NOT unfreeze purity after timeout (minGen=2)")

        // 超时后新发起的核实刷新（postTimeoutPollGen = 2）真实读回控制器模式后才允许同步解冻（若真实模式为 direct 则仍由 currentMode 阻断）
        let postTimeoutPollGen = mutGen
        freezeGate.reconcileVerifiedControllerMode("direct", cycleMutationGeneration: postTimeoutPollGen)
        expect(freezeGate.isBlocked(currentMode: "direct"), "if controller actually switched to direct, purity remains blocked")

        // 另一分支：超时后真实核实控制器仍处于 rule 模式，此时才安全恢复外联许可
        freezeGate.beginDirectTransition(mutationGeneration: &mutGen)
        freezeGate.markDirectTransitionUncertain(mutationGeneration: &mutGen)
        freezeGate.reconcileVerifiedControllerMode("rule", cycleMutationGeneration: mutGen)
        expect(!freezeGate.isBlocked(currentMode: "rule"), "post-timeout verified rule refresh (gen >= minGen) safely unfreezes")

        // 3. P2-01: 刷新完成与数据提交严格分离（代次失配中途返回不得谎报完成，断线结束不得谎报已提交节点数据）
        var refTracker = RefreshGenerationTracker()
        let followUpOnAbort = refTracker.finishCycle(startedConfigGen: 1, liveConfigGen: 2, abortedByGenerationChange: true)
        expect(followUpOnAbort == true && refTracker.completedCycleGen == 0, "aborted cycle MUST NOT advance completedCycleGen and must request follow-up")
        expect(!refTracker.hasCommittedData(minConfigGen: 1, minMutationGen: 1), "aborted cycle has committed == false")

        let followUpOffline = refTracker.finishCycle(startedConfigGen: 2, liveConfigGen: 2, abortedByGenerationChange: false)
        expect(followUpOffline == false && refTracker.completedCycleGen == 2, "offline cycle completes without deadlock")
        expect(!refTracker.hasCommittedData(minConfigGen: 2, minMutationGen: 1), "offline cycle MUST still report hasCommittedData == false")

        refTracker.recordDataCommitted(cycleConfigGen: 3, cycleMutationGen: 2)
        let followUpSuccess = refTracker.finishCycle(startedConfigGen: 3, liveConfigGen: 3, abortedByGenerationChange: false)
        expect(followUpSuccess == false && refTracker.completedCycleGen == 3, "successful cycle advances completedCycleGen to 3")
        expect(refTracker.hasCommittedData(minConfigGen: 3, minMutationGen: 2), "committed data confirmed only after recordDataCommitted")

        // 4. P2-03: 0644 密钥文件因 UF_IMMUTABLE 导致 fchmod(0600) 失败时，必须拒绝读取与使用（解锁后自动收敛为 0600 并恢复可读）
        let immutSecretURL = r9Dir.appendingPathComponent(".immutable-secrets.json")
        try? Data("{\"Home\":\"top-secret\"}".utf8).write(to: immutSecretURL)
        _ = Darwin.chmod(immutSecretURL.path, mode_t(0o644))
        let chflagsRC = Darwin.chflags(immutSecretURL.path, UInt32(UF_IMMUTABLE))
        defer {
            _ = Darwin.chflags(immutSecretURL.path, 0)
        }
        if chflagsRC == 0 {
            expect(AtomicSecretFileStore.enforcePermissions(at: immutSecretURL) == false, "enforcePermissions MUST return false when 0644 file cannot be chmodded to 0600")
            if case .failure = AtomicSecretFileStore.loadSecret(for: "Home", from: immutSecretURL) {
                expect(true, "loadSecret MUST reject 0644 file when fchmod(0600) fails")
            } else {
                expect(false, "loadSecret MUST NOT accept world-readable 0644 secret file after fchmod failure")
            }
            _ = Darwin.chflags(immutSecretURL.path, 0)
            if case .success(let val) = AtomicSecretFileStore.loadSecret(for: "Home", from: immutSecretURL) {
                var fixedSt = Darwin.stat()
                expect(val == "top-secret" && Darwin.lstat(immutSecretURL.path, &fixedSt) == 0 && (fixedSt.st_mode & 0o777) == 0o600, "once mutable, file converges to 0600 and loads cleanly")
            } else {
                expect(false, "mutable secret file should converge to 0600 and load")
            }
        } else {
            expect(false, "chflags(UF_IMMUTABLE) on user temp file should succeed on macOS")
        }
    }

    private static func testRound10LockAndFreezeRegressions() {
        let r10Dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ocw-r10-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: r10Dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(r10Dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: r10Dir)
        }

        // 1. P2-03: 宿主交接锁（requireReadWriteForHost: true）必须与 HostSingleInstanceLock 保持同一只读拒绝契约（0400 锁文件双方均拒绝）
        let roLock = r10Dir.appendingPathComponent(".ro-host.lock")
        try? Data().write(to: roLock)
        _ = Darwin.chmod(roLock.path, mode_t(0o400))
        defer { _ = Darwin.chmod(roLock.path, mode_t(0o600)) }

        let hostRO = HostSingleInstanceLock.tryAcquireIsolated(lockPath: roLock.path, timeout: 0.05)
        let helperRO = KernelFileLock.runWithExclusiveLock(
            lockPath: roLock.path,
            timeout: 0.05,
            command: "/usr/bin/true",
            arguments: [],
            requireReadWriteForHost: true
        )
        expect(hostRO.outcome == .lockUnavailable, "host rejects 0400 read-only lock file")
        expect(helperRO == KernelFileLock.lockPermissionExitCode, "host-flock helper MUST also reject 0400 lock file with 77 (no O_RDONLY fallback)")

        _ = Darwin.chmod(roLock.path, mode_t(0o600))
        let helperRW = KernelFileLock.runWithExclusiveLock(
            lockPath: roLock.path,
            timeout: 0.1,
            command: "/usr/bin/true",
            arguments: [],
            requireReadWriteForHost: true
        )
        expect(helperRW == 0, "host-flock helper succeeds once lock file is 0600 writable")

        // 2. P1-02: 切直连超时后同址断线解绑不得解除外联冻结，仅更换控制器端点（resetOnEndpointChange）或超时后重新读回真实模式才可解冻
        var gate = DirectModePurityFreezeGate()
        var mGen: UInt64 = 10
        gate.beginDirectTransition(mutationGeneration: &mGen)
        gate.markDirectTransitionUncertain(mutationGeneration: &mGen)
        expect(gate.isBlocked(currentMode: "rule"), "frozen after direct timeout")
        // 模拟同址断线（不调用 resetOnEndpointChange）
        expect(gate.isBlocked(currentMode: "rule"), "same-endpoint disconnect MUST keep direct freeze active")
        gate.resetOnEndpointChange()
        expect(!gate.isBlocked(currentMode: "rule"), "explicit endpoint change resets freeze state")

        // 3. P2-01: 连续失败结算（failedSettled）应正常推进 completedCycleGen 且不触发无限立即补刷，同时保持 hasCommittedData == false
        var tracker = RefreshGenerationTracker()
        for _ in 1...5 {
            let needsFollowUp = tracker.finishCycle(startedConfigGen: 1, liveConfigGen: 1, abortedByGenerationChange: false)
            expect(needsFollowUp == false && tracker.completedCycleGen == 1, "failed-settled cycle completes without infinite immediate retry")
            expect(!tracker.hasCommittedData(minConfigGen: 1, minMutationGen: 1), "failed-settled cycle keeps committed == false")
        }
    }

    private static func testRound11HardeningRegressions() {
        let r11Dir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ocw-r11-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: r11Dir, withIntermediateDirectories: true)
        defer {
            _ = chmod(r11Dir.path, mode_t(0o700))
            try? FileManager.default.removeItem(at: r11Dir)
        }

        // 1. P1-02: 严格白名单模式校验（仅 rule / global 允许外联；direct、含尾随空格 "direct "、空串、unknown 均必须保持阻断且不可解冻）
        var gate = DirectModePurityFreezeGate()
        var mutGen: UInt64 = 0
        for blockedMode in ["direct", "direct ", " DIRECT ", "", "   ", "unknown", "script"] {
            expect(DirectModePurityFreezeGate.normalizedAllowedProxyMode(blockedMode) == nil, "mode '\(blockedMode)' MUST NOT be allowed for purity probe")
            gate.beginDirectTransition(mutationGeneration: &mutGen)
            gate.markDirectTransitionUncertain(mutationGeneration: &mutGen)
            gate.reconcileVerifiedControllerMode(blockedMode, cycleMutationGeneration: mutGen)
            expect(gate.isBlocked(currentMode: blockedMode), "mode '\(blockedMode)' MUST remain blocked after timeout reconcile")
            expect(gate.isBlocked(currentMode: "rule"), "abnormal mode '\(blockedMode)' MUST NOT unfreeze freeze gate")
        }
        gate.reconcileVerifiedControllerMode("rule", cycleMutationGeneration: mutGen)
        expect(!gate.isBlocked(currentMode: "rule"), "explicit verified 'rule' mode unfreezes gate")
        expect(!gate.isBlocked(currentMode: "global"), "explicit verified 'global' mode allows purity probe")

        // 2. P2-03: 运行中 config.json 被移走（ENOENT）后，以 fallbackConfig 携带旧 secretKey 保存未编辑密钥的档案，原 secretKey 引用必须保留
        struct SimpleLoc: Codable, Equatable {
            var locationName: String
            var secretKey: String?
            var apiPort: Int
        }
        struct SimpleCfg: Codable, Equatable {
            var profiles: [String: SimpleLoc]
        }
        let cfgURL = r11Dir.appendingPathComponent("vanished-config.json")
        let secURL = r11Dir.appendingPathComponent(".vanished-secrets.json")
        _ = AtomicSecretFileStore.saveSecret("my-router-secret", for: "Home#11223344", in: secURL)
        let store = ProtectedJSONFileStore<SimpleCfg>(fileURL: cfgURL, makeDefault: { SimpleCfg(profiles: [:]) })
        // config.json 当前不存在（模拟运行中被移走），fallbackConfig 保留内存旧 secretKey
        let fallback = SimpleCfg(profiles: [
            "Home": SimpleLoc(locationName: "Home", secretKey: "Home#11223344", apiPort: 9091)
        ])
        let tx = store.commitProfileSecretTransaction(
            secretsURL: secURL,
            fallbackValue: fallback,
            locationName: "Home",
            explicitSecret: nil,
            extractLiveSecretKey: { $0.profiles[$1]?.secretKey },
            applyProfileMutation: { liveCfg, resolvedKey in
                liveCfg.profiles["Home"] = SimpleLoc(locationName: "Home", secretKey: resolvedKey, apiPort: 9091)
            },
            isSecretKeyReferenced: { cfg, k in
                cfg.profiles.values.contains { ($0.secretKey ?? $0.locationName) == k }
            }
        )
        if case .success(let committed) = tx {
            expect(committed.committed.profiles["Home"]?.secretKey == "Home#11223344", "secretKey preserved when config.json vanished and secret was not edited")
        } else {
            expect(false, "commitProfileSecretTransaction should succeed when config.json was moved away")
        }

        // 3. P2-05: 超过 8 MiB 的密钥写入必须被写侧直接拒绝，且不得破坏已有合法密钥文件
        let oversizedVal = String(repeating: "A", count: maxManagedJSONFileBytes + 1024)
        let saveHuge = AtomicSecretFileStore.saveSecret(oversizedVal, for: "Huge", in: secURL)
        if case .failure = saveHuge {
            if case .success(let stillIntact) = AtomicSecretFileStore.loadSecret(for: "Home#11223344", from: secURL) {
                expect(stillIntact == "my-router-secret", "oversized >8MiB write rejected while preserving existing secret intact")
            } else {
                expect(false, "existing secret must remain readable after rejected oversized write")
            }
        } else {
            expect(false, "oversized >8MiB secret write MUST be rejected before writing")
        }

        // 4. P1-01: 事务子进程派生 2 秒驻留孙进程后退出，安装锁因 FD_CLOEXEC 不被子/孙进程继承，必须在子进程退出后立即释放（<0.3s）
        let cloexecLock = r11Dir.appendingPathComponent(".cloexec-install.lock")
        let exitRC = KernelFileLock.runWithExclusiveLock(
            lockPath: cloexecLock.path,
            timeout: 0.5,
            command: "/bin/sh",
            arguments: ["-c", "/bin/sleep 2 </dev/null >/dev/null 2>&1 &"]
        )
        expect(exitRC == 0, "locked parent command with lingering 2s background grandchild exited 0")
        let immediateReacquire = KernelFileLock.runWithExclusiveLock(
            lockPath: cloexecLock.path,
            timeout: 0.1,
            command: "/usr/bin/true",
            arguments: []
        )
        expect(immediateReacquire == 0, "install lock MUST be immediately acquirable even while 2s grandchild is still running (FD_CLOEXEC)")

        // 5. P1-01 & P2-08 真实 CLI `--with-flock` 组长强杀 + 同组后台任务互斥回归 + FD 9 冲突回归（禁止缺失主程序时静默跳过）
        let testBinURL = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent("OpenClashWidget")
        let hasMainBin = FileManager.default.isExecutableFile(atPath: testBinURL.path)
        expect(hasMainBin, "OpenClashWidget CLI binary MUST exist alongside test executable (no silent skip)")
        if hasMainBin {
            let cliLock = r11Dir.appendingPathComponent(".cli-execv.lock")
            let evLog = r11Dir.appendingPathComponent("cli-ev.log")
            let readyFlag = r11Dir.appendingPathComponent("cli-a.ready")
            let bgPidFile = r11Dir.appendingPathComponent("cli-bg.pid")
            let leaderProc = Process()
            leaderProc.executableURL = testBinURL
            leaderProc.arguments = [
                "--with-flock", cliLock.path, "2", "/bin/sh", "-c",
                "echo A_ENTER >> '\(evLog.path)'; (/bin/sleep 1.0; echo A_DONE >> '\(evLog.path)') & echo $! > '\(bgPidFile.path)'; touch '\(readyFlag.path)'; exec /bin/sleep 5"
            ]
            try? leaderProc.run()
            let readyDeadline = Date().addingTimeInterval(2.0)
            while !FileManager.default.fileExists(atPath: readyFlag.path) && Date() < readyDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            expect(FileManager.default.fileExists(atPath: readyFlag.path), "CLI Transaction A started under --with-flock")
            let bgPIDStr = ((try? String(contentsOf: bgPidFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let bgPID = Int32(bgPIDStr) ?? 0
            expect(bgPID > 1, "CLI Transaction A recorded surviving background child PID")
            let killRC = Darwin.kill(leaderProc.processIdentifier, SIGKILL)
            expect(killRC == 0, "SIGKILL on Transaction A leader succeeded")
            leaderProc.waitUntilExit()
            expect(bgPID > 1 && Darwin.kill(bgPID, 0) == 0, "Transaction A background child MUST still be alive when Transaction B contends")

            let txB = SubprocessRunner.run(
                testBinURL.path,
                ["--with-flock", cliLock.path, "4", "/bin/sh", "-c", "echo B_ENTER >> '\(evLog.path)'; echo B_DONE >> '\(evLog.path)'"],
                timeout: 6.0
            )
            let lines = ((try? String(contentsOf: evLog, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
            expect(txB.exitCode == 0 && lines == ["A_ENTER", "A_DONE", "B_ENTER", "B_DONE"],
                   "CLI Transaction B MUST wait for Transaction A's surviving background child before acquiring lock (got: \(lines))")

            // 5b. P1-01 FD 9 冲突回归：父进程预占 FD 3-8 且子事务执行 exec 9>/dev/null 后，锁必须位于高位 FD (>=64) 且仍互斥
            let fd9Lock = r11Dir.appendingPathComponent(".cli-fd9.lock")
            let fd9Ready = r11Dir.appendingPathComponent("fd9.ready")
            let fd9NumFile = r11Dir.appendingPathComponent("fd9.num")
            let fd9Proc = Process()
            fd9Proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            fd9Proc.arguments = [
                "-c",
                "exec 3</dev/null 4</dev/null 5</dev/null 6</dev/null 7</dev/null 8</dev/null; exec '\(testBinURL.path)' --with-flock '\(fd9Lock.path)' 2 /bin/sh -c 'echo $OCW_LOCK_FD > \"\(fd9NumFile.path)\"; exec 9>/dev/null; touch \"\(fd9Ready.path)\"; /bin/sleep 1.2'"
            ]
            try? fd9Proc.run()
            let fd9Deadline = Date().addingTimeInterval(2.0)
            while !FileManager.default.fileExists(atPath: fd9Ready.path) && Date() < fd9Deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            expect(FileManager.default.fileExists(atPath: fd9Ready.path), "FD 9 collision test transaction started")
            let assignedFD = Int(((try? String(contentsOf: fd9NumFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
            expect(assignedFD >= 64, "with-flock MUST relocate lock FD to >= 64 away from shell FD 9 (got: \(assignedFD))")
            let fd9Contend = SubprocessRunner.run(
                testBinURL.path,
                ["--with-flock", fd9Lock.path, "0.15", "/usr/bin/true"],
                timeout: 2.0
            )
            expect(fd9Contend.exitCode == KernelFileLock.lockBusyExitCode,
                   "second transaction MUST be blocked (75) even after first transaction executes exec 9>/dev/null (got: \(fd9Contend.exitCode))")
            _ = Darwin.kill(fd9Proc.processIdentifier, SIGKILL)
            fd9Proc.waitUntilExit()

            // 5c. P1-01 ulimit -Sn 64 下 F_DUPFD 失败必须以专用退出码 76 立即中止事务且绝不执行目标命令
            let lowLimitLock = r11Dir.appendingPathComponent(".cli-ulimit.lock")
            let lowLimitExecuted = r11Dir.appendingPathComponent("ulimit-ran.flag")
            let lowLimitRes = SubprocessRunner.run(
                "/bin/sh",
                ["-c", "ulimit -Sn 64 && '\(testBinURL.path)' --with-flock '\(lowLimitLock.path)' 1 /usr/bin/touch '\(lowLimitExecuted.path)'"],
                timeout: 3.0
            )
            expect(lowLimitRes.exitCode == KernelFileLock.lockFDLimitExitCode
                   && lowLimitRes.stderr.contains("failed to relocate lock FD")
                   && !FileManager.default.fileExists(atPath: lowLimitExecuted.path),
                   "with-flock MUST fail closed with exit 76 without executing command when F_DUPFD(>=64) fails (got rc=\(lowLimitRes.exitCode))")

            // 6. P2-07A/B & P2-08 真实有效 .app 包零 TOCTOU 宿主锁换包正反对照 + marker 0600 权限回归
            func makeValidAppBundle(at url: URL, version: String, markerText: String) {
                let macosDir = url.appendingPathComponent("Contents/MacOS")
                try? FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
                let plist = """
                <?xml version="1.0" encoding="UTF-8"?>
                <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
                <plist version="1.0"><dict>
                <key>CFBundleIdentifier</key><string>io.github.openclashwidget</string>
                <key>CFBundleShortVersionString</key><string>\(version)</string>
                </dict></plist>
                """
                try? Data(plist.utf8).write(to: url.appendingPathComponent("Contents/Info.plist"))
                let binPath = macosDir.appendingPathComponent("OpenClashWidget")
                try? Data("#!/bin/sh\nexit 0\n".utf8).write(to: binPath)
                _ = Darwin.chmod(binPath.path, mode_t(0o755))
                try? Data(markerText.utf8).write(to: url.appendingPathComponent("Contents/marker.txt"))
            }

            let hostLockFile = r11Dir.appendingPathComponent(".host-verify.lock")
            let hostMarkerFile = r11Dir.appendingPathComponent(".host-verify.marker")
            let pipeIn = Pipe()
            let holderProc = Process()
            holderProc.executableURL = testBinURL
            holderProc.arguments = ["--hold-host-flock", hostLockFile.path, "2", hostMarkerFile.path, "\(getpid())"]
            holderProc.standardInput = pipeIn
            try? holderProc.run()
            let holdDeadline = Date().addingTimeInterval(2.0)
            while !FileManager.default.fileExists(atPath: hostMarkerFile.path) && Date() < holdDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            var markerSt = Darwin.stat()
            let markerStatOK = Darwin.lstat(hostMarkerFile.path, &markerSt) == 0
            expect(markerStatOK && (markerSt.st_mode & 0o777) == 0o600,
                   "P2-07B: --hold-host-flock marker file MUST have strict 0600 permissions even under default umask 022")

            let swapStage = r11Dir.appendingPathComponent("StageValid.app")
            let swapDest = r11Dir.appendingPathComponent("DestValid.app")
            makeValidAppBundle(at: swapStage, version: "1.2.7", markerText: "new")
            makeValidAppBundle(at: swapDest, version: "1.2.6", markerText: "old")

            // 6a. 负对照：另一进程持有宿主锁时，外部 --swap-with-host-lock 必须无法取得锁并拒绝交换
            let busySwapRes = SubprocessRunner.run(
                testBinURL.path,
                ["--swap-with-host-lock", swapStage.path, swapDest.path, hostLockFile.path, "0.15"],
                timeout: 3.0
            )
            let afterBusySwap = (try? String(contentsOf: swapDest.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)) ?? ""
            expect(busySwapRes.exitCode == KernelFileLock.lockBusyExitCode && afterBusySwap == "old",
                   "swap-with-host-lock MUST be blocked (75) when another process holds host lock (got: \(busySwapRes.exitCode))")

            // 6b. 正对照 1：通过持锁助手自身的 SWAP 管道原地换包（执行 renamex_np 的进程即为当前持锁者，零 TOCTOU）
            let swapResFile = r11Dir.appendingPathComponent(".swap-cmd.res")
            let swapCmd = Data("SWAP\t\(swapStage.path)\t\(swapDest.path)\t\(swapResFile.path)\n".utf8)
            pipeIn.fileHandleForWriting.write(swapCmd)
            let swapCmdDeadline = Date().addingTimeInterval(2.0)
            while !FileManager.default.fileExists(atPath: swapResFile.path) && Date() < swapCmdDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            let swapCmdOut = ((try? String(contentsOf: swapResFile, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let afterHolderSwap = (try? String(contentsOf: swapDest.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)) ?? ""
            expect(swapCmdOut == "OK" && afterHolderSwap == "new",
                   "positive control 1: in-holder SWAP command MUST succeed while holding host lock (got: \(swapCmdOut), marker=\(afterHolderSwap))")

            // 首装失败清理必须由当前持锁助手执行。真实管道分别验证身份冲突、路径冲突及成功清理。
            let freshDest = r11Dir.appendingPathComponent("OpenClashWidget.app")
            let stageDir = r11Dir.appendingPathComponent(".OpenClashWidget.stage.12345678")
            let freshStage = stageDir.appendingPathComponent("OpenClashWidget.app")
            expect(Darwin.mkdir(stageDir.path, 0o700) == 0, "create private stage directory")
            makeValidAppBundle(at: freshDest, version: "1.2.7", markerText: "fresh")
            var freshStat = Darwin.stat()
            expect(Darwin.lstat(freshDest.path, &freshStat) == 0, "fresh bundle must exist")
            let freshID = "\(freshStat.st_dev):\(freshStat.st_ino)"
            func cleanupResponse(_ identity: String, _ stage: URL) -> String {
                let result = r11Dir.appendingPathComponent(UUID().uuidString)
                let command = "CLEANUP_FRESH:\(identity)\t\(stage.path)\t\(freshDest.path)\t\(result.path)\n"
                pipeIn.fileHandleForWriting.write(Data(command.utf8))
                let deadline = Date().addingTimeInterval(2)
                while !FileManager.default.fileExists(atPath: result.path) && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                return (try? String(contentsOf: result, encoding: .utf8)) ?? ""
            }
            expect(cleanupResponse("0:0", freshStage) == "ERR:首装包身份变化\n", "reject changed inode")
            expect(cleanupResponse(freshID, swapStage) == "ERR:首装清理路径异常\n", "reject unrelated path")
            let heldPath = r11Dir.appendingPathComponent("held-original.lock")
            expect(Darwin.rename(hostLockFile.path, heldPath.path) == 0, "isolate original held lock")
            expect(FileManager.default.createFile(atPath: hostLockFile.path, contents: Data()), "replace visible lock")
            expect(cleanupResponse(freshID, freshStage) == "ERR:宿主锁身份变化\n", "stale holder must not move app")
            expect(Darwin.rename(heldPath.path, hostLockFile.path) == 0, "restore original held lock")
            let retained = try? String(contentsOf: freshDest.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)
            expect(retained == "fresh", "rejected cleanup must leave the installed app untouched")
            expect(cleanupResponse(freshID, freshStage) == "OK\n" && holderProc.isRunning
                   && probePOSIXFilePresence(freshDest.path) == .confirmedMissing
                   && probePOSIXFilePresence(stageDir.path) == .confirmedMissing,
                   "holder must complete cleanup before reporting success")

            // 释放助手锁后，正对照 2：--swap-with-host-lock 自身持锁执行回滚交换（"new" -> "old"）必须成功
            pipeIn.fileHandleForWriting.closeFile()
            holderProc.waitUntilExit()
            let directLockedSwapRes = SubprocessRunner.run(
                testBinURL.path,
                ["--swap-with-host-lock", swapStage.path, swapDest.path, hostLockFile.path, "2"],
                timeout: 3.0
            )
            let afterDirectSwap = (try? String(contentsOf: swapDest.appendingPathComponent("Contents/marker.txt"), encoding: .utf8)) ?? ""
            expect(directLockedSwapRes.exitCode == 0 && afterDirectSwap == "old",
                   "positive control 2: --swap-with-host-lock MUST acquire host lock and swap back cleanly")
        }

        // 7. P3-04 系统时间回拨时纯净度缓存必须立即视为过期
        let futurePurity = IPPurityInfo(
            ip: "1.1.1.1", countryCode: "SG", city: "Singapore", isp: "Test", asn: "AS1",
            ispType: "住宅宽带", riskFlags: [], levelRaw: "clean",
            checkedAt: Date().addingTimeInterval(120), riskVerified: true
        )
        expect(futurePurity.isExpired(referenceDate: Date(), ttl: 900),
               "purity result with future checkedAt (clock rollback) MUST be treated as expired")

        // 8. P1-02 & P2-09 旧表单未编辑密钥时若磁盘同位置配置已变化，原子保存事务必须真实重读磁盘并以 STALE_PROFILE_CONFLICT 拒绝提交
        struct StaleProfileEntry: Codable, Equatable {
            var locationName: String
            var secretKey: String?
            var apiPort: Int
        }
        struct StaleProfileConfig: Codable, Equatable {
            var profiles: [String: StaleProfileEntry]
        }
        let staleCfgURL = r11Dir.appendingPathComponent("stale-conflict-config.json")
        let staleSecURL = r11Dir.appendingPathComponent("stale-conflict-secrets.json")
        let oldFallback = StaleProfileConfig(profiles: ["Office": StaleProfileEntry(locationName: "Office", secretKey: "Office#OLDKEY", apiPort: 9090)])
        let newDisk = StaleProfileConfig(profiles: ["Office": StaleProfileEntry(locationName: "Office", secretKey: "Office#NEWKEY", apiPort: 9091)])
        let staleStore = ProtectedJSONFileStore<StaleProfileConfig>(fileURL: staleCfgURL, makeDefault: { oldFallback })
        expect(staleStore.save(newDisk), "saved updated disk config for Office")
        let conflictTx = staleStore.commitProfileSecretTransaction(
            secretsURL: staleSecURL,
            fallbackValue: oldFallback,
            locationName: "Office",
            explicitSecret: nil,
            validateBeforeMutation: { liveCfg in
                liveCfg.profiles["Office"]?.secretKey == "Office#OLDKEY" ? nil : "STALE_PROFILE_CONFLICT"
            },
            extractLiveSecretKey: { $0.profiles[$1]?.secretKey },
            applyProfileMutation: { liveCfg, resolvedKey in
                liveCfg.profiles["Office"] = StaleProfileEntry(locationName: "Office", secretKey: resolvedKey, apiPort: 9090)
            },
            isSecretKeyReferenced: { cfg, key in
                cfg.profiles.values.contains { ($0.secretKey ?? $0.locationName) == key }
            }
        )
        if case .failure(.writeFailed(let reason)) = conflictTx {
            expect(reason == "STALE_PROFILE_CONFLICT",
                   "stale form conflict MUST fail with exact STALE_PROFILE_CONFLICT after re-reading disk (got: \(reason))")
            if case .loaded(let afterConflict) = staleStore.loadOutcome() {
                expect(afterConflict.profiles["Office"]?.apiPort == 9091,
                       "stale form conflict MUST abort transaction without overwriting disk port 9091")
            } else {
                expect(false, "disk config MUST remain readable after stale form conflict")
            }
        } else {
            expect(false, "stale form conflict MUST fail commitProfileSecretTransaction with STALE_PROFILE_CONFLICT")
        }

        // 历史位置名键与旧内存显式键冲突时，重放错误合并必须被事务拒绝。
        let legacy = StaleProfileConfig(profiles: ["Office": StaleProfileEntry(locationName: "Office", secretKey: nil, apiPort: 9091)])
        expect(staleStore.save(legacy), "seed legacy profile on disk")
        func mergeLegacy(injectStaleKey: Bool) -> Result<(committed: StaleProfileConfig, cleanupWarning: String?), SecretFileError> {
            staleStore.commitProfileSecretTransaction(
                secretsURL: staleSecURL, fallbackValue: oldFallback, locationName: "Office", explicitSecret: nil,
                extractLiveSecretKey: { $0.profiles[$1]?.secretKey },
                applyProfileMutation: { live, resolved in
                    live.profiles["Office"]?.secretKey = injectStaleKey ? oldFallback.profiles["Office"]?.secretKey : resolved
                    live.profiles["Office"]?.apiPort = 9092
                },
                isSecretKeyReferenced: { _, _ in false }
            )
        }
        if case .failure(.writeFailed(let reason)) = mergeLegacy(injectStaleKey: true) {
            expect(reason == "STALE_PROFILE_CONFLICT", "reject stale fallback key with exact cause")
        } else { expect(false, "stale memory must never override a legacy disk key") }
        if case .loaded(let saved) = staleStore.loadOutcome() {
            expect(saved == legacy, "refused merge leaves legacy profile unchanged")
        } else { expect(false, "read back legacy profile after refusal") }
        if case .success(let updated) = mergeLegacy(injectStaleKey: false) {
            expect(updated.committed.profiles["Office"]?.apiPort == 9092
                   && updated.committed.profiles["Office"]?.secretKey == nil, "edit port while preserving nil key")
        } else { expect(false, "valid legacy profile edit must succeed") }

        // 9. P3-05 已引用非空 secretKey 缺失文件或文件存在但条目缺失时均必须返回失败
        let missingSecURL = r11Dir.appendingPathComponent("nonexistent-secrets.json")
        if case .failure = AtomicSecretFileStore.loadSecret(for: "Office#MISSING", from: missingSecURL, requireExisting: true) {
            expect(true, "missing secrets file for explicit secretKey MUST return failure")
        } else {
            expect(false, "missing secrets file for explicit secretKey MUST NOT silently return empty string")
        }
        let existingSecURL = r11Dir.appendingPathComponent("existing-other-secrets.json")
        let seedOtherRes = AtomicSecretFileStore.saveSecret("other-val", for: "Home#OTHER", in: existingSecURL)
        if case .success = seedOtherRes {
            expect(FileManager.default.fileExists(atPath: existingSecURL.path), "existing secrets file created for missing-key test")
        } else {
            expect(false, "creating existing secrets file for missing-key test MUST succeed (got: \(seedOtherRes))")
        }
        if case .failure = AtomicSecretFileStore.loadSecret(for: "Office#MISSING", from: existingSecURL, requireExisting: true) {
            expect(true, "existing secrets file missing referenced key MUST return failure")
        } else {
            expect(false, "existing secrets file missing referenced key MUST NOT silently return empty string")
        }
    }
}
