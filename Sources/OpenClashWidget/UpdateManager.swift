import AppKit
import CryptoKit
import Foundation
import SharedKit

struct ReleaseUpdateInfo: Equatable {
    let version: String
    let tagName: String
    let releaseNotes: String
    let htmlURL: URL
    let downloadURL: URL?
    let expectedSHA256: String?
}

@MainActor
final class UpdateManager: ObservableObject {
    @Published var isChecking: Bool = false
    @Published var isInstalling: Bool = false
    @Published var availableUpdate: ReleaseUpdateInfo? = nil
    @Published var statusMessage: String? = nil

    private let repoSlug = "Chowjw-Vibecode/openclash-widget"
    private let expectedBundleID = "io.github.openclashwidget"
    private let trustedHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.6"
    }

    private func isTrustedGitHubURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return trustedHosts.contains(host)
    }

    func checkForUpdates(presentAlertIfManual: Bool = false) async {
        if isChecking || isInstalling { return }
        isChecking = true
        statusMessage = "正在检查 GitHub 最新版本..."
        defer { isChecking = false }

        do {
            let latestTag = try await fetchLatestTagViaWebRedirect()
            let remoteVersion = latestTag.hasPrefix("v") ? String(latestTag.dropFirst()) : latestTag
            let htmlURL = URL(string: "https://github.com/\(repoSlug)/releases/tag/\(latestTag)")!

            var arch = "arm64"
            #if arch(x86_64)
            arch = "x86_64"
            #endif
            let defaultZipURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/OpenClashWidget-\(remoteVersion)-macos-\(arch).zip")
            let defaultSHAURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/OpenClashWidget-\(remoteVersion)-macos-\(arch).zip.sha256")

            let (apiNotes, apiZipURL, apiDigest) = await fetchOptionalReleaseDetails()
            let finalZipURL: URL?
            if let apiZipURL, isTrustedGitHubURL(apiZipURL) {
                finalZipURL = apiZipURL
            } else {
                finalZipURL = defaultZipURL
            }
            var expectedSHA = apiDigest
            if expectedSHA == nil, let shaURL = defaultSHAURL {
                expectedSHA = await fetchOptionalSHA256(from: shaURL)
            }
            let notes = apiNotes.isEmpty ? "可在 GitHub Release 页面查看详细更新日志。" : apiNotes

            if VersionCompare.isNewer(remoteVersion, than: currentVersion) {
                let info = ReleaseUpdateInfo(
                    version: remoteVersion,
                    tagName: latestTag,
                    releaseNotes: notes,
                    htmlURL: htmlURL,
                    downloadURL: finalZipURL,
                    expectedSHA256: expectedSHA
                )
                self.availableUpdate = info
                self.statusMessage = "发现新版本 v\(remoteVersion)（当前 v\(currentVersion)）"
                if presentAlertIfManual {
                    presentUpdateAlert(info)
                }
            } else {
                self.availableUpdate = nil
                self.statusMessage = "当前已是最新版（v\(currentVersion)）"
                if presentAlertIfManual {
                    presentInfoAlert(
                        title: "已是最新版本",
                        message: "当前运行版本为 v\(currentVersion)，与 GitHub 最新版本（\(latestTag)）一致。"
                    )
                }
            }
        } catch {
            let msg = "检查更新失败：\(error.localizedDescription)"
            self.statusMessage = msg
            if presentAlertIfManual {
                presentInfoAlert(title: "检查更新失败", message: "\(error.localizedDescription)\n\n请确认当前网络可以访问 GitHub，或稍后再试。")
            }
        }
    }

    private func fetchLatestTagViaWebRedirect() async throws -> String {
        guard let url = URL(string: "https://github.com/\(repoSlug)/releases/latest") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "HEAD"
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await URLSession.shared.data(for: req)
        if let finalURL = response.url,
           finalURL.scheme?.lowercased() == "https",
           finalURL.host?.lowercased() == "github.com",
           finalURL.path.hasPrefix("/\(repoSlug)/releases/tag/") {
            let tag = finalURL.lastPathComponent
            if !tag.isEmpty && tag != "latest" {
                return tag
            }
        }
        throw NSError(domain: "UpdateManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "未能从 GitHub 解析到受信任的最新版本号"])
    }

    private func fetchOptionalReleaseDetails() async -> (notes: String, zipURL: URL?, sha256: String?) {
        guard let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest") else {
            return ("", nil, nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ("", nil, nil)
            }
            let body = (json["body"] as? String) ?? ""
            var arch = "arm64"
            #if arch(x86_64)
            arch = "x86_64"
            #endif
            var zipURL: URL? = nil
            var digestHex: String? = nil
            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       name.hasSuffix(".zip"),
                       name.contains(arch),
                       let dl = asset["browser_download_url"] as? String,
                       let parsedURL = URL(string: dl),
                       isTrustedGitHubURL(parsedURL) {
                        zipURL = parsedURL
                        if let rawDigest = asset["digest"] as? String,
                           rawDigest.lowercased().hasPrefix("sha256:") {
                            let hex = String(rawDigest.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if hex.count == 64 { digestHex = hex }
                        }
                        break
                    }
                }
            }
            return (body, zipURL, digestHex)
        } catch {
            return ("", nil, nil)
        }
    }

    private func fetchOptionalSHA256(from url: URL) async -> String? {
        guard isTrustedGitHubURL(url) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }
            let firstToken = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)?.lowercased() ?? ""
            guard firstToken.count == 64, firstToken.allSatisfy({ $0.isHexDigit }) else { return nil }
            return firstToken
        } catch {
            return nil
        }
    }

    private func presentInfoAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好的")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    func presentUpdateAlert(_ info: ReleaseUpdateInfo) {
        let alert = NSAlert()
        alert.messageText = "发现新版本 v\(info.version)"
        let summary = info.releaseNotes
            .split(whereSeparator: \.isNewline)
            .prefix(8)
            .joined(separator: "\n")
        alert.informativeText = "当前版本：v\(currentVersion)\n最新版本：v\(info.version)\n\n\(summary)"
        if info.downloadURL != nil {
            alert.addButton(withTitle: "一键下载并升级")
            alert.addButton(withTitle: "前往 GitHub 查看")
            alert.addButton(withTitle: "稍后")
        } else {
            alert.addButton(withTitle: "前往 GitHub 下载")
            alert.addButton(withTitle: "稍后")
        }

        NSApp.activate(ignoringOtherApps: true)
        let resp = alert.runModal()
        if info.downloadURL != nil {
            if resp == .alertFirstButtonReturn {
                Task { await downloadAndInstall(info) }
            } else if resp == .alertSecondButtonReturn {
                NSWorkspace.shared.open(info.htmlURL)
            }
        } else if resp == .alertFirstButtonReturn {
            NSWorkspace.shared.open(info.htmlURL)
        }
    }

    private static func shellSingleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runSync(_ launchPath: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        p.standardOutput = Pipe()
        p.standardError = Pipe()
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return -1
        }
    }

    func downloadAndInstall(_ info: ReleaseUpdateInfo) async {
        guard let dlURL = info.downloadURL, isTrustedGitHubURL(dlURL) else {
            NSWorkspace.shared.open(info.htmlURL)
            return
        }
        if isInstalling { return }
        isInstalling = true
        statusMessage = "正在下载 v\(info.version)..."

        do {
            let (tempFile, response) = try await URLSession.shared.download(from: dlURL)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let finalURL = http.url,
                  isTrustedGitHubURL(finalURL) else {
                isInstalling = false
                statusMessage = "下载失败或来源不受信任，请前往 GitHub 手动下载"
                presentInfoAlert(title: "下载更新失败", message: "未能从受信任的 GitHub 地址下载预编译包，请前往 Release 页面手动下载。")
                return
            }

            // 1. 若 Release 附带 SHA-256 摘要，强制核验下载包完整性
            let zipData = try Data(contentsOf: tempFile)
            if let expected = info.expectedSHA256 {
                let actual = SHA256.hash(data: zipData).map { String(format: "%02x", $0) }.joined()
                guard actual == expected.lowercased() else {
                    try? FileManager.default.removeItem(at: tempFile)
                    isInstalling = false
                    statusMessage = "安装包 SHA-256 校验失败"
                    presentInfoAlert(title: "安全校验失败", message: "下载的安装包 SHA-256 与 GitHub Release 摘要不一致，已中止安装。")
                    return
                }
            }

            // 2. 在当前用户私有 0700 临时目录中解压并校验，彻底消除 /tmp 全局竞态劫持
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("OpenClashWidgetUpdate-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: workDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )

            let zipPath = workDir.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tempFile, to: zipPath)

            statusMessage = "正在解压并校验 v\(info.version)..."
            let unpackDir = workDir.appendingPathComponent("unpacked", isDirectory: true)
            let dittoStatus = Self.runSync("/usr/bin/ditto", ["-x", "-k", zipPath.path, unpackDir.path])
            let appSrc = unpackDir.appendingPathComponent("OpenClashWidget.app", isDirectory: true)
            guard dittoStatus == 0, FileManager.default.fileExists(atPath: appSrc.path) else {
                try? FileManager.default.removeItem(at: workDir)
                throw NSError(domain: "UpdateManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "解压安装包失败"])
            }

            // 3. 校验 Bundle ID 与代码签名完整性
            let plistURL = appSrc.appendingPathComponent("Contents/Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                  (plist["CFBundleIdentifier"] as? String) == expectedBundleID else {
                try? FileManager.default.removeItem(at: workDir)
                throw NSError(domain: "UpdateManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "安装包 Bundle Identifier 校验不通过"])
            }
            let signStatus = Self.runSync("/usr/bin/codesign", ["--verify", "--deep", "--strict", appSrc.path])
            guard signStatus == 0 else {
                try? FileManager.default.removeItem(at: workDir)
                throw NSError(domain: "UpdateManager", code: -4, userInfo: [NSLocalizedDescriptionKey: "安装包代码签名完整性校验失败"])
            }

            // 4. 所有校验通过后，由私有目录脚本完成原子替换与小组件重注册
            let scriptPath = workDir.appendingPathComponent("apply_update.sh")
            let qWorkDir = Self.shellSingleQuote(workDir.path)
            let qAppSrc = Self.shellSingleQuote(appSrc.path)
            let script = """
            #!/usr/bin/env bash
            set -e
            sleep 0.6
            /usr/bin/pkill -x OpenClashWidget 2>/dev/null || true
            /usr/bin/pluginkit -r /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex 2>/dev/null || true
            sleep 0.4
            rm -rf /Applications/OpenClashWidget.app
            cp -R \(qAppSrc) /Applications/OpenClashWidget.app
            /usr/bin/xattr -cr /Applications/OpenClashWidget.app
            /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/OpenClashWidget.app || true
            /usr/bin/pluginkit -a /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex || true
            /usr/bin/pluginkit -e use -i io.github.openclashwidget.widget || true
            /usr/bin/open -n /Applications/OpenClashWidget.app
            rm -rf \(qWorkDir)
            """
            try script.write(to: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath.path)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [scriptPath.path]
            try proc.run()

            statusMessage = "升级完成，正在重启..."
            try? await Task.sleep(nanoseconds: 400_000_000)
            NSApp.terminate(nil)
        } catch {
            isInstalling = false
            statusMessage = "升级失败：\(error.localizedDescription)"
            presentInfoAlert(title: "升级失败", message: error.localizedDescription)
        }
    }
}
