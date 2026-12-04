import Foundation
import OSLog
import SharedKit

final class ConfigStore {
    static let shared = ConfigStore()

    private let logger = Logger(subsystem: "io.github.openclashwidget", category: "ConfigStore")
    private let fileManager = FileManager.default
    private let configURL: URL
    private let launchAgentLabel = "io.github.openclashwidget"

    private init() {
        let dir = SharedPaths.appSupportDirectory
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        self.configURL = dir.appendingPathComponent("config.json")
        // 清理旧版本遗留在根目录的 snapshot.json（现已隔离至 WidgetShared/snapshot.json）
        let legacySnapshot = dir.appendingPathComponent("snapshot.json")
        if fileManager.fileExists(atPath: legacySnapshot.path) {
            try? fileManager.removeItem(at: legacySnapshot)
        }
    }

    func load() -> AppConfig {
        guard fileManager.fileExists(atPath: configURL.path) else {
            return AppConfig()
        }
        do {
            let data = try Data(contentsOf: configURL)
            guard !data.isEmpty else { return AppConfig() }
            return try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            // 配置损坏时先备份再回退默认配置，避免下次保存静默覆盖原始配置
            let backupURL = configURL.deletingLastPathComponent()
                .appendingPathComponent("config.json.bak-\(Int(Date().timeIntervalSince1970))")
            try? fileManager.copyItem(at: configURL, to: backupURL)
            logger.error("Failed to decode config.json (backed up to \(backupURL.lastPathComponent)): \(error.localizedDescription)")
            return AppConfig()
        }
    }

    func save(_ config: AppConfig) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(config)
            try data.write(to: configURL, options: .atomic)
        } catch {
            logger.error("Failed to save config.json: \(error.localizedDescription)")
        }
    }

    private var launchAgentURL: URL {
        SharedPaths.realUserHomeDirectory()
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist")
    }

    func isLaunchAtLoginEnabled() -> Bool {
        fileManager.fileExists(atPath: launchAgentURL.path)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        if !enabled {
            try? fileManager.removeItem(at: launchAgentURL)
            return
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
        } catch {
            logger.error("Failed to write LaunchAgent plist: \(error.localizedDescription)")
        }
    }
}
