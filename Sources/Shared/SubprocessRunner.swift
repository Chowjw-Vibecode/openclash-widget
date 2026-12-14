import Darwin
import Foundation
import MachO

public struct SubprocessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(exitCode: Int32, stdout: String, stderr: String, timedOut: Bool) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }
}

public enum SubprocessRunner {
    public static let defaultEnvironment: [String: String] = [
        "LC_ALL": "C",
        "LANG": "C",
        "PATH": "/usr/sbin:/sbin:/usr/bin:/bin"
    ]

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func set(_ data: Data) {
            lock.lock()
            storage = data
            lock.unlock()
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    /// 并发排空 stdout/stderr 且对进程退出与双管道排空使用统一截止时间（防止 64KB 管道死锁、孙进程持有 FD 超期与 DataBox 数据竞争）
    public static func run(
        _ launchPath: String,
        _ arguments: [String] = [],
        environment: [String: String]? = defaultEnvironment,
        timeout: TimeInterval = 5.0
    ) -> SubprocessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        let termSem = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            termSem.signal()
        }

        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let pipeGroup = DispatchGroup()

        let deadline = DispatchTime.now() + max(0.05, timeout)

        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            return SubprocessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription, timedOut: false)
        }

        // 关闭父进程侧写端，确保子进程退出后读端立即收到 EOF
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        let outReader = outPipe.fileHandleForReading
        let errReader = errPipe.fileHandleForReading

        pipeGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? outReader.readToEnd()) ?? Data()
            outBox.set(data)
            pipeGroup.leave()
        }

        pipeGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = (try? errReader.readToEnd()) ?? Data()
            errBox.set(data)
            pipeGroup.leave()
        }

        var timedOut = false
        if termSem.wait(timeout: deadline) == .timedOut {
            timedOut = true
            if process.isRunning {
                process.terminate()
                if termSem.wait(timeout: .now() + 0.15) == .timedOut, process.isRunning {
                    _ = Darwin.kill(process.processIdentifier, SIGKILL)
                    _ = termSem.wait(timeout: .now() + 0.15)
                }
            }
            try? outReader.close()
            try? errReader.close()
            _ = pipeGroup.wait(timeout: .now() + 0.2)
        } else {
            // 进程已在 deadline 内退出，继续使用同一个 deadline 约束管道排空（覆盖孙进程继承管道 FD 的场景）
            if pipeGroup.wait(timeout: deadline) == .timedOut {
                timedOut = true
                try? outReader.close()
                try? errReader.close()
                _ = pipeGroup.wait(timeout: .now() + 0.2)
            }
        }

        return SubprocessResult(
            exitCode: timedOut ? -9 : process.terminationStatus,
            stdout: String(data: outBox.get(), encoding: .utf8) ?? "",
            stderr: String(data: errBox.get(), encoding: .utf8) ?? "",
            timedOut: timedOut
        )
    }

    public static func runAsync(
        _ launchPath: String,
        _ arguments: [String] = [],
        environment: [String: String]? = defaultEnvironment,
        timeout: TimeInterval = 5.0
    ) async -> SubprocessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let res = Self.run(launchPath, arguments, environment: environment, timeout: timeout)
                continuation.resume(returning: res)
            }
        }
    }
}

public enum AtomicBundleSwapError: LocalizedError {
    case syscallFailed(String, Int32)
    case invalidBundle(String)

    public var errorDescription: String? {
        switch self {
        case .syscallFailed(let op, let code):
            let msg = String(cString: strerror(code))
            return "\(op) 失败 (errno=\(code): \(msg))"
        case .invalidBundle(let detail):
            return detail
        }
    }
}

/// 基于 macOS APFS `renamex_np(..., RENAME_SWAP)` 的单系统调用原子应用包交换器：
/// 交换前强制通过 lstat 与 Info.plist 核验目标应用包身份，拒绝交换普通用户目录、符号链接或异构应用，防止后续清理误删无关文件。
public enum AtomicBundleSwapper {
    public static func verifyBundleStructure(at bundlePath: String, expectedBundleID: String) throws {
        var rootSt = Darwin.stat()
        guard Darwin.lstat(bundlePath, &rootSt) == 0 else {
            throw AtomicBundleSwapError.syscallFailed("lstat(\(bundlePath))", Darwin.errno)
        }
        guard (rootSt.st_mode & S_IFMT) == S_IFDIR else {
            throw AtomicBundleSwapError.invalidBundle("目标路径不是真实目录（可能为符号链接或普通文件）：\(bundlePath)")
        }

        let contentsPath = (bundlePath as NSString).appendingPathComponent("Contents")
        let macosPath = (contentsPath as NSString).appendingPathComponent("MacOS")
        let plistPath = (contentsPath as NSString).appendingPathComponent("Info.plist")

        var contentsSt = Darwin.stat()
        var macosSt = Darwin.stat()
        var plistSt = Darwin.stat()
        guard Darwin.lstat(contentsPath, &contentsSt) == 0, (contentsSt.st_mode & S_IFMT) == S_IFDIR,
              Darwin.lstat(macosPath, &macosSt) == 0, (macosSt.st_mode & S_IFMT) == S_IFDIR,
              Darwin.lstat(plistPath, &plistSt) == 0, (plistSt.st_mode & S_IFMT) == S_IFREG else {
            throw AtomicBundleSwapError.invalidBundle("目录缺少标准 macOS 应用包结构（拒绝替换普通目录）：\(bundlePath)")
        }

        guard case .success(let data) = readSingleLinkRegularFile(at: URL(fileURLWithPath: plistPath)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bid = plist["CFBundleIdentifier"] as? String,
              bid == expectedBundleID else {
            throw AtomicBundleSwapError.invalidBundle("目录 CFBundleIdentifier 与预期 (\(expectedBundleID)) 不匹配，拒绝替换：\(bundlePath)")
        }
    }

    public enum PostSwapClassification: Equatable, Sendable {
        /// 助手返回 0 且两侧目录 dev:ino 确认为精确互换：正向交换完成，旧版备份位于暂存目录
        case swappedCleanly
        /// 助手异常返回非 0，但两侧目录 dev:ino 已经完成互换：旧版唯一备份已位于暂存目录，严禁删除暂存目录或把正式目录误认作旧版
        case swappedDespiteHelperFailure
        /// 两侧目录 dev:ino 与交换前完全一致：内核交换未发生，旧版仍完整留在正式目录，暂存目录可安全清理
        case notSwapped
        /// 两侧目录身份残缺或不一致：必须保留现场，禁止自动清理
        case indeterminate
    }

    public static func classifyPostSwapState(
        preDestInode: String,
        preStageInode: String,
        curDestInode: String,
        curStageInode: String,
        helperSucceeded: Bool
    ) -> PostSwapClassification {
        guard !preDestInode.isEmpty, !preStageInode.isEmpty, preDestInode != preStageInode,
              !curDestInode.isEmpty, !curStageInode.isEmpty else {
            return .indeterminate
        }
        if curDestInode == preStageInode && curStageInode == preDestInode {
            return helperSucceeded ? .swappedCleanly : .swappedDespiteHelperFailure
        }
        if curDestInode == preDestInode && curStageInode == preStageInode {
            return helperSucceeded ? .indeterminate : .notSwapped
        }
        return .indeterminate
    }

    /// 首次安装专用：使用内核单系统调用 `renamex_np(..., RENAME_EXCL)` 禁止覆盖任何已存在目标，彻底消除首装判定到落位间的竞态替换
    public static func moveExclusive(
        stagePath: String,
        destPath: String,
        expectedBundleID: String? = "io.github.openclashwidget"
    ) throws {
        var stageSt = Darwin.stat()
        guard Darwin.lstat(stagePath, &stageSt) == 0 else {
            throw AtomicBundleSwapError.syscallFailed("lstat(stage)", Darwin.errno)
        }
        guard (stageSt.st_mode & S_IFMT) == S_IFDIR else {
            throw AtomicBundleSwapError.invalidBundle("暂存路径不是真实目录：\(stagePath)")
        }
        if let expectedBundleID {
            try verifyBundleStructure(at: stagePath, expectedBundleID: expectedBundleID)
        }
        let rc = Darwin.renamex_np(stagePath, destPath, UInt32(RENAME_EXCL))
        guard rc == 0 else {
            throw AtomicBundleSwapError.syscallFailed("renamex_np(RENAME_EXCL)", Darwin.errno)
        }
    }

    public static func swapOrMove(
        stagePath: String,
        destPath: String,
        expectedBundleID: String? = "io.github.openclashwidget"
    ) throws {
        var stageSt = Darwin.stat()
        guard Darwin.lstat(stagePath, &stageSt) == 0 else {
            throw AtomicBundleSwapError.syscallFailed("lstat(stage)", Darwin.errno)
        }
        guard (stageSt.st_mode & S_IFMT) == S_IFDIR else {
            throw AtomicBundleSwapError.invalidBundle("暂存路径不是真实目录：\(stagePath)")
        }
        if let expectedBundleID {
            try verifyBundleStructure(at: stagePath, expectedBundleID: expectedBundleID)
        }

        var destSt = Darwin.stat()
        if Darwin.lstat(destPath, &destSt) == 0 {
            guard (destSt.st_mode & S_IFMT) == S_IFDIR else {
                throw AtomicBundleSwapError.invalidBundle("目标路径已存在但不是真实目录（拒绝替换符号链接或普通文件）：\(destPath)")
            }
            if let expectedBundleID {
                try verifyBundleStructure(at: destPath, expectedBundleID: expectedBundleID)
            }
            let rc = Darwin.renamex_np(stagePath, destPath, UInt32(RENAME_SWAP))
            guard rc == 0 else {
                throw AtomicBundleSwapError.syscallFailed("renamex_np(RENAME_SWAP)", Darwin.errno)
            }
        } else {
            let err = Darwin.errno
            guard err == Darwin.ENOENT else {
                throw AtomicBundleSwapError.syscallFailed("lstat(dest)", err)
            }
            let rc = Darwin.rename(stagePath, destPath)
            guard rc == 0 else {
                throw AtomicBundleSwapError.syscallFailed("rename", Darwin.errno)
            }
        }
    }
}

public enum SecretFileError: LocalizedError, Equatable, Sendable {
    case corruptedOrUnreadable(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .corruptedOrUnreadable(let detail):
            return detail
        case .writeFailed(let detail):
            return detail
        }
    }
}

