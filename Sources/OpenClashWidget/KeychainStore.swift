import Foundation

enum KeychainStore {
    private static var secretsURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("OpenClashWidget", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(".secrets.json")
    }

    private static func loadAll() -> [String: String] {
        guard let data = try? Data(contentsOf: secretsURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func saveAll(_ dict: [String: String]) {
        let url = secretsURL
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: .atomic)
        // 仅当前用户可读写 (0600)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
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

    static func deleteSecret(for locationName: String) {
        var all = loadAll()
        all.removeValue(forKey: locationName)
        saveAll(all)
    }
}
