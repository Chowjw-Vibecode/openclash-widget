import Foundation
import OSLog
import SharedKit

typealias ConfigLoadOutcome = ProtectedConfigLoadOutcome<AppConfig>

final class ConfigStore {
    static let shared = ConfigStore()

    private let logger = Logger(subsystem: "io.github.openclashwidget", category: "ConfigStore")
    private let fileManager = FileManager.default
    private let store: ProtectedJSONFileStore<AppConfig>
    private let launchAgentLabel = "io.github.openclashwidget"

    var autoSaveBlocked: Bool { store.autoSaveBlocked }

    /// 配置读取失败、解析失败或损坏恢复时的隐私安全默认值：暂停第三方 IP 纯净度外联，直至用户重新确认开启（正常首次安装仍保持默认策略）
    static func makePrivacySafeFallbackConfig() -> AppConfig {
        var cfg = AppConfig()
        cfg.enableIPPurityCheck = false
        return cfg
    }

    private init() {
        let dir = SharedPaths.appSupportDirectory
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("config.json")
        self.store = ProtectedJSONFileStore(
            fileURL: configURL,
            makeDefault: { AppConfig() },
            makeCorruptedFallback: { ConfigStore.makePrivacySafeFallbackConfig() }
        )
        // 仅当旧版根目录 snapshot.json 确认为普通文件时才执行 unlink，严禁递归删除同名目录或符号链接
        let legacySnapshot = dir.appendingPathComponent("snapshot.json")
        if case .failure(let err) = unlinkRegularFileOnly(at: legacySnapshot.path) {
            logger.warning("Skipped removing non-regular legacy snapshot.json: \(err.localizedDescription, privacy: .public)")
        }
    }

    func loadOutcome() -> ConfigLoadOutcome {
        let out = store.loadOutcome(writeFallbackOnCorruption: true)
        switch out {
        case .loaded:
            break
        case .corruptedBackedUp(_, let backupName):
            logger.error("Failed to decode config.json (verified backup at \(backupName, privacy: .public), fallback persisted atomically under lock)")
        case .readFailed(let msg), .corruptedBackupFailed(let msg):
            logger.error("Protected config load block: \(msg, privacy: .public)")
        }
        return out
    }

    func tryRecoverIfProtected() -> AppConfig? {
        store.tryRecoverIfProtected()
    }

    func verifyDiskBinding(
        expected: String,
        allowMissingAsDefault: Bool = false,
        signature: (AppConfig) -> String?
    ) -> DiskBindingCheck<AppConfig> {
        store.verifyDiskBinding(expected: expected, allowMissingAsDefault: allowMissingAsDefault, signature: signature)
    }

    func load() -> AppConfig {
        switch loadOutcome() {
        case .loaded(let cfg), .corruptedBackedUp(let cfg, _):
            return cfg
        case .readFailed, .corruptedBackupFailed:
            return Self.makePrivacySafeFallbackConfig()
        }
    }

    @discardableResult
    func save(_ config: AppConfig, allowOverwriteProtected: Bool = false) -> Bool {
        let ok = store.save(config, allowOverwriteProtected: allowOverwriteProtected)
        if !ok {
            logger.warning("Failed or blocked saving config.json (protected=\(self.autoSaveBlocked))")
        }
        return ok
    }

    func saveMergedIfProtected(_ mutate: (inout AppConfig) -> Void, fallbackConfig: AppConfig) -> AppConfig? {
        store.saveMergedIfProtected(mutate, fallbackValue: fallbackConfig)
    }

    func transactMerged<R>(
        fallbackConfig: AppConfig,
        _ transaction: (inout AppConfig) -> Result<R, SecretFileError>
    ) -> Result<(committed: AppConfig, output: R), SecretFileError> {
        store.transactMerged(fallbackValue: fallbackConfig, transaction)
    }

    func commitProfileSecretTransaction(
        secretsURL: URL,
        fallbackConfig: AppConfig,
        locationName: String,
        explicitSecret: String?,
        validateBeforeMutation: ((_ liveConfig: AppConfig) -> String?)? = nil,
        applyProfileMutation: (_ liveConfig: inout AppConfig, _ resolvedSecretKey: String?) -> Void
    ) -> Result<(committed: AppConfig, cleanupWarning: String?), SecretFileError> {
        store.commitProfileSecretTransaction(
            secretsURL: secretsURL,
            fallbackValue: fallbackConfig,
            locationName: locationName,
            explicitSecret: explicitSecret,
            validateBeforeMutation: validateBeforeMutation,
            extractLiveSecretKey: { cfg, loc in
                cfg.profiles[loc]?.secretKey
            },
            applyProfileMutation: applyProfileMutation,
            isSecretKeyReferenced: { cfg, candidateKey in
                cfg.profiles.values.contains { p in
                    (p.secretKey ?? p.locationName) == candidateKey
                }
            }
        )
    }

    private var launchAgentURL: URL {
        SharedPaths.realUserHomeDirectory()
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist")
    }

    func isLaunchAtLoginEnabled() -> Bool {
        var st = Darwin.stat()
        return Darwin.lstat(launchAgentURL.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFREG
    }

    @discardableResult
    func setLaunchAtLogin(_ enabled: Bool) -> Bool {
        if !enabled {
            switch unlinkRegularFileOnly(at: launchAgentURL.path) {
            case .success:
                return true
            case .failure(let error):
                logger.error("Refused or failed to unlink LaunchAgent plist: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        var existingSt = Darwin.stat()
        if Darwin.lstat(launchAgentURL.path, &existingSt) == 0 && (existingSt.st_mode & S_IFMT) != S_IFREG {
            logger.error("LaunchAgent path is occupied by a non-regular file or directory; refusing overwrite")
            return false
        }

        let dir = launchAgentURL.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
            let appBundlePath = Bundle.main.bundlePath
            let executablePath: String
            if appBundlePath.hasSuffix(".app") {
                executablePath = Bundle.main.executablePath ?? "/Applications/OpenClashWidget.app/Contents/MacOS/OpenClashWidget"
            } else {
                executablePath = "/Applications/OpenClashWidget.app/Contents/MacOS/OpenClashWidget"
            }

            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": [executablePath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: launchAgentURL, options: .atomic)
            return true
        } catch {
            logger.error("Failed to write LaunchAgent plist: \(error.localizedDescription)")
            return false
        }
    }
}
