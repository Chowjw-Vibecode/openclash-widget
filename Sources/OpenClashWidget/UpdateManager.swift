import AppKit
import CryptoKit
import Foundation
import SharedKit

struct ReleaseUpdateInfo: Equatable {
    let version: String
    let tagName: String
    let assetName: String
    let releaseNotes: String
    let htmlURL: URL
    let downloadURL: URL?
    let expectedSHA256: String?
    let expectedSignature: String?
}

@MainActor
final class UpdateManager: ObservableObject {
    @Published var isChecking: Bool = false
    @Published var isInstalling: Bool = false
    @Published var availableUpdate: ReleaseUpdateInfo? = nil
    @Published var statusMessage: String? = nil

    private let repoSlug = "Chowjw-Vibecode/openclash-widget"
    private let expectedBundleID = "io.github.openclashwidget"
    private let expectedExtBundleID = "io.github.openclashwidget.widget"
    private let trustedHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.2.7"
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
            let expectedAssetName = "OpenClashWidget-\(remoteVersion)-macos-\(arch).zip"
            let defaultZipURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/\(expectedAssetName)")
            let defaultSHAURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/\(expectedAssetName).sha256")
            let defaultSigURL = URL(string: "https://github.com/\(repoSlug)/releases/download/\(latestTag)/\(expectedAssetName).sig")

            // 按精确 tag 和完整资产名查询 Release 详情，避免跨发布 TOCTOU 与错误资产匹配
            let (apiNotes, apiZipURL, apiDigest) = await fetchOptionalReleaseDetails(
                forTag: latestTag,
                exactAssetName: expectedAssetName
            )
            let finalZipURL: URL?
            if let apiZipURL, isTrustedGitHubURL(apiZipURL) {
                finalZipURL = apiZipURL
            } else {
                finalZipURL = defaultZipURL
            }

            var expectedSHA = apiDigest
            if expectedSHA == nil, let shaURL = defaultSHAURL {
                expectedSHA = await fetchHexAsset(from: shaURL, expectedLength: 64)
            }
            let expectedSig: String? = if let sigURL = defaultSigURL {
                await fetchHexAsset(from: sigURL, expectedLength: 128)
            } else {
                nil
            }

            let notes = apiNotes.isEmpty ? "可在 GitHub Release 页面查看详细更新日志。" : apiNotes

            guard VersionCompare.isValid(remoteVersion) else {
                throw NSError(
                    domain: "UpdateManager",
                    code: -10,
                    userInfo: [NSLocalizedDescriptionKey: "远端版本号格式无效（\(latestTag)），已拒绝升级比较"]
                )
            }