public enum POSIXFilePresence: Equatable {
    /// 内核确认目标路径不存在（errno == ENOENT，所有已存在的祖先目录均可访问且目录项确实不存在）
    case confirmedMissing
    /// 目录项已存在（普通文件、符号链接等）
    case exists
    /// 无法确认是否存在（如父目录无访问权限 EACCES、路径前缀非目录 ENOTDIR、I/O 错误 EIO 等）
    case inaccessible(errno: Int32)
}

public func probePOSIXFilePresence(_ path: String) -> POSIXFilePresence {
    var st = Darwin.stat()
    if Darwin.lstat(path, &st) == 0 {
        return .exists
    }
    let err = Darwin.errno
    if err == Darwin.ENOENT {
        return .confirmedMissing
    }
    return .inaccessible(errno: err)
}

/// 安全单文件删除辅助：仅允许 unlink 普通文件（S_IFREG），若路径为目录、符号链接或特殊节点则拒绝触碰并返回错误，绝不递归删除目录
public func unlinkRegularFileOnly(at path: String) -> Result<Bool, Error> {
    var st = Darwin.stat()
    if Darwin.lstat(path, &st) != 0 {
        let err = Darwin.errno
        if err == Darwin.ENOENT {
            return .success(false)
        }
        return .failure(AtomicBundleSwapError.syscallFailed("lstat(\(path))", err))
    }
    guard (st.st_mode & S_IFMT) == S_IFREG else {
        return .failure(AtomicBundleSwapError.invalidBundle("拒绝删除非普通文件（可能为目录或符号链接）：\(path)"))
    }
    if Darwin.unlink(path) != 0 {
        let err = Darwin.errno
        if err == Darwin.ENOENT {
            return .success(false)
        }
        return .failure(AtomicBundleSwapError.syscallFailed("unlink(\(path))", err))
    }
    return .success(true)
}

public enum POSIXRegularFileReadError: Error, Equatable, Sendable {
    case missing
    case notSingleLinkRegularFile
    case insecurePermissions(Int32)
    case openFailed(Int32)
    case readFailed(Int32)
    case tooLarge
}

/// 非阻塞安全单链接普通文件读取：
/// 强制以 `O_RDONLY | O_NOFOLLOW | O_NONBLOCK` 打开，杜绝无写端命名管道（FIFO）或设备节点永久阻塞；
/// 经 `fstat` 核实 `S_ISREG && st_nlink == 1` 后清除 `O_NONBLOCK` 并流式读取；
/// 当 `enforceMode0600 == true` 时，强制校验属主为当前有效用户且最终权限必须收敛为 `0600`，修正失败（如 `UF_IMMUTABLE` 不可变标志或非本人文件）立即拒绝读取。
/// 受管本地 JSON 文件（配置、密钥、共享快照）读写统一体积上限（8 MiB），读写双向对齐防止写入后自身拒读
public let maxManagedJSONFileBytes = 8 * 1024 * 1024

public func readSingleLinkRegularFile(
    at url: URL,
    enforceMode0600: Bool = false,
    maxBytes: Int = maxManagedJSONFileBytes
) -> Result<Data, POSIXRegularFileReadError> {
    let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    if fd < 0 {
        let err = Darwin.errno
        if err == Darwin.ENOENT {
            return .failure(.missing)
        }
        if err == Darwin.ELOOP {
            return .failure(.notSingleLinkRegularFile)
        }
        return .failure(.openFailed(err))
    }
    defer { _ = Darwin.close(fd) }

    var st = Darwin.stat()
    guard Darwin.fstat(fd, &st) == 0,
          (st.st_mode & S_IFMT) == S_IFREG,
          st.st_nlink == 1 else {
        return .failure(.notSingleLinkRegularFile)
    }
    if enforceMode0600 {
        guard st.st_uid == geteuid() else {
            return .failure(.insecurePermissions(Darwin.EPERM))
        }
        if (st.st_mode & 0o777) != 0o600 {
            if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
                return .failure(.insecurePermissions(Darwin.errno))
            }
            var verifiedSt = Darwin.stat()
            guard Darwin.fstat(fd, &verifiedSt) == 0,
                  (verifiedSt.st_mode & 0o777) == 0o600 else {
                return .failure(.insecurePermissions(Darwin.EPERM))
            }
        }
    }
    let flags = Darwin.fcntl(fd, F_GETFL)
    if flags >= 0 && (flags & O_NONBLOCK) != 0 {
        _ = Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK)
    }

    var data = Data()
    var buf = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 {
            if data.count + n > maxBytes {
                return .failure(.tooLarge)
            }
            data.append(buf, count: n)
        } else if n == 0 {
            break
        } else {
            let err = Darwin.errno
            if err == Darwin.EINTR { continue }
            return .failure(.readFailed(err))
        }
    }
    return .success(data)
}

