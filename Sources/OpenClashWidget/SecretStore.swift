import Darwin
import Foundation
import OSLog
import SharedKit

/// 本地 Secret 存储（存储在仅当前用户可读的 0600 文件中，避免 ad-hoc 签名每次重建触发 macOS Keychain 重复授权弹窗）
enum SecretStore {
    private static let logger = Logger(subsystem: "io.github.openclashwidget", category: "SecretStore")

    private static var secretsURL: URL {
        let dir = SharedPaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(".secrets.json")
    }

    private static func enforceStrictPermissions(at url: URL) {
        let path = url.path
        guard FileManager.default.fileExists(atPath: path) else { return }
        if chmod(path, 0o600) != 0 {
            logger.error("Failed to chmod 0600 on secrets file: errno=\(errno)")
        }
    }

    private static func loadAll() -> [String: String] {
        let url = secretsURL
        enforceStrictPermissions(at: url)
        guard let data = try? Data(contentsOf: url),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func saveAll(_ dict: [String: String]) {
        let finalURL = secretsURL
        let dir = finalURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(dict)
            let tmpURL = dir.appendingPathComponent(".secrets.json.tmp-\(UUID().uuidString)")
            let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
            guard fd >= 0 else {
                logger.error("Failed to create temp secrets file with 0600: errno=\(errno)")
                return
            }
            var writeOK = true
            data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < rawBuf.count {
                    let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                    if n <= 0 {
                        writeOK = false
                        break
                    }
                    written += n
                }
            }
            _ = fsync(fd)
            _ = close(fd)
            guard writeOK else {
                _ = unlink(tmpURL.path)
                logger.error("Failed to write temp secrets file")
                return
            }
            if rename(tmpURL.path, finalURL.path) != 0 {
                _ = unlink(tmpURL.path)
                logger.error("Failed to atomically replace secrets file: errno=\(errno)")
            }
        } catch {
            logger.error("Failed to save secrets: \(error.localizedDescription)")
        }
    }

    static func saveSecret(_ secret: String, for locationName: String) {
        var all = loadAll()
        if secret.isEmpty {
            all.removeValue(forKey: locationName)
        } else {
            all[locationName] = secret
        }
        saveAll(all)
    }

    static func loadSecret(for locationName: String) -> String {
        loadAll()[locationName] ?? ""
    }
}
