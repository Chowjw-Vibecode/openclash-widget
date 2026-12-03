import AppKit
import Foundation

struct ReleaseUpdateInfo: Equatable {
    let version: String
    let tagName: String
    let releaseNotes: String
    let htmlURL: URL
    let downloadURL: URL?
}

@MainActor
final class UpdateManager: ObservableObject {
    @Published var isChecking: Bool = false
    @Published var isInstalling: Bool = false
    @Published var availableUpdate: ReleaseUpdateInfo? = nil
    @Published var statusMessage: String? = nil

    private let repoSlug = "Chowjw-Vibecode/openclash-widget"

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.3"
    }

    func checkForUpdates(presentAlertIfManual: Bool = false) async {
        if isChecking || isInstalling { return }
        isChecking = true
        statusMessage = "正在检查 GitHub 最新版本..."
        defer { isChecking = false }

        do {
            // 优先走网页 /releases/latest 302 重定向获取最新 tag，彻底避开共享出口 IP 触发 api.github.com 403 限流
            let latestTag = try await fetchLatestTagViaWebRedirect()
            let remoteVersion = latestTag.hasPrefix("v") ? String(latestTag.dropFirst()) : latestTag
            let htmlURL = URL(string: "https://github.com/\(repoSlug)/releases/tag/\(latestTag)")!

            var arch = "arm64"
            #if arch(x86_64)
            arch = "x86_64"
            #endif
            let defaultZipURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/OpenClashWidget-\(remoteVersion)-macos-\(arch).zip")

            // 尝试顺手拉取更新日志（若 api.github.com 限流 403 则自动忽略，不影响升级）
            let (apiNotes, apiZipURL) = await fetchOptionalReleaseDetails()
            let finalZipURL = apiZipURL ?? defaultZipURL
            let notes = apiNotes.isEmpty ? "可在 GitHub Release 页面查看详细更新日志。" : apiNotes

            if Self.isVersion(remoteVersion, newerThan: currentVersion) {
                let info = ReleaseUpdateInfo(
                    version: remoteVersion,
                    tagName: latestTag,
                    releaseNotes: notes,
                    htmlURL: htmlURL,
                    downloadURL: finalZipURL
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

    /// 通过 github.com/<repo>/releases/latest 的重定向最终 URL 提取最新 tag（免 API 限流）
    private func fetchLatestTagViaWebRedirect() async throws -> String {
        guard let url = URL(string: "https://github.com/\(repoSlug)/releases/latest") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url, timeoutInterval: 10)
        req.httpMethod = "HEAD"
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await URLSession.shared.data(for: req)
        if let finalURL = response.url,
           finalURL.path.contains("/releases/tag/") {
            let tag = finalURL.lastPathComponent
            if !tag.isEmpty && tag != "latest" {
                return tag
            }
        }
        throw NSError(domain: "UpdateManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "未能从 GitHub 解析到最新版本号"])
    }

    /// 可选补充：从 GitHub API 获取 Release 说明与精确资产链接（403 限流时静默返回空）
    private func fetchOptionalReleaseDetails() async -> (notes: String, zipURL: URL?) {
        guard let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/latest") else {
            return ("", nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ("", nil)
            }
            let body = (json["body"] as? String) ?? ""
            var arch = "arm64"
            #if arch(x86_64)
            arch = "x86_64"
            #endif
            var zipURL: URL? = nil
            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       name.hasSuffix(".zip"),
                       name.contains(arch),
                       let dl = asset["browser_download_url"] as? String {
                        zipURL = URL(string: dl)
                        break
                    }
                }
            }
            return (body, zipURL)
        } catch {
            return ("", nil)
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

    func downloadAndInstall(_ info: ReleaseUpdateInfo) async {
        guard let dlURL = info.downloadURL else {
            NSWorkspace.shared.open(info.htmlURL)
            return
        }
        if isInstalling { return }
        isInstalling = true
        statusMessage = "正在下载 v\(info.version)..."

        do {
            let (tempFile, response) = try await URLSession.shared.download(from: dlURL)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                isInstalling = false
                statusMessage = "下载失败，请前往 GitHub 手动下载"
                presentInfoAlert(title: "下载更新失败", message: "未能下载预编译包，请前往 GitHub Release 页面手动下载。")
                return
            }

            let workDir = URL(fileURLWithPath: "/tmp/OpenClashWidgetSelfUpdate", isDirectory: true)
            try? FileManager.default.removeItem(at: workDir)
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            let zipPath = workDir.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tempFile, to: zipPath)

            statusMessage = "正在解压并安装 v\(info.version)..."
            let scriptPath = workDir.appendingPathComponent("apply_update.sh")
            let script = """
            #!/usr/bin/env bash
            set -e
            sleep 1
            UNPACK="\(workDir.path)/unpacked"
            rm -rf "$UNPACK"
            /usr/bin/ditto -x -k "\(zipPath.path)" "$UNPACK"
            APP_SRC="$UNPACK/OpenClashWidget.app"
            if [[ ! -d "$APP_SRC" ]]; then exit 1; fi
            /usr/bin/xattr -cr "$APP_SRC"
            /usr/bin/pkill -x OpenClashWidget 2>/dev/null || true
            sleep 0.5
            rm -rf /Applications/OpenClashWidget.app
            cp -R "$APP_SRC" /Applications/OpenClashWidget.app
            /usr/bin/xattr -cr /Applications/OpenClashWidget.app
            /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/OpenClashWidget.app || true
            /usr/bin/pluginkit -a /Applications/OpenClashWidget.app/Contents/PlugIns/OpenClashWidgetExtension.appex || true
            /usr/bin/pluginkit -e use -i io.github.openclashwidget.widget || true
            /usr/bin/open -n /Applications/OpenClashWidget.app
            rm -rf "\(workDir.path)"
            """
            try script.write(to: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath.path)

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

    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let count = max(pa.count, pb.count)
        for i in 0..<count {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb }
        }
        return false
    }
}