/// 原子 0600 密钥字典文件存储：仅在内核确认文件不存在（ENOENT）时初始化空字典；
/// 通过 O_NOFOLLOW | O_NONBLOCK 打开文件描述符并经 fstat 确认单链接普通文件（S_ISREG && st_nlink == 1）后才执行 fchmod(0600) 与读取，绝不阻塞于命名管道或修改目录/链接权限
public enum AtomicSecretFileStore {
    @discardableResult
    public static func enforcePermissions(at url: URL) -> Bool {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == geteuid() else {
            return false
        }
        if (st.st_mode & 0o777) != 0o600 {
            guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else { return false }
            var verifiedSt = Darwin.stat()
            guard Darwin.fstat(fd, &verifiedSt) == 0,
                  (verifiedSt.st_mode & 0o777) == 0o600 else {
                return false
            }
        }
        return true
    }

    public static func loadAll(from url: URL) -> Result<[String: String], SecretFileError> {
        switch readSingleLinkRegularFile(at: url, enforceMode0600: true) {
        case .failure(.missing):
            return .success([:])
        case .failure(.notSingleLinkRegularFile):
            return .failure(.corruptedOrUnreadable("密钥路径不是普通单链接文件（拒绝读取命名管道/目录/链接或覆盖）"))
        case .failure(.insecurePermissions(let err)):
            return .failure(.corruptedOrUnreadable("密钥文件属主异常或权限无法收敛为 0600 (errno=\(err))，已拒绝使用并保护原文件"))
        case .failure(.openFailed(let err)):
            return .failure(.corruptedOrUnreadable("密钥文件无法安全打开 (errno=\(err))，已保留原路径拒绝覆盖"))
        case .failure(.readFailed(let err)):
            return .failure(.corruptedOrUnreadable("读取密钥文件失败 (errno=\(err))，已保留原件拒绝覆盖"))
        case .failure(.tooLarge):
            return .failure(.corruptedOrUnreadable("密钥文件体积异常超限，已保留原件拒绝覆盖"))
        case .success(let data):
            do {
                // 已存在的 0 字节文件可能来自截断损坏，不得视为空字典覆写
                let dict = try JSONDecoder().decode([String: String].self, from: data)
                return .success(dict)
            } catch {
                return .failure(.corruptedOrUnreadable("密钥文件损坏或无法解析（已保留原件拒绝覆盖）：\(error.localizedDescription)"))
            }
        }
    }

    public static func saveAll(_ dict: [String: String], to finalURL: URL) -> Result<Void, SecretFileError> {
        let dir = finalURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(dict)
            guard data.count <= maxManagedJSONFileBytes else {
                return .failure(.writeFailed("密钥文件体积超过 8 MiB 上限，已拒绝写入以保护现有密钥"))
            }
            let tmpURL = dir.appendingPathComponent(".secrets.tmp-\(UUID().uuidString)")
            let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
            guard fd >= 0 else {
                return .failure(.writeFailed("无法创建临时密钥文件 (errno=\(errno))"))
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
            let syncRC = fsync(fd)
            _ = close(fd)
            guard writeOK && syncRC == 0 else {
                _ = unlink(tmpURL.path)
                return .failure(.writeFailed("写入临时密钥文件失败"))
            }
            if rename(tmpURL.path, finalURL.path) != 0 {
                _ = unlink(tmpURL.path)
                return .failure(.writeFailed("原子替换密钥文件失败 (errno=\(errno))"))
            }
            return .success(())
        } catch {
            return .failure(.writeFailed("保存密钥失败：\(error.localizedDescription)"))
        }
    }

    private static let processLock = NSLock()

    private static func withFileLock<T>(
        for fileURL: URL,
        timeout: TimeInterval = 1.5,
        _ body: () -> Result<T, SecretFileError>
    ) -> Result<T, SecretFileError> {
        processLock.lock()
        defer { processLock.unlock() }
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failure(.writeFailed("无法创建密钥目录：\(error.localizedDescription)"))
        }
        let lockPath = fileURL.path + ".lock"
        var lockFD = open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        if lockFD < 0 && errno == EEXIST {
            lockFD = open(lockPath, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        }
        guard lockFD >= 0 else {
            return .failure(.writeFailed("无法安全打开密钥锁文件 (errno=\(errno))"))
        }
        _ = fcntl(lockFD, F_SETFD, FD_CLOEXEC)
        defer {
            _ = close(lockFD)
        }
        var lockSt = Darwin.stat()
        guard Darwin.fstat(lockFD, &lockSt) == 0,
              (lockSt.st_mode & S_IFMT) == S_IFREG,
              lockSt.st_nlink == 1 else {
            return .failure(.writeFailed("密钥锁路径不是普通单链接文件，已拒绝访问"))
        }
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(lockFD, LOCK_EX | LOCK_NB) == 0 {
                break
            }
            let err = errno
            if err == EINTR { continue }
            if err == EWOULDBLOCK || err == EAGAIN {
                if Date() >= deadline {
                    return .failure(.writeFailed("密钥存储正被其他进程占用，请稍后重试"))
                }
                Thread.sleep(forTimeInterval: 0.025)
                continue
            }
            return .failure(.writeFailed("获取密钥文件排他锁失败 (errno=\(err))"))
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
        }
        return body()
    }

    public static func saveSecret(
        _ secret: String,
        for locationName: String,
        in url: URL,
        lockTimeout: TimeInterval = 1.5
    ) -> Result<Void, SecretFileError> {
        withFileLock(for: url, timeout: lockTimeout) {
            switch loadAll(from: url) {
            case .failure(let err):
                return .failure(err)
            case .success(var all):
                if secret.isEmpty {
                    all.removeValue(forKey: locationName)
                } else {
                    all[locationName] = secret
                }
                return saveAll(all, to: url)
            }
        }
    }

    public static func loadSecret(
        for key: String,
        from url: URL,
        lockTimeout: TimeInterval = 1.5,
        requireExisting: Bool = false
    ) -> Result<String, SecretFileError> {
        withFileLock(for: url, timeout: lockTimeout) {
            if requireExisting {
                switch readSingleLinkRegularFile(at: url, enforceMode0600: true) {
                case .failure(.missing):
                    return .failure(.corruptedOrUnreadable("已引用的本地密钥文件缺失（键：\(key)），请重新输入 Secret 或排查密钥目录"))
                default:
                    break
                }
            }
            return loadAll(from: url).flatMap { dict in
                if let val = dict[key], !val.isEmpty {
                    return .success(val)
                }
                if requireExisting {
                    return .failure(.corruptedOrUnreadable("已引用的本地密钥条目缺失（键：\(key)），请重新输入 Secret 或排查密钥文件"))
                }
                return .success("")
            }
        }
    }
}

/// 基于 POSIX flock 的跨进程内核互斥执行器：
/// 监督进程以 `FD_CLOEXEC` 持锁并拉起独立进程组中的事务子进程（子/孙进程绝不继承安装锁 FD），
/// 同时由独立 `kqueue` 哨兵进程联动监控监督进程与事务进程：子进程退出或强杀立即释锁；监督进程异常强杀时先强制终止事务进程组并确认退出后再释锁，彻底杜绝双事务重叠与子进程残锁。
public enum KernelFileLock {
    public static let lockBusyExitCode: Int32 = 75
    public static let lockFDLimitExitCode: Int32 = 76
    public static let lockPermissionExitCode: Int32 = 77

