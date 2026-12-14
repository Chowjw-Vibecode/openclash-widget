import Foundation
import OSLog
import SharedKit

enum SecretLoadState: Equatable {
    case loaded(String)
    case unavailable(String)
}

/// 本地 Secret 存储（委托 SharedKit.AtomicSecretFileStore 实现 0600 原子创建、损坏拒覆盖保护）
enum SecretStore {
    private static let logger = Logger(subsystem: "io.github.openclashwidget", category: "SecretStore")

    static var secretsURL: URL {
        let dir = SharedPaths.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(".secrets.json")
    }

    @discardableResult
    static func saveSecret(_ secret: String, for key: String) -> Result<Void, SecretFileError> {
        let res = AtomicSecretFileStore.saveSecret(secret, for: key, in: secretsURL)
        if case .failure(let err) = res {
            logger.error("Failed to save secret for \(key, privacy: .public): \(err.localizedDescription, privacy: .public)")
        }
        return res
    }

    static func loadSecret(for key: String, lockTimeout: TimeInterval = 1.5) -> String {
        switch AtomicSecretFileStore.loadSecret(for: key, from: secretsURL, lockTimeout: lockTimeout) {
        case .success(let value):
            return value
        case .failure(let err):
            logger.error("Failed to load secrets file: \(err.localizedDescription, privacy: .public)")
            return ""
        }
    }

    static func loadSecretState(for profile: LocationProfile, lockTimeout: TimeInterval = 1.5) -> SecretLoadState {
        // secretKey == "" 表示用户明确清空密钥（绝不回退读历史位置名键）；仅 secretKey == nil 才兼容未迁移旧档案
        if let scopedKey = profile.secretKey {
            if scopedKey.isEmpty {
                return .loaded("")
            }
            switch AtomicSecretFileStore.loadSecret(for: scopedKey, from: secretsURL, lockTimeout: lockTimeout, requireExisting: true) {
            case .success(let value):
                return .loaded(value)
            case .failure(let err):
                logger.error("Failed to load secret for key \(scopedKey, privacy: .public): \(err.localizedDescription, privacy: .public)")
                return .unavailable(err.localizedDescription)
            }
        }
        switch AtomicSecretFileStore.loadSecret(for: profile.locationName, from: secretsURL, lockTimeout: lockTimeout) {
        case .success(let value):
            return .loaded(value)
        case .failure(let err):
            logger.error("Failed to load legacy secret for \(profile.locationName, privacy: .public): \(err.localizedDescription, privacy: .public)")
            return .unavailable(err.localizedDescription)
        }
    }

    static func loadSecret(for profile: LocationProfile, lockTimeout: TimeInterval = 1.5) -> String {
        switch loadSecretState(for: profile, lockTimeout: lockTimeout) {
        case .loaded(let value):
            return value
        case .unavailable:
            return ""
        }
    }
}