            if VersionCompare.isNewer(remoteVersion, than: currentVersion) {
                let info = ReleaseUpdateInfo(
                    version: remoteVersion,
                    tagName: latestTag,
                    assetName: expectedAssetName,
                    releaseNotes: notes,
                    htmlURL: htmlURL,
                    downloadURL: finalZipURL,
                    expectedSHA256: expectedSHA,
                    expectedSignature: expectedSig
                )
                self.availableUpdate = info
                self.statusMessage = "发现新版本 v\(remoteVersion)（当前 v\(currentVersion)）"
                if presentAlertIfManual {
                    presentUpdateAlert(info)
                }
            } else if VersionCompare.isNewer(currentVersion, than: remoteVersion) {
                self.availableUpdate = nil
                self.statusMessage = "当前版本（v\(currentVersion)）领先于已发布版本（\(latestTag)）"
                if presentAlertIfManual {
                    presentInfoAlert(
                        title: "当前版本领先",
                        message: "当前运行版本为 v\(currentVersion)，高于 GitHub 已发布版本（\(latestTag)）。"
                    )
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

        let delegate = BoundedDataTaskDelegate(maxBytes: 64 * 1024, allowRedirects: true)
        let (_, response) = try await delegate.run(request: req, configuration: .ephemeral)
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

    private func fetchOptionalReleaseDetails(
        forTag tag: String,
        exactAssetName: String
    ) async -> (notes: String, zipURL: URL?, sha256: String?) {
        guard let encodedTag = tag.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.github.com/repos/\(repoSlug)/releases/tags/\(encodedTag)") else {
            return ("", nil, nil)
        }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let delegate = BoundedDataTaskDelegate(maxBytes: 1024 * 1024, allowRedirects: true)
            let (data, response) = try await delegate.run(request: req, configuration: .ephemeral)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ("", nil, nil)
            }
            let body = (json["body"] as? String) ?? ""
            var zipURL: URL? = nil
            var digestHex: String? = nil
            if let assets = json["assets"] as? [[String: Any]] {
                for asset in assets {
                    if let name = asset["name"] as? String,
                       name == exactAssetName,
                       let dl = asset["browser_download_url"] as? String,
                       let parsedURL = URL(string: dl),
                       isTrustedGitHubURL(parsedURL) {
                        zipURL = parsedURL
                        if let rawDigest = asset["digest"] as? String,
                           rawDigest.lowercased().hasPrefix("sha256:") {
                            let hex = String(rawDigest.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            if hex.count == 64 && hex.allSatisfy(\.isHexDigit) { digestHex = hex }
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

    private func fetchHexAsset(from url: URL, expectedLength: Int) async -> String? {
        guard isTrustedGitHubURL(url) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.setValue("OpenClashWidget/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        do {
            let delegate = BoundedDataTaskDelegate(maxBytes: 4 * 1024, allowRedirects: true)
            let (data, resp) = try await delegate.run(request: req, configuration: .ephemeral)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }
            let firstToken = text.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)?.lowercased() ?? ""
            guard firstToken.count == expectedLength, firstToken.allSatisfy({ $0.isHexDigit }) else { return nil }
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
        let canAutoInstall = (info.downloadURL != nil && info.expectedSHA256 != nil && info.expectedSignature != nil)
        if canAutoInstall {
            alert.addButton(withTitle: "一键下载并升级")
            alert.addButton(withTitle: "前往 GitHub 查看")
            alert.addButton(withTitle: "稍后")
        } else {
            alert.addButton(withTitle: "前往 GitHub 下载")
            alert.addButton(withTitle: "稍后")
        }

        NSApp.activate(ignoringOtherApps: true)
        let resp = alert.runModal()
        if canAutoInstall {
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

    func downloadAndInstall(_ info: ReleaseUpdateInfo) async {
        guard !isInstalling else { return }
        let currentBundlePath = URL(fileURLWithPath: Bundle.main.bundlePath).resolvingSymlinksInPath().path
        guard currentBundlePath == "/Applications/OpenClashWidget.app" else {
            let msg = "当前运行实例位于 \(currentBundlePath)，并非 /Applications/OpenClashWidget.app，已拒绝跨实例自更新。"
            statusMessage = msg
            presentInfoAlert(title: "无法执行自更新", message: msg)
            return
        }
        do {
            try AtomicBundleSwapper.verifyBundleStructure(
                at: "/Applications/OpenClashWidget.app",
                expectedBundleID: expectedBundleID
            )
        } catch {
            let msg = "正式安装目录 /Applications/OpenClashWidget.app 身份校验未通过：\(error.localizedDescription)"
            statusMessage = msg
            presentInfoAlert(title: "无法执行自更新", message: msg)
            return
        }
        // 退出旧宿主前先核验 .ready.json 路径非目录且父目录可写
        let readyURL = SharedPaths.appSupportDirectory.appendingPathComponent(".ready.json")
        var isReadyDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: readyURL.path, isDirectory: &isReadyDir), isReadyDir.boolValue {
            let msg = "就绪标记路径 \(readyURL.path) 被目录占据，已中止自更新（当前应用保持运行）。"
            statusMessage = msg
            presentInfoAlert(title: "无法执行自更新", message: msg)
            return
        }
        let probeFile = SharedPaths.appSupportDirectory.appendingPathComponent(".ready-write-probe-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: SharedPaths.appSupportDirectory, withIntermediateDirectories: true)
            try Data().write(to: probeFile)
            try? FileManager.default.removeItem(at: probeFile)
        } catch {
            let msg = "应用支持目录不可写，无法完成升级就绪核验：\(error.localizedDescription)"
            statusMessage = msg
            presentInfoAlert(title: "无法执行自更新", message: msg)
            return
        }

        guard let dlURL = info.downloadURL, isTrustedGitHubURL(dlURL) else {
            NSWorkspace.shared.open(info.htmlURL)
            return
        }
        // 强制要求同时具备可信 SHA-256 摘要与固定发布公钥（Ed25519）签名，防同渠道篡改
        guard let expectedSHA = info.expectedSHA256?.lowercased(),
              expectedSHA.count == 64,
              expectedSHA.allSatisfy(\.isHexDigit),
              let expectedSig = info.expectedSignature?.lowercased(),
              expectedSig.count == 128,
              expectedSig.allSatisfy(\.isHexDigit) else {
            statusMessage = "缺少完整 SHA-256 或发布者 Ed25519 签名，请手动下载"
            presentInfoAlert(
                title: "无法自动校验发布者签名",
                message: "未获取到 v\(info.version) 的完整 SHA-256 摘要或 Ed25519 发布者签名，为保障安全已停止自动升级。请前往 GitHub Release 页面手动核对下载。"
            )
            NSWorkspace.shared.open(info.htmlURL)
            return
        }

        guard ReleaseSignatureVerifier.verify(
            signatureHex: expectedSig,
            assetName: info.assetName,
            sha256Hex: expectedSHA
        ) else {
            statusMessage = "发布者 Ed25519 签名验证失败"
            presentInfoAlert(
                title: "安全校验失败",
                message: "v\(info.version) 的发布者 Ed25519 签名未通过固定公钥验签，已中止升级。"
            )
            return
        }

        if isInstalling { return }
        isInstalling = true
        statusMessage = "正在下载 v\(info.version)..."

        var workDir: URL? = nil
        var stageDir: URL? = nil

        do {
            let maxUpdateZipBytes: Int64 = 100 * 1024 * 1024
            let dlDelegate = BoundedUpdateDownloadDelegate(maxBytes: maxUpdateZipBytes)
            let (tempFile, response) = try await dlDelegate.download(from: dlURL)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let finalURL = http.url,
                  isTrustedGitHubURL(finalURL) else {
                try? FileManager.default.removeItem(at: tempFile)
                isInstalling = false
                statusMessage = "下载失败或来源不受信任，请前往 GitHub 手动下载"
                presentInfoAlert(title: "下载更新失败", message: "未能从受信任的 GitHub 地址下载预编译包，请前往 Release 页面手动下载。")
                return
            }

            // 1. 流式分块计算 SHA-256 并复核文件体积上限，禁止将整个安装包一次性读入内存
            let actual = try Self.streamingSHA256Hex(fileURL: tempFile, maxBytes: maxUpdateZipBytes)
            guard actual == expectedSHA else {
                try? FileManager.default.removeItem(at: tempFile)
                isInstalling = false
                statusMessage = "安装包 SHA-256 校验失败"
                presentInfoAlert(title: "安全校验失败", message: "下载的安装包 SHA-256 与已签名摘要不一致，已中止安装。")
                return
            }

            // 2. 在当前用户私有 0700 临时目录中后台解压并校验
            let createdWorkDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("OpenClashWidgetUpdate-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: createdWorkDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            workDir = createdWorkDir

            let zipPath = createdWorkDir.appendingPathComponent("update.zip")
            try FileManager.default.moveItem(at: tempFile, to: zipPath)

            statusMessage = "正在解压并校验 v\(info.version)..."
            let unpackDir = createdWorkDir.appendingPathComponent("unpacked", isDirectory: true)
            let dittoRes = await SubprocessRunner.runAsync("/usr/bin/ditto", ["-x", "-k", zipPath.path, unpackDir.path], timeout: 30.0)
            let appSrc = unpackDir.appendingPathComponent("OpenClashWidget.app", isDirectory: true)
            guard !dittoRes.timedOut, dittoRes.exitCode == 0, FileManager.default.fileExists(atPath: appSrc.path) else {
                throw NSError(domain: "UpdateManager", code: -2, userInfo: [NSLocalizedDescriptionKey: "解压安装包失败或超时"])
            }

            // 3. 校验主程序 Bundle ID、版本号、扩展 ID 与代码签名完整性
            let plistURL = appSrc.appendingPathComponent("Contents/Info.plist")
            let extPlistURL = appSrc.appendingPathComponent("Contents/PlugIns/OpenClashWidgetExtension.appex/Contents/Info.plist")
            guard let plistData = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
                  (plist["CFBundleIdentifier"] as? String) == expectedBundleID,
                  (plist["CFBundleShortVersionString"] as? String) == info.version,
                  let extData = try? Data(contentsOf: extPlistURL),
                  let extPlist = try? PropertyListSerialization.propertyList(from: extData, format: nil) as? [String: Any],
                  (extPlist["CFBundleIdentifier"] as? String) == expectedExtBundleID else {
                throw NSError(domain: "UpdateManager", code: -3, userInfo: [NSLocalizedDescriptionKey: "安装包标识、扩展标识或版本号与目标版本 v\(info.version) 不匹配"])
            }
            let signRes = await SubprocessRunner.runAsync("/usr/bin/codesign", ["--verify", "--deep", "--strict", appSrc.path], timeout: 15.0)
            guard !signRes.timedOut, signRes.exitCode == 0 else {
                throw NSError(domain: "UpdateManager", code: -4, userInfo: [NSLocalizedDescriptionKey: "安装包代码签名完整性校验失败"])
            }

            // 4. 在宿主退出前先在 /Applications 同卷创建全新唯一暂存父目录（严禁预删未知路径）并完成验签
            statusMessage = "正在暂存到 /Applications..."
            let createdStageParent = URL(fileURLWithPath: "/Applications/.OpenClashWidget.stage-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(
                at: createdStageParent,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            stageDir = createdStageParent
            let createdStageDir = createdStageParent.appendingPathComponent("OpenClashWidget.app", isDirectory: true)
            try FileManager.default.copyItem(at: appSrc, to: createdStageDir)

            let xattrRes = await SubprocessRunner.runAsync("/usr/bin/xattr", ["-cr", createdStageDir.path], timeout: 15.0)
            guard !xattrRes.timedOut, xattrRes.exitCode == 0 else {
                throw NSError(domain: "UpdateManager", code: -5, userInfo: [NSLocalizedDescriptionKey: "清除暂存包隔离属性失败"])
            }
            let stageSignRes = await SubprocessRunner.runAsync("/usr/bin/codesign", ["--verify", "--deep", "--strict", createdStageDir.path], timeout: 15.0)
            guard !stageSignRes.timedOut, stageSignRes.exitCode == 0 else {
                throw NSError(domain: "UpdateManager", code: -6, userInfo: [NSLocalizedDescriptionKey: "暂存包签名核验失败"])
            }

            // 5. 在两份应用包之外保存一份独立的新版交换助手二进制（避免回滚时旧版没有 --atomic-swap 入口）
            let swapHelperURL = createdWorkDir.appendingPathComponent("swap-helper")
            let stagedBinaryURL = createdStageDir.appendingPathComponent("Contents/MacOS/OpenClashWidget")
            try FileManager.default.copyItem(at: stagedBinaryURL, to: swapHelperURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: swapHelperURL.path)

            // 6. 暂存验证全部通过后，交由独立脚本执行单系统调用 RENAME_SWAP 原子交换；
            //    通过 .ready.json 核验新进程 PID、包路径与目标版本并确认存活后，才删除旧版备份
            let scriptPath = createdWorkDir.appendingPathComponent("apply_update.sh")
            let handoffFile = createdWorkDir.appendingPathComponent("lock.ready")
            let qWorkDir = Self.shellSingleQuote(createdWorkDir.path)
            let qStageParent = Self.shellSingleQuote(createdStageParent.path)
            let qStage = Self.shellSingleQuote(createdStageDir.path)
            let qSwapHelper = Self.shellSingleQuote(swapHelperURL.path)
            let qExpectedVersion = Self.shellSingleQuote(info.version)
            let launchNonce = "update-\(UUID().uuidString)"
            let qNonce = Self.shellSingleQuote(launchNonce)
            let qHandoff = Self.shellSingleQuote(handoffFile.path)
            let oldPID = ProcessInfo.processInfo.processIdentifier
            let script = """
            #!/usr/bin/env bash
            set -euo pipefail
            DEST="/Applications/OpenClashWidget.app"
            STAGE_PARENT=\(qStageParent)
            STAGE=\(qStage)
            WORK=\(qWorkDir)
            SWAP_HELPER=\(qSwapHelper)
            EXPECTED_VER=\(qExpectedVersion)
            LAUNCH_NONCE=\(qNonce)
            HANDOFF_FILE=\(qHandoff)
            OLD_PID=\(oldPID)
            READY_FILE="${HOME}/Library/Application Support/OpenClashWidget/.ready.json"
            HOST_INSTANCE_LOCK="${HOME}/Library/Application Support/OpenClashWidget/.host-instance.lock"
            HOST_LOCK_HOLDER_PID=""
            LOG="${HOME}/Library/Logs/OpenClashWidget-update.log"

            release_host_instance_lock() {
                { exec 9>&-; } 2>/dev/null || true
                if [[ -n "${HOST_LOCK_HOLDER_PID}" ]]; then
                    for _ in 1 2 3 4 5; do
                        if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then break; fi
                        sleep 0.05
                    done
                    if kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                        kill -TERM "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
                        sleep 0.05
                        kill -KILL "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
                    fi
                    wait "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
                    HOST_LOCK_HOLDER_PID=""
                fi
            }
            trap 'release_host_instance_lock' EXIT

            hold_host_instance_lock() {
                local target_exec="$1"
                if [[ -n "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                    if stop_exact_exec_instances "${target_exec}"; then
                        return 0
                    fi
                    release_host_instance_lock
                    return 1
                fi
                local marker="${WORK}/.host-lock-held.$$"
                local lock_pipe="${WORK}/.host-lock-pipe.$$"
                rm -f "${marker}" "${lock_pipe}" 2>/dev/null || true
                mkfifo -m 0600 "${lock_pipe}" || return 1
                mkdir -p "$(dirname "${HOST_INSTANCE_LOCK}")"
                if [[ ! -e "${HOST_INSTANCE_LOCK}" && ! -L "${HOST_INSTANCE_LOCK}" ]]; then
                    (umask 077 && : > "${HOST_INSTANCE_LOCK}") 2>/dev/null || true
                fi
                # 原生 --hold-host-flock 启动即关闭继承的 OCW_LOCK_FD，按宿主一致的 O_RDWR 契约持锁并通过 kqueue 同时监听管道 EOF 与父进程 PID 退出（含 SIGKILL 自动释放）
                "${SWAP_HELPER}" --hold-host-flock "${HOST_INSTANCE_LOCK}" 2 "${marker}" "$$" < "${lock_pipe}" >/dev/null 2>&1 &
                HOST_LOCK_HOLDER_PID="$!"
                exec 9>"${lock_pipe}"
                rm -f "${lock_pipe}" 2>/dev/null || true
                for _ in {1..25}; do
                    if [[ -s "${marker}" ]]; then
                        local marker_line
                        marker_line="$(tr -d '\r\n' < "${marker}" 2>/dev/null || true)"
                        rm -f "${marker}" 2>/dev/null || true
                        local marker_pid="${marker_line%%:*}"
                        local marker_tok="${marker_line#*:}"
                        if [[ -n "${marker_tok}" && "${marker_tok}" != "${marker_line}" && "${marker_pid}" == "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null && stop_exact_exec_instances "${target_exec}" && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                            HOST_LOCK_TOKEN="${marker_tok}"
                            return 0
                        fi
                        release_host_instance_lock
                        return 1
                    fi
                    if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                        break
                    fi
                    sleep 0.1
                done
                rm -f "${marker}" 2>/dev/null || true
                release_host_instance_lock
                return 1
            }

            perform_locked_swap() {
                local stage_arg="$1"
                local dest_arg="$2"
                if [[ -z "${HOST_LOCK_HOLDER_PID}" ]] || ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                    return 1
                fi
                local res_file="${WORK}/.swap-res.$$.${RANDOM}"
                rm -f "${res_file}" 2>/dev/null || true
                if ! printf 'SWAP\\t%s\\t%s\\t%s\\n' "${stage_arg}" "${dest_arg}" "${res_file}" >&9 2>/dev/null; then
                    rm -f "${res_file}" 2>/dev/null || true
                    return 1
                fi
                for _ in {1..100}; do
                    if [[ -s "${res_file}" ]]; then
                        local status_line
                        status_line="$(head -n 1 "${res_file}" 2>/dev/null || true)"
                        rm -f "${res_file}" 2>/dev/null || true
                        [[ "${status_line}" == "OK" ]] && return 0
                        log_msg "locked atomic swap failed: ${status_line}"
                        return 1
                    fi
                    if ! kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                        break
                    fi
                    sleep 0.05
                done
                if [[ -n "${HOST_LOCK_HOLDER_PID}" ]] && kill -0 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null; then
                    kill -9 "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
                    wait "${HOST_LOCK_HOLDER_PID}" 2>/dev/null || true
                fi
                release_host_instance_lock
                rm -f "${res_file}" 2>/dev/null || true
                return 1
            }

            log_msg() {
                { mkdir -p "$(dirname "${LOG}")" && printf '%s %s\\n' "$(date -u +%FT%TZ)" "$*" >> "${LOG}"; } 2>/dev/null || true
            }

            list_exact_exec_pids() {
                local target_exec="$1"
                /bin/ps -axo pid=,comm= 2>/dev/null | awk -v target="${target_exec}" '{
                    pid = $1
                    sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
                    if ($0 == target) print pid
                }'
            }

            is_pid_running_exact_exec() {
                local pid="$1"
                local target_exec="$2"
                [[ "${pid}" =~ ^[0-9]+$ ]] || return 1
                local cur_comm
                cur_comm="$(/bin/ps -p "${pid}" -o comm= 2>/dev/null | sed 's/^[[:space:]]*//')"
                [[ "${cur_comm}" == "${target_exec}" ]]
            }

            stop_exact_exec_instances() {
                local target_exec="$1"
                local pids pid
                for _ in 1 2 3; do
                    pids="$(list_exact_exec_pids "${target_exec}")"
                    local has_target=false
                    for pid in ${pids}; do
                        if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                            has_target=true
                            kill -TERM "${pid}" 2>/dev/null || true
                        fi
                    done
                    if [[ "${has_target}" != true ]]; then
                        return 0
                    fi
                    for _ in {1..10}; do
                        pids="$(list_exact_exec_pids "${target_exec}")"
                        local alive=false
                        for pid in ${pids}; do
                            if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                                alive=true
                            fi
                        done
                        if [[ "${alive}" != true ]]; then
                            return 0
                        fi
                        sleep 0.15
                    done
                    pids="$(list_exact_exec_pids "${target_exec}")"
                    for pid in ${pids}; do
                        if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                            kill -KILL "${pid}" 2>/dev/null || true
                        fi
                    done
                    sleep 0.1
                done
                pids="$(list_exact_exec_pids "${target_exec}")"
                for pid in ${pids}; do
                    if [[ "${pid}" != "$$" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                        return 1
                    fi
                done
                return 0
            }

            stop_launched_instance() {
                local target_exec="${DEST}/Contents/MacOS/OpenClashWidget"
                local pids=""
                local by_arg
                by_arg="$(/usr/bin/pgrep -f -- "--launch-nonce ${LAUNCH_NONCE}" 2>/dev/null || true)"
                if [[ -n "${by_arg}" ]]; then pids="${by_arg}"; fi
                if [[ -f "${READY_FILE}" ]]; then
                    local r_nonce r_pid
                    r_nonce="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
                    r_pid="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
                    if [[ "${r_nonce}" == "${LAUNCH_NONCE}" && -n "${r_pid}" ]]; then
                        pids="${pids} ${r_pid}"
                    fi
                fi
                for pid in ${pids}; do
                    if [[ "${pid}" =~ ^[0-9]+$ && "${pid}" != "$$" && "${pid}" != "${OLD_PID}" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                        kill -TERM "${pid}" 2>/dev/null || true
                    fi
                done
                for _ in {1..15}; do
                    local alive=false
                    for pid in ${pids}; do
                        if [[ "${pid}" != "$$" && "${pid}" != "${OLD_PID}" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                            alive=true
                        fi
                    done
                    if [[ "${alive}" != true ]]; then return 0; fi
                    sleep 0.2
                done
                for pid in ${pids}; do
                    if [[ "${pid}" != "$$" && "${pid}" != "${OLD_PID}" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                        kill -KILL "${pid}" 2>/dev/null || true
                    fi
                done
                for _ in {1..10}; do
                    local alive=false
                    for pid in ${pids}; do
                        if [[ "${pid}" != "$$" && "${pid}" != "${OLD_PID}" ]] && is_pid_running_exact_exec "${pid}" "${target_exec}"; then
                            alive=true
                        fi
                    done
                    if [[ "${alive}" != true ]]; then return 0; fi
                    sleep 0.1
                done
                return 1
            }

            register_widget_extension() {
                local ext_path="${DEST}/Contents/PlugIns/OpenClashWidgetExtension.appex"
                /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "${DEST}" >/dev/null 2>&1 || true
                /usr/bin/pluginkit -a "${ext_path}" >/dev/null 2>&1 || return 1
                /usr/bin/pluginkit -e use -i io.github.openclashwidget.widget >/dev/null 2>&1 || return 1
                /usr/bin/pluginkit -m -v -i io.github.openclashwidget.widget 2>/dev/null | awk -F'\t' 'NF>=4 {print $4}' | grep -Fxq "${ext_path}"
            }

            restore_old_service() {
                local target_exec="${DEST}/Contents/MacOS/OpenClashWidget"
                local ext_ok=true
                if ! register_widget_extension; then
                    ext_ok=false
                    log_msg "warning: widget extension re-registration verification failed during restore"
                fi
                local old_proto old_ver restore_nonce pre_pids
                old_proto="$(/usr/libexec/PlistBuddy -c "Print :OCWInstallProtocolVersion" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
                old_ver="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
                restore_nonce="restore-$$-$(date +%s)"
                pre_pids=" $(list_exact_exec_pids "${target_exec}" | tr '\n' ' ') "
                rm -f "${READY_FILE}" 2>/dev/null || true
                release_host_instance_lock

                if ! /usr/bin/open -n "${DEST}" --args --launch-nonce "${restore_nonce}"; then
                    log_msg "failed to relaunch previous app at ${DEST}"
                    return 1
                fi
                local host_ok=false
                for _ in {1..16}; do
                    if [[ "${old_proto}" == "1" && -f "${READY_FILE}" ]]; then
                        local r_pid r_ver r_path r_nonce
                        r_pid="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        r_ver="$(/usr/bin/plutil -extract version raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        r_path="$(/usr/bin/plutil -extract bundlePath raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        r_nonce="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        if [[ -n "${r_pid}" && "${r_ver}" == "${old_ver}" && "${r_path}" == "${DEST}" && "${r_nonce}" == "${restore_nonce}" ]] && is_pid_running_exact_exec "${r_pid}" "${target_exec}"; then
                            sleep 0.5
                            if is_pid_running_exact_exec "${r_pid}" "${target_exec}"; then host_ok=true; break; fi
                        fi
                    elif [[ "${old_proto}" != "1" ]]; then
                        local cur_pids
                        cur_pids="$(list_exact_exec_pids "${target_exec}")"
                        for p in ${cur_pids}; do
                            if [[ "${pre_pids}" != *" ${p} "* ]] && is_pid_running_exact_exec "${p}" "${target_exec}"; then
                                sleep 0.5
                                if is_pid_running_exact_exec "${p}" "${target_exec}"; then host_ok=true; break 2; fi
                            fi
                        done
                    fi
                    sleep 0.5
                done
                if [[ "${host_ok}" != true ]]; then
                    log_msg "previous app at ${DEST} did not pass relaunch identity verification"
                    return 1
                fi
                if [[ "${ext_ok}" != true ]]; then
                    log_msg "partial restore: previous host v${old_ver} running, but widget extension registration failed"
                    return 2
                fi
                return 0
            }

            # 在持锁状态下再次校验目标路径类型、CFBundleIdentifier 与当前磁盘版本号（防止多实例并发更新覆盖已升好的更高或相同版本）
            if [[ -L "${DEST}" || ! -d "${DEST}" || -L "${DEST}/Contents" || -L "${DEST}/Contents/Info.plist" || ! -f "${DEST}/Contents/Info.plist" ]]; then
                log_msg "aborting update: ${DEST} is not a valid real app bundle directory"
                rm -rf "${STAGE_PARENT}" "${WORK}"
                exit 1
            fi
            EXIST_BID="$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
            if [[ "${EXIST_BID}" != "io.github.openclashwidget" ]]; then
                log_msg "aborting update: unexpected CFBundleIdentifier '${EXIST_BID}' at ${DEST}"
                rm -rf "${STAGE_PARENT}" "${WORK}"
                exit 1
            fi
            CURRENT_DISK_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
            if [[ -z "${CURRENT_DISK_VER}" ]]; then
                log_msg "aborting update: empty or unreadable CFBundleShortVersionString from ${DEST}"
                rm -rf "${STAGE_PARENT}" "${WORK}"
                exit 79
            fi
            VALID_DISK_RC=0
            "${SWAP_HELPER}" --is-valid-version "${CURRENT_DISK_VER}" || VALID_DISK_RC=$?
            if [[ "${VALID_DISK_RC}" -ne 0 ]]; then
                rm -rf "${STAGE_PARENT}" "${WORK}"
                if [[ "${VALID_DISK_RC}" -eq 1 ]]; then
                    log_msg "aborting update: invalid CFBundleShortVersionString '${CURRENT_DISK_VER}' from ${DEST}"
                    exit 79
                fi
                log_msg "aborting update: helper failed validating disk version (rc=${VALID_DISK_RC})"
                exit 81
            fi
            VALID_TARGET_RC=0
            "${SWAP_HELPER}" --is-valid-version "${EXPECTED_VER}" || VALID_TARGET_RC=$?
            if [[ "${VALID_TARGET_RC}" -ne 0 ]]; then
                rm -rf "${STAGE_PARENT}" "${WORK}"
                if [[ "${VALID_TARGET_RC}" -eq 1 ]]; then
                    log_msg "aborting update: invalid target CFBundleShortVersionString '${EXPECTED_VER}'"
                    exit 80
                fi
                log_msg "aborting update: helper failed validating target version (rc=${VALID_TARGET_RC})"
                exit 81
            fi
            CMP_RC=0
            "${SWAP_HELPER}" --is-newer-version "${EXPECTED_VER}" "${CURRENT_DISK_VER}" || CMP_RC=$?
            if [[ "${CMP_RC}" -ne 0 ]]; then
                rm -rf "${STAGE_PARENT}" "${WORK}"
                if [[ "${CMP_RC}" -eq 1 ]]; then
                    log_msg "aborting update: ${DEST} version '${CURRENT_DISK_VER}' is already >= target v${EXPECTED_VER}"
                    exit 78
                elif [[ "${CMP_RC}" -eq 2 ]]; then
                    log_msg "aborting update: version comparison rejected invalid version format ('${CURRENT_DISK_VER}' vs '${EXPECTED_VER}')"
                    exit 79
                else
                    log_msg "aborting update: version comparison helper exited abnormally (rc=${CMP_RC})"
                    exit 81
                fi
            fi

            # 此时本事务已处于监督进程持有的内核排他锁保护下，立即向宿主发握手信号允许其安全退出
            echo "$$" > "${HANDOFF_FILE}"

            # 强制确认旧宿主已真正退出（最多 5 秒）；若仍存活则中止换包，避免新旧双开
            OLD_EXITED=false
            for _ in {1..25}; do
                if ! kill -0 "${OLD_PID}" 2>/dev/null; then
                    OLD_EXITED=true
                    break
                fi
                sleep 0.2
            done
            if [[ "${OLD_EXITED}" != true ]]; then
                log_msg "old host PID ${OLD_PID} did not exit within 5s; aborting update safely"
                rm -rf "${STAGE_PARENT}" "${WORK}"
                exit 1
            fi

            EXT_EXEC_PATH="${DEST}/Contents/PlugIns/OpenClashWidgetExtension.appex/Contents/MacOS/OpenClashWidgetExtension"
            HOST_EXEC_PATH="${DEST}/Contents/MacOS/OpenClashWidget"
            # 清退任何其他残留宿主实例并立即占用 .host-instance.lock 锁死交接换包窗口；若失败且旧宿主已退出，尝试拉起原服务再退出
            if ! stop_exact_exec_instances "${HOST_EXEC_PATH}" || ! hold_host_instance_lock "${HOST_EXEC_PATH}"; then
                log_msg "secondary host instances or single-instance lock busy/unavailable at ${HOST_EXEC_PATH}; attempting to restore previous service"
                if [[ -d "${DEST}/Contents" ]] && restore_old_service; then
                    log_msg "previous app restored after pre-swap host lock abort"
                else
                    log_msg "failed to restore previous app after pre-swap host lock abort"
                fi
                rm -rf "${STAGE_PARENT}" "${WORK}"
                exit 1
            fi
            stop_exact_exec_instances "${EXT_EXEC_PATH}" || true
            /usr/bin/pluginkit -r "${DEST}/Contents/PlugIns/OpenClashWidgetExtension.appex" 2>/dev/null || true
            rm -f "${READY_FILE}" 2>/dev/null || true

            # 交换前记录两侧目录 dev:ino 与旧版本号；若助手异常退出，必须回读两侧目录身份区分“未交换”与“已交换但助手异常退出”，严禁误删唯一旧版备份或误认新版为旧版
            PRE_OLD_VER="${CURRENT_DISK_VER}"
            PRE_DEST_INO="$(stat -f '%d:%i' "${DEST}" 2>/dev/null || true)"
            PRE_STAGE_INO="$(stat -f '%d:%i' "${STAGE}" 2>/dev/null || true)"
            if [[ -z "${PRE_DEST_INO}" || -z "${PRE_STAGE_INO}" || "${PRE_DEST_INO}" == "${PRE_STAGE_INO}" ]]; then
                log_msg "invalid pre-swap bundle identities (dest=${PRE_DEST_INO} stage=${PRE_STAGE_INO}); attempting to restore previous app and preserving backup"
                if [[ -d "${DEST}/Contents" ]] && restore_old_service; then
                    log_msg "previous app restored after invalid pre-swap identities"
                else
                    log_msg "failed to restore previous app after invalid pre-swap identities"
                fi
                exit 1
            fi

            SWAP_EXIT_OK=false
            if perform_locked_swap "${STAGE}" "${DEST}"; then
                SWAP_EXIT_OK=true
            fi
            CUR_DEST_INO="$(stat -f '%d:%i' "${DEST}" 2>/dev/null || true)"
            CUR_STAGE_INO="$(stat -f '%d:%i' "${STAGE}" 2>/dev/null || true)"

            if [[ "${SWAP_EXIT_OK}" != true || "${CUR_DEST_INO}" != "${PRE_STAGE_INO}" || "${CUR_STAGE_INO}" != "${PRE_DEST_INO}" ]]; then
                if [[ "${CUR_DEST_INO}" == "${PRE_DEST_INO}" && "${CUR_STAGE_INO}" == "${PRE_STAGE_INO}" ]]; then
                    log_msg "forward atomic-swap confirmed NOT applied; restoring previous app service at ${DEST}"
                    if restore_old_service; then
                        rm -rf "${STAGE_PARENT}" "${WORK}"
                    else
                        log_msg "restore after non-swapped failure also failed; preserving ${WORK}"
                    fi
                    exit 1
                elif [[ "${CUR_DEST_INO}" == "${PRE_STAGE_INO}" && "${CUR_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                    log_msg "swap-helper exited abnormally AFTER kernel RENAME_SWAP succeeded; reacquiring host lock and attempting verified rollback without deleting backup at ${STAGE}"
                    if hold_host_instance_lock "${HOST_EXEC_PATH}"; then
                        perform_locked_swap "${STAGE}" "${DEST}" >/dev/null 2>&1 || true
                    fi
                    RB_DEST_INO="$(stat -f '%d:%i' "${DEST}" 2>/dev/null || true)"
                    RB_STAGE_INO="$(stat -f '%d:%i' "${STAGE}" 2>/dev/null || true)"
                    RB_DEST_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
                    if [[ "${RB_DEST_INO}" == "${PRE_DEST_INO}" && "${RB_STAGE_INO}" == "${PRE_STAGE_INO}" && "${RB_DEST_VER}" == "${PRE_OLD_VER}" && -d "${DEST}/Contents" ]]; then
                        if restore_old_service; then
                            log_msg "verified rollback to previous app v${PRE_OLD_VER} succeeded"
                            rm -rf "${STAGE_PARENT}" "${WORK}"
                            exit 1
                        else
                            log_msg "previous app v${PRE_OLD_VER} restored to ${DEST}, but relaunch verification failed (staging ${STAGE} holds unactivated new bundle; preserved for inspection)"
                            exit 1
                        fi
                    elif [[ "${RB_DEST_INO}" == "${PRE_STAGE_INO}" && "${RB_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                        log_msg "rollback swap did not occur; preserving previous version backup intact at ${STAGE}"
                        exit 1
                    else
                        log_msg "indeterminate post-rollback identities (dest=${RB_DEST_INO} stage=${RB_STAGE_INO}); preserving ${STAGE}"
                        exit 1
                    fi
                else
                    log_msg "indeterminate post-swap identities (dest=${CUR_DEST_INO} stage=${CUR_STAGE_INO}); preserving backup at ${STAGE}"
                    exit 1
                fi
            fi

            EXT_REGISTERED=false
            if register_widget_extension; then
                EXT_REGISTERED=true
            else
                log_msg "warning: new widget extension registration verification failed"
            fi

            release_host_instance_lock
            STARTED=false
            if /usr/bin/open -n "${DEST}" --args --launch-nonce "${LAUNCH_NONCE}"; then
                for _ in {1..16}; do
                    if [[ -f "${READY_FILE}" ]]; then
                        NEW_PID="$(/usr/bin/plutil -extract pid raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        NEW_VER="$(/usr/bin/plutil -extract version raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        NEW_PATH="$(/usr/bin/plutil -extract bundlePath raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        NEW_NONCE="$(/usr/bin/plutil -extract nonce raw -o - "${READY_FILE}" 2>/dev/null || true)"
                        if [[ -n "${NEW_PID}" && "${NEW_PID}" != "${OLD_PID}" && "${NEW_VER}" == "${EXPECTED_VER}" && "${NEW_PATH}" == "${DEST}" && "${NEW_NONCE}" == "${LAUNCH_NONCE}" ]] && is_pid_running_exact_exec "${NEW_PID}" "${HOST_EXEC_PATH}"; then
                            sleep 0.5
                            if is_pid_running_exact_exec "${NEW_PID}" "${HOST_EXEC_PATH}"; then
                                STARTED=true
                                break
                            fi
                        fi
                    fi
                    sleep 0.5
                done
            fi

            if [[ "${STARTED}" != true ]]; then
                log_msg "new version v${EXPECTED_VER} failed readiness verification; stopping all host instances, reacquiring host lock, and rolling back"
                if ! stop_launched_instance || ! stop_exact_exec_instances "${HOST_EXEC_PATH}" || ! hold_host_instance_lock "${HOST_EXEC_PATH}"; then
                    log_msg "host instances refused to exit or host lock unavailable before rollback; aborting cleanup and preserving ${STAGE}"
                    exit 1
                fi
                stop_exact_exec_instances "${EXT_EXEC_PATH}" || true
                if [[ -d "${STAGE}" ]]; then
                    perform_locked_swap "${STAGE}" "${DEST}" >/dev/null 2>&1 || true
                    RB_DEST_INO="$(stat -f '%d:%i' "${DEST}" 2>/dev/null || true)"
                    RB_STAGE_INO="$(stat -f '%d:%i' "${STAGE}" 2>/dev/null || true)"
                    RESTORED_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "${DEST}/Contents/Info.plist" 2>/dev/null || true)"
                    if [[ "${RB_DEST_INO}" == "${PRE_DEST_INO}" && "${RB_STAGE_INO}" == "${PRE_STAGE_INO}" && "${RESTORED_VER}" == "${PRE_OLD_VER}" && -d "${DEST}/Contents" ]]; then
                        if restore_old_service; then
                            log_msg "rolled back and verified previous app v${RESTORED_VER}"
                            rm -rf "${STAGE_PARENT}" "${WORK}"
                        else
                            log_msg "previous app v${RESTORED_VER} restored to ${DEST}, but relaunch verification failed (staging ${STAGE} holds unactivated new bundle; preserved)"
                        fi
                    elif [[ "${RB_DEST_INO}" == "${PRE_STAGE_INO}" && "${RB_STAGE_INO}" == "${PRE_DEST_INO}" ]]; then
                        log_msg "rollback swap did not occur; preserving previous version backup intact at ${STAGE}"
                    else
                        log_msg "rollback swap identity indeterminate (dest=${RB_DEST_INO} stage=${RB_STAGE_INO}); preserving ${STAGE}"
                    fi
                fi
                exit 1
            fi

            if [[ "${EXT_REGISTERED}" == true ]]; then
                rm -rf "${STAGE_PARENT}" "${WORK}"
            else
                log_msg "new app v${EXPECTED_VER} started, but widget extension registration failed; preserving backup at ${STAGE}"
                exit 1
            fi
            """
            try script.write(to: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptPath.path)

            // 由 swap-helper --with-flock 持锁并通过 execv 直接移交锁 FD 给更新脚本事务进程
            let proc = Process()
            proc.executableURL = swapHelperURL
            proc.arguments = [
                "--with-flock",
                "/Applications/.OpenClashWidget.install.lock",
                "3",
                "/bin/bash",
                scriptPath.path
            ]
            try proc.run()

            var lockHandedOff = false
            let handoffDeadline = Date().addingTimeInterval(4.0)
            while Date() < handoffDeadline {
                if FileManager.default.fileExists(atPath: handoffFile.path) {
                    if proc.isRunning {
                        lockHandedOff = true
                    }
                    break
                }
                if !proc.isRunning {
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }

            guard lockHandedOff else {
                // 有界等待子进程彻底退出后再读取 terminationStatus，绝不在运行态读取抛异常，也防止清理竞态
                if proc.isRunning {
                    proc.terminate()
                    let stopDeadline = Date().addingTimeInterval(2.0)
                    while proc.isRunning && Date() < stopDeadline {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    if proc.isRunning {
                        _ = Darwin.kill(proc.processIdentifier, SIGKILL)
                        proc.waitUntilExit()
                    }
                }
                let exitStatus: Int32 = proc.isRunning ? -1 : proc.terminationStatus
                let reason: String
                if exitStatus == KernelFileLock.lockBusyExitCode {
                    reason = "另一安装或更新任务正在运行，请稍后再试"
                } else if exitStatus == KernelFileLock.lockPermissionExitCode {
                    reason = "当前用户无权访问 /Applications 安装锁，请检查 /Applications 目录权限"
                } else if exitStatus == 78 {
                    reason = "目标应用已升级至相同或更高版本，无需重复更新"
                } else if exitStatus == 79 {
                    reason = "现有安装目录的版本号缺失或格式异常，已拒绝覆盖更新"
                } else if exitStatus == 80 {
                    reason = "新安装包的版本号格式异常，已中止更新"
                } else if exitStatus == 81 {
                    reason = "版本校验助手异常退出，已安全中止更新（当前应用保持运行）"
                } else {
                    reason = "更新助手未能在超时内获取安装锁或完成预检，已中止更新（当前应用保持运行）"
                }
                throw NSError(domain: "UpdateManager", code: -7, userInfo: [NSLocalizedDescriptionKey: reason])
            }

            statusMessage = "已获取安装锁并完成验签，正在原子替换并重启..."
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard proc.isRunning else {
                throw NSError(
                    domain: "UpdateManager",
                    code: -9,
                    userInfo: [NSLocalizedDescriptionKey: "更新助手在交接后意外退出，已中止升级并保持当前应用运行"]
                )
            }
            NSApp.terminate(nil)
        } catch {
            if let stageDir { try? FileManager.default.removeItem(at: stageDir) }
            if let workDir { try? FileManager.default.removeItem(at: workDir) }
            isInstalling = false
            statusMessage = "升级失败：\(error.localizedDescription)"
            presentInfoAlert(title: "升级失败", message: error.localizedDescription)
        }
    }

    private nonisolated static func streamingSHA256Hex(fileURL: URL, maxBytes: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else {
                break
            }
            totalBytes += Int64(chunk.count)
            if totalBytes > maxBytes {
                throw NSError(
                    domain: "UpdateManager",
                    code: -8,
                    userInfo: [NSLocalizedDescriptionKey: "下载的安装包体积超过安全上限（\(maxBytes / (1024 * 1024)) MiB），已中止安装"]
                )
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// 严格限额的更新包流式下载器：在下载传输阶段即按字节上限拦截超大更新包并落盘至独立临时文件，不将整包读入内存
private final class BoundedUpdateDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let maxBytes: Int64
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var savedFileURL: URL?
    private var exceededLimit = false

    init(maxBytes: Int64) {
        self.maxBytes = maxBytes
    }

    func download(from url: URL) async throws -> (URL, URLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = session.downloadTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                self.continuation = cont
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maxBytes || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maxBytes) {
            lock.lock()
            exceededLimit = true
            lock.unlock()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: location.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if fileSize > maxBytes {
            lock.lock()
            exceededLimit = true
            lock.unlock()
            return
        }
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenClashWidgetDownload-\(UUID().uuidString).zip")
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            lock.lock()
            savedFileURL = dest
            lock.unlock()
        } catch {
            try? FileManager.default.removeItem(at: dest)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        lock.lock()
        let cont = continuation
        continuation = nil
        let didExceed = exceededLimit
        let fileURL = savedFileURL
        savedFileURL = nil
        lock.unlock()

        guard let cont else {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            return
        }
        if didExceed {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            cont.resume(throwing: NSError(
                domain: "UpdateManager",
                code: -8,
                userInfo: [NSLocalizedDescriptionKey: "下载的安装包体积超过安全上限（\(maxBytes / (1024 * 1024)) MiB），已中止安装"]
            ))
            return
        }
        if let error {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            cont.resume(throwing: error)
            return
        }
        guard let fileURL, let response = task.response else {
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            cont.resume(throwing: BoundedHTTPTransferError.missingResponse)
            return
        }
        cont.resume(returning: (fileURL, response))
    }
}