    private enum LockAcquireOutcome {
        case acquired(Int32)
        case failed(Int32)
    }

    private static func acquireLockFD(
        lockPath: String,
        timeout: TimeInterval,
        closeOnExec: Bool,
        requireReadWriteForHost: Bool = false
    ) -> LockAcquireOutcome {
        let url = URL(fileURLWithPath: lockPath)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1) 优先尝试 O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK 独占新建；
        // 2) 宿主交接锁（requireReadWriteForHost == true）严格与 HostSingleInstanceLock 保持同一读写打开与属主契约（不回退 O_RDONLY），
        //    避免 0400 只读锁导致助手放行换包而新宿主随后无法启动；
        // 3) 全局安装锁（/Applications）在多管理员场景保留 O_RDONLY 回退，且严禁对已有文件调用 fchmod。
        let createMode: mode_t = requireReadWriteForHost ? mode_t(0o600) : mode_t(0o666)
        var newlyCreated = false
        var fd = open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, createMode)
        if fd >= 0 {
            newlyCreated = true
        } else if errno == EEXIST {
            fd = open(lockPath, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
            if !requireReadWriteForHost && fd < 0 && (errno == EACCES || errno == EPERM) {
                fd = open(lockPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            }
        }
        guard fd >= 0 else {
            let err = errno
            fputs("with-flock error: failed to open lock file \(lockPath) (errno=\(err))\n", stderr)
            let code: Int32 = (err == EACCES || err == EPERM || err == ELOOP) ? lockPermissionExitCode : 1
            return .failed(code)
        }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1 else {
            fputs("with-flock error: lock path must be a single-link regular file (nlink=\(st.st_nlink)): \(lockPath)\n", stderr)
            _ = close(fd)
            return .failed(lockPermissionExitCode)
        }
        if requireReadWriteForHost && st.st_uid != geteuid() {
            fputs("with-flock error: host lock path is not owned by current user: \(lockPath)\n", stderr)
            _ = close(fd)
            return .failed(lockPermissionExitCode)
        }
        if newlyCreated && st.st_uid == geteuid() {
            _ = Darwin.fchmod(fd, createMode)
        }
        if closeOnExec {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        } else {
            // 供 CLI `--with-flock` / `--with-host-flock` 经 execv 直接移交给实际事务进程（及同组子进程）继承持锁
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0 {
                _ = fcntl(fd, F_SETFD, flags & ~FD_CLOEXEC)
            }
        }

        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return .acquired(fd)
            }
            let err = errno
            if err == EINTR { continue }
            if err == EWOULDBLOCK || err == EAGAIN {
                if Date() >= deadline {
                    _ = close(fd)
                    return .failed(lockBusyExitCode)
                }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            fputs("with-flock error: flock failed (errno=\(err))\n", stderr)
            _ = close(fd)
            return .failed(1)
        }
    }

    /// 以严格 0600 权限原子写入单文件（不受默认 umask 022 影响），防止标记/结果文件暴露为 0644
    private static func writeMode0600Atomically(_ data: Data, to path: String) -> Bool {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        let tmpPath = dir.appendingPathComponent(".ocw-tmp-\(UUID().uuidString)").path
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { return false }
        guard Darwin.fchmod(fd, mode_t(0o600)) == 0 else {
            _ = Darwin.close(fd)
            _ = Darwin.unlink(tmpPath)
            return false
        }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n <= 0 {
                    ok = false
                    break
                }
                written += n
            }
        }
        let syncRC = Darwin.fsync(fd)
        _ = Darwin.close(fd)
        guard ok && syncRC == 0 else {
            _ = Darwin.unlink(tmpPath)
            return false
        }
        if Darwin.rename(tmpPath, path) != 0 {
            _ = Darwin.unlink(tmpPath)
            return false
        }
        return true
    }

    private static func writeLockOwnerMarker(fd: Int32, text: String) {
        _ = Darwin.ftruncate(fd, 0)
        let bytes = Array(text.utf8)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = Darwin.pwrite(fd, base, raw.count, 0)
        }
    }

    /// 供 CLI `--swap-with-host-lock <stage> <dest> <hostLockPath> <timeout>` 调用：
    /// 由执行 `renamex_np` 的同一进程直接持有宿主排他锁，消除锁校验与换包之间的 TOCTOU 窗口。
    public static func swapWithHostLock(
        stagePath: String,
        destPath: String,
        hostLockPath: String,
        timeout: TimeInterval
    ) -> Never {
        switch acquireLockFD(
            lockPath: hostLockPath,
            timeout: timeout,
            closeOnExec: true,
            requireReadWriteForHost: true
        ) {
        case .failed(let code):
            fputs("swap-with-host-lock error: failed to acquire host lock (exit=\(code))\n", stderr)
            Darwin.exit(code)
        case .acquired(let fd):
            writeLockOwnerMarker(fd: fd, text: "ocw-swapper:\(getpid())\n")
            defer {
                _ = Darwin.ftruncate(fd, 0)
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
            }
            do {
                try AtomicBundleSwapper.swapOrMove(stagePath: stagePath, destPath: destPath)
                Darwin.exit(0)
            } catch {
                fputs("swap-with-host-lock error: \(error.localizedDescription)\n", stderr)
                Darwin.exit(1)
            }
        }
    }

    /// 供 CLI `--with-flock` / `--with-host-flock` 调用：
    /// 取得内核排他锁后强制迁移至高位描述符（>= 64，彻底避开 Bash 3.2 的 0–9 管道重定向）；若无法迁移至高位 FD 则立即中止，绝不回退低位 FD。
    /// 随后清除 `FD_CLOEXEC`、写入 `OCW_LOCK_FD` 并直接 `execv` 替换为实际事务进程。
    public static func execWithExclusiveLock(
        lockPath: String,
        timeout: TimeInterval,
        command: String,
        arguments: [String],
        requireReadWriteForHost: Bool = false
    ) -> Never {
        switch acquireLockFD(
            lockPath: lockPath,
            timeout: timeout,
            closeOnExec: false,
            requireReadWriteForHost: requireReadWriteForHost
        ) {
        case .failed(let code):
            Darwin.exit(code)
        case .acquired(let fd):
            let highFD = fcntl(fd, F_DUPFD, 64)
            guard highFD >= 64 else {
                let err = Darwin.errno
                fputs("with-flock error: failed to relocate lock FD to >= 64 (errno=\(err)); aborting to prevent shell FD collision\n", stderr)
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
                Darwin.exit(lockFDLimitExitCode)
            }
            let flags = fcntl(highFD, F_GETFD)
            if flags >= 0 {
                _ = fcntl(highFD, F_SETFD, flags & ~FD_CLOEXEC)
            }
            _ = Darwin.close(fd)
            setenv("OCW_LOCK_FD", "\(highFD)", 1)
            let fullArgs = [command] + arguments
            var cArgs: [UnsafeMutablePointer<CChar>?] = fullArgs.map { strdup($0) }
            cArgs.append(nil)
            execv(command, &cArgs)
            let err = Darwin.errno
            for ptr in cArgs where ptr != nil { free(ptr) }
            fputs("with-flock error: execv(\(command)) failed (errno=\(err))\n", stderr)
            _ = flock(highFD, LOCK_UN)
            _ = Darwin.close(highFD)
            Darwin.exit(127)
        }
    }

    /// 首装失败时只清理本次落位的包，且不得递归删除整个暂存目录。
    private static func cleanupFreshInstall(
        stagePath: String, destPath: String, expectedIdentity: String, lockPath: String, lockFD: Int32
    ) throws {
        let stageDir = (stagePath as NSString).deletingLastPathComponent
        let parent = (destPath as NSString).deletingLastPathComponent
        let appName = "OpenClashWidget.app"
        var dir = Darwin.stat()
        guard destPath.hasPrefix("/"), destPath == parent + "/" + appName,
              stagePath == stageDir + "/" + appName,
              (stageDir as NSString).deletingLastPathComponent == parent,
              (stageDir as NSString).lastPathComponent.hasPrefix(".OpenClashWidget.stage."),
              Darwin.lstat(stageDir, &dir) == 0, dir.st_mode & S_IFMT == S_IFDIR,
              dir.st_uid == geteuid(), dir.st_mode & 0o077 == 0 else {
            throw AtomicBundleSwapError.invalidBundle("首装清理路径异常")
        }
        func checkIdentity(_ path: String) throws {
            var held = Darwin.stat(), live = Darwin.stat(), bundle = Darwin.stat()
            guard Darwin.fstat(lockFD, &held) == 0, Darwin.lstat(lockPath, &live) == 0,
                  held.st_nlink == 1, held.st_dev == live.st_dev, held.st_ino == live.st_ino else {
                throw AtomicBundleSwapError.invalidBundle("宿主锁身份变化")
            }
            guard Darwin.lstat(path, &bundle) == 0, bundle.st_mode & S_IFMT == S_IFDIR,
                  "\(bundle.st_dev):\(bundle.st_ino)" == expectedIdentity else {
                throw AtomicBundleSwapError.invalidBundle("首装包身份变化")
            }
        }
        try checkIdentity(destPath)
        try AtomicBundleSwapper.verifyBundleStructure(at: destPath, expectedBundleID: "io.github.openclashwidget")
        guard probePOSIXFilePresence(stagePath) == .confirmedMissing else {
            throw AtomicBundleSwapError.invalidBundle("首装暂存位置已占用")
        }
        let plugin = destPath + "/Contents/PlugIns/OpenClashWidgetExtension.appex"
        if FileManager.default.fileExists(atPath: plugin) {
            _ = SubprocessRunner.run("/usr/bin/pluginkit", ["-r", plugin], timeout: 2)
        }
        try checkIdentity(destPath)
        try AtomicBundleSwapper.moveExclusive(stagePath: destPath, destPath: stagePath)
        try checkIdentity(stagePath)
        try FileManager.default.removeItem(atPath: stagePath)
        _ = Darwin.rmdir(stageDir)
    }

    /// 供 CLI `--hold-host-flock <lockPath> <timeout> <readyMarkerPath> [parentPID]` 调用：
    /// 1) 启动时立即关闭继承自父安装事务的无关 `OCW_LOCK_FD`（防止子进程意外延长 `/Applications` 安装锁生命周期）；
    /// 2) 按宿主一致的 `O_RDWR | O_NOFOLLOW | O_NONBLOCK` 契约取得 `.host-instance.lock` 排他锁并写入就绪标记；
    /// 3) 通过 macOS `kqueue` 同时监听 `EVFILT_READ(STDIN_FILENO)`（父进程主动 `exec 9>&-` 释放）与 `EVFILT_PROC(parentPID, NOTE_EXIT)`（父事务进程退出或被 `SIGKILL` 强杀），
    ///    任一条件触发即在毫秒内释放宿主锁并退出，即使存在其他子进程继承了管道 FD 也绝不残留孤儿持锁进程。
    public static func holdHostLockUntilStdinEOF(
        lockPath: String,
        timeout: TimeInterval,
        readyMarkerPath: String,
        parentPID: pid_t = 0
    ) -> Never {
        if let rawEnv = getenv("OCW_LOCK_FD"),
           let inheritedFD = Int32(String(cString: rawEnv)),
           inheritedFD > STDERR_FILENO {
            _ = Darwin.close(inheritedFD)
        }
        unsetenv("OCW_LOCK_FD")

        let watchPID: pid_t = parentPID > 1 ? parentPID : getppid()

        switch acquireLockFD(
            lockPath: lockPath,
            timeout: timeout,
            closeOnExec: true,
            requireReadWriteForHost: true
        ) {
        case .failed(let code):
            Darwin.exit(code)
        case .acquired(let fd):
            let holderToken = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            writeLockOwnerMarker(fd: fd, text: "ocw-holder:\(getpid()):\(holderToken)\n")
            let markerData = Data("\(getpid()):\(holderToken)\n".utf8)
            guard writeMode0600Atomically(markerData, to: readyMarkerPath) else {
                _ = Darwin.ftruncate(fd, 0)
                _ = flock(fd, LOCK_UN)
                _ = Darwin.close(fd)
                Darwin.exit(1)
            }

            var lineBuffer = Data()
            func handleControlLine(_ line: String) {
                let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 4 else { return }
                let cmd = parts[0]
                let stagePath = parts[1]
                let destPath = parts[2]
                let resultPath = parts[3]
                do {
                    if cmd == "SWAP" {
                        try AtomicBundleSwapper.swapOrMove(stagePath: stagePath, destPath: destPath)
                    } else if cmd == "INSTALL_FRESH" {
                        try AtomicBundleSwapper.moveExclusive(stagePath: stagePath, destPath: destPath)
                    } else if cmd.hasPrefix("CLEANUP_FRESH:") {
                        try cleanupFreshInstall(
                            stagePath: stagePath, destPath: destPath,
                            expectedIdentity: String(cmd.dropFirst("CLEANUP_FRESH:".count)),
                            lockPath: lockPath, lockFD: fd
                        )
                    } else {
                        return
                    }
                    _ = writeMode0600Atomically(Data("OK\n".utf8), to: resultPath)
                } catch {
                    _ = writeMode0600Atomically(Data("ERR:\(error.localizedDescription)\n".utf8), to: resultPath)
                }
            }

            func consumeBytes(_ chunk: [UInt8], count: Int) {
                lineBuffer.append(contentsOf: chunk[0..<count])
                while let nlIndex = lineBuffer.firstIndex(of: 0x0A) {
                    let rawLine = lineBuffer.subdata(in: 0..<nlIndex)
                    lineBuffer.removeSubrange(0...nlIndex)
                    if let text = String(data: rawLine, encoding: .utf8) {
                        handleControlLine(text.trimmingCharacters(in: .newlines))
                    }
                }
            }

            let kq = Darwin.kqueue()
            if kq >= 0 {
                var changes: [Darwin.kevent] = []
                changes.append(Darwin.kevent(
                    ident: UInt(STDIN_FILENO),
                    filter: Int16(EVFILT_READ),
                    flags: UInt16(EV_ADD | EV_ENABLE),
                    fflags: 0,
                    data: 0,
                    udata: nil
                ))
                if watchPID > 1 {
                    changes.append(Darwin.kevent(
                        ident: UInt(watchPID),
                        filter: Int16(EVFILT_PROC),
                        flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
                        fflags: UInt32(NOTE_EXIT),
                        data: 0,
                        udata: nil
                    ))
                }
                let regRC = kevent(kq, &changes, Int32(changes.count), nil, 0, nil)
                if regRC == 0 {
                    var ev = Darwin.kevent()
                    var ts = Darwin.timespec(tv_sec: 1, tv_nsec: 0)
                    while true {
                        if watchPID > 1 && Darwin.kill(watchPID, 0) != 0 && Darwin.errno == Darwin.ESRCH {
                            break
                        }
                        let n = kevent(kq, nil, 0, &ev, 1, &ts)
                        if n < 0 {
                            if Darwin.errno == Darwin.EINTR { continue }
                            break
                        }
                        if n > 0 {
                            if ev.filter == Int16(EVFILT_PROC) {
                                break
                            }
                            if ev.filter == Int16(EVFILT_READ) {
                                if ev.data > 0 {
                                    var drain = [UInt8](repeating: 0, count: min(Int(ev.data), 4096))
                                    let rd = Darwin.read(STDIN_FILENO, &drain, drain.count)
                                    if rd > 0 {
                                        consumeBytes(drain, count: rd)
                                    } else {
                                        break
                                    }
                                } else if (ev.flags & UInt16(EV_EOF)) != 0 {
                                    break
                                }
                            }
                        }
                    }
                }
                _ = Darwin.close(kq)
            } else {
                var buf = [UInt8](repeating: 0, count: 1024)
                while true {
                    let rd = Darwin.read(STDIN_FILENO, &buf, buf.count)
                    if rd > 0 {
                        consumeBytes(buf, count: rd)
                    } else {
                        break
                    }
                }
            }
            _ = Darwin.ftruncate(fd, 0)
            _ = flock(fd, LOCK_UN)
            _ = Darwin.close(fd)
            Darwin.exit(0)
        }
    }

    /// 供进程内单元测试调用：在子进程运行期间持锁并返回退出码
    public static func runWithExclusiveLock(
        lockPath: String,
        timeout: TimeInterval,
        command: String,
        arguments: [String],
        requireReadWriteForHost: Bool = false
    ) -> Int32 {
        switch acquireLockFD(
            lockPath: lockPath,
            timeout: timeout,
            closeOnExec: true,
            requireReadWriteForHost: requireReadWriteForHost
        ) {
        case .failed(let code):
            return code
        case .acquired(let fd):
            defer {
                _ = flock(fd, LOCK_UN)
                _ = close(fd)
            }
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: command)
            proc.arguments = arguments
            do {
                try proc.run()
                proc.waitUntilExit()
                return proc.terminationStatus
            } catch {
                fputs("with-flock error: failed to launch \(command): \(error.localizedDescription)\n", stderr)
                return 127
            }
        }
    }
}

/// 宿主进程单实例互斥锁：防止多个宿主实例并发运行争抢配置、密钥与就绪标记
public enum HostInstanceLockOutcome: Equatable, Sendable {
    case acquired
    case alreadyRunning
    case lockUnavailable
}

public enum HostSingleInstanceLock {
    private static let stateLock = NSLock()
    private static var heldFD: Int32 = -1

    /// 独立打开并尝试获取单实例排他锁（返回结果与底层 FD，供进程主入口与多句柄隔离测试共用）：
    /// 仅当路径为单链接普通文件且成功获得 `LOCK_EX` 时才返回 `.acquired`。
    public static func tryAcquireIsolated(
        lockPath: String,
        timeout: TimeInterval = 0.2
    ) -> (outcome: HostInstanceLockOutcome, fd: Int32) {
        let url = URL(fileURLWithPath: lockPath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var fd = Darwin.open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        if fd < 0 && Darwin.errno == Darwin.EEXIST {
            fd = Darwin.open(lockPath, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else {
            return (.lockUnavailable, -1)
        }
        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_nlink == 1,
              st.st_uid == geteuid() else {
            _ = Darwin.close(fd)
            return (.lockUnavailable, -1)
        }
        _ = Darwin.fcntl(fd, F_SETFD, FD_CLOEXEC)

        let deadline = Date().addingTimeInterval(max(0.0, timeout))
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                _ = Darwin.ftruncate(fd, 0)
                let marker = Array("ocw-host:\(getpid())\n".utf8)
                marker.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = Darwin.pwrite(fd, base, raw.count, 0)
                    }
                }
                return (.acquired, fd)
            }
            let err = Darwin.errno
            if err == Darwin.EINTR { continue }
            if err == Darwin.EWOULDBLOCK || err == Darwin.EAGAIN {
                if Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.03)
                    continue
                }
                _ = Darwin.close(fd)
                return (.alreadyRunning, -1)
            }
            _ = Darwin.close(fd)
            return (.lockUnavailable, -1)
        }
    }

    public static func acquire(lockPath: String, timeout: TimeInterval = 0.2) -> HostInstanceLockOutcome {
        stateLock.lock()
        defer { stateLock.unlock() }
        if heldFD >= 0 { return .acquired }
        let res = tryAcquireIsolated(lockPath: lockPath, timeout: timeout)
        if res.outcome == .acquired {
            heldFD = res.fd
        }
        return res.outcome
    }
}

public enum DiskBindingCheck<T> {
    case matched
    case changed(T)
    case unavailable
}

public enum ProtectedConfigLoadOutcome<T> {
    case loaded(T)
    case readFailed(String)
    case corruptedBackedUp(T, backupName: String)
    case corruptedBackupFailed(String)
}

/// 带受保护恢复合并状态机与跨实例排他事务锁的原子 JSON 配置存储（供宿主 ConfigStore 与可执行单元测试共同复用同一实现）：
/// 1) 读取失败（如权限暂不可读、命名管道或特殊文件）进入保护态，绝不按损坏重建覆盖原文件；
/// 2) 解析损坏仅在确认备份原件成功后才允许回退默认配置；
/// 3) 无论是否处于保护态，合并保存与事务更新均在跨进程文件排他锁下重读磁盘最新配置再应用局部变更，杜绝多实例旧内存回写冲掉其他位置的最新密钥引用。
public final class ProtectedJSONFileStore<T: Codable> {
    public let fileURL: URL
    private let makeDefault: () -> T
    private let makeCorruptedFallback: () -> T
    private let processLock = NSLock()
    public private(set) var autoSaveBlocked: Bool = false

    public init(
        fileURL: URL,
        makeDefault: @escaping () -> T,
        makeCorruptedFallback: (() -> T)? = nil
    ) {
        self.fileURL = fileURL
        self.makeDefault = makeDefault
        self.makeCorruptedFallback = makeCorruptedFallback ?? makeDefault
    }

    /// 只打开既有锁和配置（不创建任何文件、不备份、不改保护态）。
    /// 默认在缺失、保护态、锁冲突或解码失败时均 fail-closed 返回 `.unavailable`；仅当调用方显式传 `allowMissingAsDefault: true`（如新用户首启未保存位置的测试连接）且内核确认配置文件 ENOENT 时，才按默认未授权配置比对签名。
    public func verifyDiskBinding(
        expected: String,
        allowMissingAsDefault: Bool = false,
        signature: (T) -> String?
    ) -> DiskBindingCheck<T> {
        guard !autoSaveBlocked else { return .unavailable }
        if allowMissingAsDefault, case .confirmedMissing = probePOSIXFilePresence(fileURL.path) {
            let def = makeDefault()
            return signature(def) == expected ? .matched : .changed(def)
        }
        return withStoreLock(timeout: 0.05, readOnly: true) {
            guard !autoSaveBlocked else { return .unavailable }
            if allowMissingAsDefault, case .confirmedMissing = probePOSIXFilePresence(fileURL.path) {
                let def = makeDefault()
                return signature(def) == expected ? .matched : .changed(def)
            }
            guard case .success(let data) = readSingleLinkRegularFile(at: fileURL),
                  let disk = try? JSONDecoder().decode(T.self, from: data) else { return .unavailable }
            return signature(disk) == expected ? .matched : .changed(disk)
        } ?? .unavailable
    }

    private func withStoreLock<R>(timeout: TimeInterval = 1.5, readOnly: Bool = false, _ body: () -> R) -> R? {
        if readOnly {
            guard processLock.try() else { return nil }
        } else {
            processLock.lock()
        }
        defer { processLock.unlock() }

        let lockPath = fileURL.path + ".lock"
        var lockFD: Int32
        if readOnly {
            lockFD = Darwin.open(lockPath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        } else {
            if case .inaccessible = probePOSIXFilePresence(fileURL.path) {
                autoSaveBlocked = true
                return nil
            }
            let dir = fileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            lockFD = Darwin.open(lockPath, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
            if lockFD < 0 && Darwin.errno == Darwin.EEXIST {
                lockFD = Darwin.open(lockPath, O_RDWR | O_NOFOLLOW | O_NONBLOCK)
            }
        }
        guard lockFD >= 0 else {
            return nil
        }
        _ = Darwin.fcntl(lockFD, F_SETFD, FD_CLOEXEC)
        defer {
            _ = Darwin.close(lockFD)
        }
        var lockSt = Darwin.stat()
        guard Darwin.fstat(lockFD, &lockSt) == 0,
              (lockSt.st_mode & S_IFMT) == S_IFREG,
              lockSt.st_nlink == 1 else {
            return nil
        }
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while true {
            if flock(lockFD, (readOnly ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 {
                break
            }
            let err = Darwin.errno
            if err == Darwin.EINTR { continue }
            if err == Darwin.EWOULDBLOCK || err == Darwin.EAGAIN {
                if Date() >= deadline {
                    return nil
                }
                Thread.sleep(forTimeInterval: 0.025)
                continue
            }
            return nil
        }
        defer {
            _ = flock(lockFD, LOCK_UN)
        }
        var current = Darwin.stat()
        guard Darwin.lstat(lockPath, &current) == 0,
              current.st_dev == lockSt.st_dev, current.st_ino == lockSt.st_ino,
              current.st_nlink == 1 else { return nil }
        return body()
    }

    private func writeAtomicallyUnlocked(_ value: T, allowOverwriteProtected: Bool) -> Bool {
        if autoSaveBlocked && !allowOverwriteProtected {
            return false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            let data = try encoder.encode(value)
            guard data.count <= maxManagedJSONFileBytes else {
                return false
            }
            try data.write(to: fileURL, options: .atomic)
            if allowOverwriteProtected {
                autoSaveBlocked = false
            }
            return true
        } catch {
            return false
        }
    }

    private func writeBackupAtomically(_ rawData: Data) -> String? {
        let backupURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent("\(fileURL.lastPathComponent).bak-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))")
        do {
            try rawData.write(to: backupURL, options: .atomic)
            return backupURL.lastPathComponent
        } catch {
            return nil
        }
    }

    public func loadOutcome(writeFallbackOnCorruption: Bool = false) -> ProtectedConfigLoadOutcome<T> {
        guard let outcome: ProtectedConfigLoadOutcome<T> = withStoreLock({
            switch probePOSIXFilePresence(fileURL.path) {
            case .confirmedMissing:
                autoSaveBlocked = false
                return .loaded(makeDefault())
            case .inaccessible(let err):
                autoSaveBlocked = true
                return .readFailed("配置文件路径暂时不可访问 (errno=\(err))，已暂停自动保存以保护原配置")
            case .exists:
                break
            }
            let data: Data
            switch readSingleLinkRegularFile(at: fileURL) {
            case .failure(.missing):
                autoSaveBlocked = false
                return .loaded(makeDefault())
            case .failure(.notSingleLinkRegularFile):
                autoSaveBlocked = true
                return .readFailed("配置文件路径不是普通单链接文件，已暂停自动保存以保护原路径")
            case .failure(.insecurePermissions(let err)):
                autoSaveBlocked = true
                return .readFailed("配置文件权限异常 (errno=\(err))，已暂停自动保存以保护原文件")
            case .failure(.openFailed(let err)), .failure(.readFailed(let err)):
                autoSaveBlocked = true
                return .readFailed("配置文件暂时不可读 (errno=\(err))，已暂停自动保存以保护原配置")
            case .failure(.tooLarge):
                autoSaveBlocked = true
                return .readFailed("配置文件体积异常超限，已暂停自动保存以保护原文件")
            case .success(let raw):
                data = raw
            }

            do {
                guard !data.isEmpty else {
                    throw NSError(domain: "ProtectedJSONFileStore", code: -1, userInfo: [NSLocalizedDescriptionKey: "配置文件为 0 字节"])
                }
                let decoded = try JSONDecoder().decode(T.self, from: data)
                autoSaveBlocked = false
                return .loaded(decoded)
            } catch {
                if let backupName = writeBackupAtomically(data) {
                    let fallback = makeCorruptedFallback()
                    if writeFallbackOnCorruption {
                        let persisted = writeAtomicallyUnlocked(fallback, allowOverwriteProtected: true)
                        if !persisted {
                            autoSaveBlocked = true
                            return .corruptedBackupFailed("配置已备份至 \(backupName)，但安全默认配置写回失败，已保持保护态以防覆盖")
                        }
                    }
                    autoSaveBlocked = false
                    return .corruptedBackedUp(fallback, backupName: backupName)
                } else {
                    autoSaveBlocked = true
                    return .corruptedBackupFailed("配置解析失败且备份失败，已暂停自动保存以防覆盖原文件")
                }
            }
        }) else {
            autoSaveBlocked = true
            return .readFailed("配置排他锁被占用或不可用，已暂停自动保存以保护原配置")
        }
        return outcome
    }

    /// 尝试在保护态下无损重读原配置（仅当内核确认 ENOENT 或原文件恢复可读且合法时才解除保护；父目录不可访问必须保持保护）
    public func tryRecoverIfProtected() -> T? {
        guard autoSaveBlocked else { return nil }
        switch probePOSIXFilePresence(fileURL.path) {
        case .inaccessible:
            return nil
        case .confirmedMissing:
            autoSaveBlocked = false
            return makeCorruptedFallback()
        case .exists:
            break
        }
        guard case .success(let data) = readSingleLinkRegularFile(at: fileURL),
              !data.isEmpty,
              let decoded = try? JSONDecoder().decode(T.self, from: data) else {
            return nil
        }
        autoSaveBlocked = false
        return decoded
    }

    @discardableResult
    public func save(_ value: T, allowOverwriteProtected: Bool = false) -> Bool {
        if autoSaveBlocked && !allowOverwriteProtected {
            return false
        }
        return withStoreLock {
            writeAtomicallyUnlocked(value, allowOverwriteProtected: allowOverwriteProtected)
        } ?? false
    }

    /// 在跨进程排他锁保护下重读磁盘最新配置并执行带返回值的原子事务（例如联动更新 .secrets.json 与 config.json）：
    /// - 正常态与保护态均优先从磁盘重读最新合法 JSON 作为合并基底，仅在文件确认不存在（ENOENT）时使用默认/回退基底；
    /// - 若路径不可访问或已存在文件暂不可读，立即进入/保持保护态并拒绝写入，绝不覆盖原文件；
    /// - 支持 afterCommitUnlocked 钩子在配置文件落盘成功后、排他锁释放前完成旧密钥垃圾回收。
    public func transactMerged<R>(
        fallbackValue: T,
        lockTimeout: TimeInterval = 1.5,
        _ transaction: (inout T) -> Result<R, SecretFileError>,
        onWriteFailedUnlocked: (R) -> Void = { _ in },
        afterCommitUnlocked: (T, R) -> Void = { _, _ in }
    ) -> Result<(committed: T, output: R), SecretFileError> {
        let lockedResult: Result<(committed: T, output: R), SecretFileError>? = withStoreLock(timeout: lockTimeout) {
            let wasProtected = autoSaveBlocked
            var base: T
            switch probePOSIXFilePresence(fileURL.path) {
            case .inaccessible(let err):
                autoSaveBlocked = true
                return .failure(.writeFailed("配置文件路径暂时不可访问 (errno=\(err))，已阻止覆盖以保护原配置"))
            case .confirmedMissing:
                base = wasProtected ? makeCorruptedFallback() : fallbackValue
            case .exists:
                switch readSingleLinkRegularFile(at: fileURL) {
                case .failure(.missing):
                    base = wasProtected ? makeCorruptedFallback() : fallbackValue
                case .failure:
                    autoSaveBlocked = true
                    return .failure(.corruptedOrUnreadable("原配置文件受保护或暂不可读，已阻止覆盖以保护原配置"))
                case .success(let rawData):
                    if !rawData.isEmpty, let decoded = try? JSONDecoder().decode(T.self, from: rawData) {
                        base = decoded
                    } else {
                        guard writeBackupAtomically(rawData) != nil else {
                            autoSaveBlocked = true
                            return .failure(.writeFailed("原配置文件解析失败且备份失败，已阻止覆盖"))
                        }
                        base = makeCorruptedFallback()
                    }
                }
            }

            switch transaction(&base) {
            case .failure(let err):
                return .failure(err)
            case .success(let output):
                guard writeAtomicallyUnlocked(base, allowOverwriteProtected: true) else {
                    onWriteFailedUnlocked(output)
                    return .failure(.writeFailed("写入配置文件失败，已保持原配置"))
                }
                afterCommitUnlocked(base, output)
                return .success((committed: base, output: output))
            }
        }
        return lockedResult ?? .failure(.writeFailed(
            autoSaveBlocked
                ? "原配置文件受保护且暂不可读，已阻止覆盖以保护原配置"
                : "配置存储锁繁忙或不可访问，已阻止写入以保护原配置"
        ))
    }

    /// 安全合并保存（跨实例重读合并 + 保护态恢复）：
    /// - 无论是否处于保护态，只要磁盘文件存在且可读，始终以磁盘最新合法配置为基底应用局部变更，防止旧内存快照冲掉其他字段；
    /// - 若路径不可访问或文件不可读，拒绝写入并进入/保持保护态；
    /// - 仅在原子写盘真正成功后才解除 autoSaveBlocked 并返回实际提交的完整配置。
    public func saveMergedIfProtected(_ mutate: (inout T) -> Void, fallbackValue: T) -> T? {
        switch transactMerged(fallbackValue: fallbackValue, { cfg in
            mutate(&cfg)
            return .success(())
        }) {
        case .success(let res):
            return res.committed
        case .failure:
            return nil
        }
    }

    /// 跨进程原子提交“位置档案 + 密钥文件”联动事务（重读配置 -> 写入新版本化密钥 -> 局部合并写盘 -> 在锁内清理已无引用的旧密钥）：
    /// 彻底杜绝两个配置实例交错保存时把另一位置回指到已被删除的旧密钥键。
    public func commitProfileSecretTransaction(
        secretsURL: URL,
        fallbackValue: T,
        locationName: String,
        explicitSecret: String?,
        validateBeforeMutation: ((_ liveConfig: T) -> String?)? = nil,
        extractLiveSecretKey: (_ liveConfig: T, _ location: String) -> String?,
        applyProfileMutation: (_ liveConfig: inout T, _ resolvedSecretKey: String?) -> Void,
        isSecretKeyReferenced: (_ committedConfig: T, _ candidateKey: String) -> Bool
    ) -> Result<(committed: T, cleanupWarning: String?), SecretFileError> {
        var cleanupWarn: String? = nil

        let res = transactMerged(
            fallbackValue: fallbackValue,
            { liveCfg -> Result<(newlyWrittenKey: String?, obsoleteKeyToClean: String?), SecretFileError> in
                if let conflictReason = validateBeforeMutation?(liveCfg) {
                    return .failure(.writeFailed(conflictReason))
                }
                let liveStoredKey = extractLiveSecretKey(liveCfg, locationName)
                let liveLookupKey = liveStoredKey ?? locationName
                var newlyWritten: String? = nil
                var obsoleteToClean: String? = nil
                let resolvedKey: String?

                if let secret = explicitSecret {
                    if secret.isEmpty {
                        resolvedKey = ""
                        if !liveLookupKey.isEmpty {
                            obsoleteToClean = liveLookupKey
                        }
                    } else {
                        var unchangedExisting = false
                        if let existingScoped = liveStoredKey, !existingScoped.isEmpty {
                            if case .success(let currentVal) = AtomicSecretFileStore.loadSecret(for: existingScoped, from: secretsURL),
                               currentVal == secret {
                                unchangedExisting = true
                            }
                        }
                        if unchangedExisting {
                            resolvedKey = liveStoredKey
                        } else {
                            let scopedKey = "\(locationName)#\(UUID().uuidString.prefix(8))"
                            if case .failure(let err) = AtomicSecretFileStore.saveSecret(secret, for: scopedKey, in: secretsURL) {
                                return .failure(err)
                            }
                            newlyWritten = scopedKey
                            resolvedKey = scopedKey
                            if !liveLookupKey.isEmpty && liveLookupKey != scopedKey {
                                obsoleteToClean = liveLookupKey
                            }
                        }
                    }
                } else {
                    resolvedKey = liveStoredKey
                }

                applyProfileMutation(&liveCfg, resolvedKey)
                // 未编辑密钥时，事务不得把旧内存键补回历史位置名键。
                if explicitSecret == nil && extractLiveSecretKey(liveCfg, locationName) != resolvedKey {
                    return .failure(.writeFailed("STALE_PROFILE_CONFLICT"))
                }
                return .success((newlyWrittenKey: newlyWritten, obsoleteKeyToClean: obsoleteToClean))
            },
            onWriteFailedUnlocked: { keys in
                if let newlyWritten = keys.newlyWrittenKey {
                    _ = AtomicSecretFileStore.saveSecret("", for: newlyWritten, in: secretsURL)
                }
            },
            afterCommitUnlocked: { committedCfg, keys in
                if let obsolete = keys.obsoleteKeyToClean,
                   !isSecretKeyReferenced(committedCfg, obsolete) {
                    if case .failure(let err) = AtomicSecretFileStore.saveSecret("", for: obsolete, in: secretsURL) {
                        cleanupWarn = err.localizedDescription
                    }
                }
            }
        )

        return res.map { (committed: $0.committed, cleanupWarning: cleanupWarn) }
    }
}
