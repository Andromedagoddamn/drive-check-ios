import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

let mib = 1 << 20
enum Phase: String, Codable {
    case writing = "Запись", waiting = "Переподключение", reading = "Чтение"
    case passed = "Проверка пройдена", damaged = "Данные повреждены"
    case disconnected = "Связь с диском потеряна", space = "Не хватает места"
    case cancelled = "Тест остановлен", failed = "Ошибка доступа или ввода-вывода"
    case interrupted = "Приложение было закрыто"
    var running: Bool { self == .writing || self == .reading }
}

struct Report: Codable {
    var device: String
    var full: Bool
    var target: Int
    var folder = "DriveCheck-" + UUID().uuidString
    var seed = UInt64.random(in: .min ... .max)
    var phase = Phase.writing
    var written = 0, read = 0, verified = 0
    var writeTime = 0.0, readTime = 0.0
    var readTrace: WriteTrace?
    var driveName: String?
    var cleaned: Bool?
    var trace: WriteTrace?
    var map: BlockMap?
    var reread: Bool?
    var volumeID: String?
    var volumeSize: Int?
    var mediaFiles: [String]?
    var directFile: String?
    var mismatches: Int?
    var excessBytes: Int?
    var fileVolumeID: String?
    var fileVolumeSize: Int?
    var cacheUnavailable: Bool?
    var events = [String]()
    var writeRate: Double { Double(written) / max(writeTime, 0.001) }
    var readRate: Double { Double(read) / max(readTime, 0.001) }
    mutating func mark(_ next: Phase, _ reason: String = "") {
        phase = next
        events.append("\(ISO8601DateFormatter().string(from: Date())) \(next.rawValue) \(reason)")
    }
    var log: String {
        """
        DriveCheck \(device)
        \(analysisLog)
        \(full ? "Полный" : "Быстрый") · план \(target) байт
        \(events.joined(separator: "\n"))
        Записано \(written) · прочитано \(read) · проверено \(verified) байт
        Несовпавших байт: \(mismatches.map { String($0) } ?? "нет точного подсчёта")
        Запись \(speed(writeRate)) · чтение \(speed(readRate))
        """
    }
    func copy(to sink: (String) -> Void) { sink(log) }
    static func plan(free: Int, full: Bool) -> Int {
        guard free > 0 else { return 0 }
        let reserve = full ? min(1024 * mib, max(64 * mib, free / 100)) : 64 * mib
        let available = max(0, free - reserve)
        return full ? available / mib * mib : (available >= 256 * mib ? 256 * mib : 0)
    }
}
func speed(_ bytes: Double) -> String { String(format: "%.1f МиБ/с", bytes / Double(mib)) }

struct DiskError: Error {
    let code: Int32
    init(_ code: Int32 = errno) { self.code = code }
    var phase: Phase {
        switch code {
        case ENOSPC, EDQUOT: return .space
        case ENODEV, ENXIO, ESTALE, ENOTCONN: return .disconnected
        case ECANCELED: return .cancelled
        default: return .failed
        }
    }
    var message: String { "POSIX \(code) \(String(cString: strerror(code)))" }
}

// SplitMix64 finalizer is bijective. Each word depends on its absolute
// position across all files, so wrapping onto an earlier block is visible.
private func pattern(_ buffer: UnsafeMutableRawBufferPointer, seed: UInt64, offset: Int) {
    let words = buffer.bindMemory(to: UInt64.self)
    var x = seed &+ UInt64(offset / 8) &* 0x9e3779b97f4a7c15
    for i in words.indices {
        x &+= 0x9e3779b97f4a7c15
        var z = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
        words[i] = (z ^ (z >> 31)).littleEndian
    }
}

struct Engine {
    var chunk = 256 * mib
    var stopped: () -> Bool
    var update: (Report) -> Void
    var validateDirectory: (Int32, Int) throws -> Void = { _, _ in }
    var nextMediaFile: (() throws -> URL)?
    var releaseMediaFile: (URL) -> Void = { _ in }
    var mediaIdentity: (URL) throws -> (String?, Int?) = { _ in (nil, nil) }
    var cacheError: (Int32) -> Int32? = { fd in
        #if !os(Linux)
        if fcntl(fd, F_NOCACHE, 1) == -1 { return errno }
        #endif
        return nil
    }
    var checkIO: () throws -> Void = {}

    func run(_ initial: Report, root: URL, verify: Bool = false, singleFile: Bool = false) -> Report {
        var r = initial
        guard r.target > 0, r.target % mib == 0, chunk > 0, chunk % mib == 0,
              r.target <= Int.max - chunk, r.folder.hasPrefix("DriveCheck-"),
              UUID(uuidString: String(r.folder.dropFirst(11))) != nil else {
            r.mark(.failed, "Некорректный план проверки")
            return r
        }
        r.mismatches = 0
        r.excessBytes = 0
        r.reread = verify
        r.readTrace = WriteTrace()
        r.map = BlockMap(target: r.target, chunk: chunk)
        if !verify { r.trace = WriteTrace(); r.directFile = nil }
        if verify { r.read = 0; r.verified = 0; r.readTime = 0 }
        var start = ProcessInfo.processInfo.systemUptime
        func tick() {
            let time = ProcessInfo.processInfo.systemUptime - start
            if r.phase == .writing {
                r.writeTime = time
                let bytes = r.written; r.trace?.record(bytes: bytes, time: time)
            }
            if r.phase == .reading {
                r.readTime = time
                let bytes = r.read
                r.readTrace?.record(bytes: bytes, time: time)
            }
        }
        let expected = UnsafeMutableRawBufferPointer.allocate(byteCount: mib, alignment: 16)
        let actual = UnsafeMutableRawBufferPointer.allocate(byteCount: mib, alignment: 16)
        defer { expected.deallocate(); actual.deallocate() }
        do {
            var dir: Int32 = -1
            defer { if dir >= 0 { close(dir) } }
            if stopped() { throw DiskError(ECANCELED) }
            if nextMediaFile != nil {
                guard r.full, !verify, !singleFile else { throw DiskError(EINVAL) }
                r.mediaFiles = []
            } else if verify, let files = r.mediaFiles {
                guard files.count == (r.target - 1) / chunk + 1 else { throw DiskError(EINVAL) }
                dir = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard dir >= 0 else { throw DiskError() }
                try validateDirectory(dir, 0)
            } else if singleFile {
                guard !r.full, r.target <= chunk, !verify || r.matchesFile(root) else { throw DiskError(EINVAL) }
            } else {
                let parent = root.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
                guard parent >= 0 else { throw DiskError() }
                defer { close(parent) }
                try validateDirectory(parent, verify ? 0 : r.target)
                if !verify && mkdirat(parent, r.folder, 0o700) != 0 { throw DiskError() }
                dir = openat(parent, r.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                guard dir >= 0 else { throw DiskError() }
            }
            for writing in (verify ? [false] : [true, false]) {
                start = ProcessInfo.processInfo.systemUptime
                r.mark(writing ? .writing : .reading, verify ? "Повторная сверка с начала файла" : "")
                update(r)
                var last = start
                files: for base in stride(from: 0, to: r.target, by: chunk) {
                    if stopped() { throw DiskError(ECANCELED) }
                    if writing && !singleFile && nextMediaFile == nil { try validateDirectory(dir, r.target - base) }
                    let fileEnd = min(base + chunk, r.target)
                    let name = "block-\(base / chunk).bin"
                    let flags = O_NOFOLLOW | (writing ? O_WRONLY | O_CREAT | O_EXCL : O_RDONLY | O_NONBLOCK)
                    let generated = try nextMediaFile?()
                    defer { if let generated { releaseMediaFile(generated) } }
                    var subdir: Int32 = -1
                    defer { if subdir >= 0 { close(subdir) } }
                    var fd: Int32
                    if let generated {
                        let relative = generated.pathComponents.suffix(2).joined(separator: "/")
                        guard generated.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent.uppercased() == "DCIM",
                              validMediaPath(relative) else { throw DiskError(EINVAL) }
                        fd = open(generated.path, flags, mode_t(0o600))
                        if fd >= 0 { r.mediaFiles?.append(relative) }
                    } else if let files = r.mediaFiles {
                        let (folder, leaf) = try mediaParts(files[base / chunk])
                        subdir = openat(dir, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                        fd = subdir < 0 ? -1 : openat(subdir, leaf, flags)
                    } else {
                        fd = singleFile ? open(root.path, flags, mode_t(0o600))
                                        : openat(dir, name, flags, mode_t(0o600))
                    }
                    if fd < 0 && !writing && !singleFile && errno == ENOENT {
                        try validateDirectory(dir, 0)
                        r.map?.missing(from: base, to: fileEnd)
                        continue files
                    }
                    guard fd >= 0 else { throw DiskError() }
                    defer { if fd >= 0 { close(fd) } }
                    if let generated {
                        try validateDirectory(fd, r.target - base)
                        let (id, size) = try mediaIdentity(generated)
                        if base == 0 { r.fileVolumeID = id; r.fileVolumeSize = size }
                        guard r.matchesVolume(id: id, size: size) else { throw DiskError(ENODEV) }
                        update(r)
                    }
                    if singleFile && writing {
                        r.directFile = root.pathComponents.suffix(3).joined(separator: "/")
                        try validateDirectory(fd, r.target)
                    }
                    if !writing {
                        var info = stat()
                        guard fstat(fd, &info) == 0 else { throw DiskError() }
                        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw DiskError(EINVAL) }
                    }
                    if let code = cacheError(fd), r.cacheUnavailable != true {
                        r.cacheUnavailable = true
                        r.mark(r.phase, "Кэш не отключён, POSIX \(code). Скорость может быть завышена.")
                        if !writing && !verify && !singleFile {
                            r.read = 0
                            r.verified = 0
                            r.readTime = 0
                            r.mark(.waiting, "Нужно повторное чтение после извлечения")
                            return r
                        }
                    }
                    for pos in stride(from: base, to: fileEnd, by: mib) {
                        if stopped() { throw DiskError(ECANCELED) }
                        try checkIO()
                        pattern(expected, seed: r.seed, offset: pos)
                        var done = 0
                        while done < mib {
                            if stopped() { throw DiskError(ECANCELED) }
                            let n = writing ? write(fd, expected.baseAddress! + done, mib - done)
                                            : read(fd, actual.baseAddress! + done, mib - done)
                            if n < 0 && errno == EINTR { continue }
                            if n < 0 { throw DiskError() }
                            if n == 0 {
                                if writing { throw DiskError(EIO) }
                                if r.events.count < 32 { r.mark(.reading, "EOF @ \(pos + done)") }
                                break
                            }
                            done += n
                            if writing { r.written += n } else { r.read += n }
                        }
                        if !writing {
                            if memcmp(expected.baseAddress!, actual.baseAddress!, done) == 0 {
                                r.verified += done
                                r.map?.record(at: pos, length: done)
                            } else {
                                var count = 0
                                var first = 0
                                var final = 0
                                for i in 0..<done where expected[i] != actual[i] {
                                    if count == 0 { first = pos + i }
                                    final = pos + i
                                    count += 1
                                }
                                r.verified += done - count
                                r.map?.record(at: pos, length: done, wrong: count, first: first, last: final)
                                r.mismatches = (r.mismatches ?? 0) + count
                                if r.events.count < 32 {
                                    r.mark(.reading, "Первое отличие @ \(first), в блоке \(count) байт")
                                } else if r.events.count == 32 {
                                    r.mark(.reading, "Дальше только суммарный подсчёт")
                                }
                            }
                        }
                        if done < mib {
                            r.map?.missing(from: pos + done, to: fileEnd)
                            break
                        }
                        let now = ProcessInfo.processInfo.systemUptime
                        if now - last >= 0.25 { tick(); update(r); last = now }
                    }
                    if !writing {
                        var finalInfo = stat()
                        guard fstat(fd, &finalInfo) == 0 else { throw DiskError() }
                        let expectedSize = fileEnd - base
                        if finalInfo.st_size > expectedSize {
                            let extra = Int(finalInfo.st_size) - expectedSize
                            let sum = (r.excessBytes ?? 0).addingReportingOverflow(extra)
                            r.excessBytes = sum.overflow ? Int.max : sum.partialValue
                            if r.events.count < 32 { r.mark(.reading, "Лишние байты @ \(fileEnd): \(extra)") }
                        } else if finalInfo.st_size < expectedSize && r.read >= fileEnd {
                            r.mark(.damaged, "Размер изменён при чтении")
                            return r
                        }
                    }
                    if writing && fsync(fd) != 0 { throw DiskError() }
                    let result = close(fd)
                    fd = -1
                    if result != 0 { throw DiskError() }
                }
                tick()
                if writing {
                    let bytes = r.written, elapsed = r.writeTime
                    r.trace?.record(bytes: bytes, time: elapsed, final: true)
                    update(r)
                } else {
                    let bytes = r.read, elapsed = r.readTime
                    r.readTrace?.record(bytes: bytes, time: elapsed, final: true)
                }
                if stopped() { throw DiskError(ECANCELED) }
                if writing && !singleFile && (r.full || r.cacheUnavailable == true) { r.mark(.waiting); return r }
            }
            if singleFile && !verify && r.cacheUnavailable == true && r.verified == r.target && r.excessBytes == 0 {
                r.mark(.waiting, "Кэш не отключён. Переподключите диск и выберите тестовый файл для повторного чтения.")
            } else {
                r.mark(r.verified == r.target && r.excessBytes == 0 ? .passed : .damaged)
            }
        } catch let e as DiskError {
            tick()
            let gone = root.withUnsafeFileSystemRepresentation { access($0!, F_OK) != 0 && errno == ENOENT }
            r.mark(gone && e.phase == .failed ? .disconnected : e.phase, e.message)
        } catch { r.mark(.failed) }
        return r
    }
}

// Cleanup is limited to the URL retained in memory from a successful run.
// Recheck the complete per-session pattern before unlinking each ordinary file.
func removeTestData(_ report: Report, root: URL, stopped: () -> Bool) throws {
    guard report.phase == .passed, report.verified == report.target, report.target > 0,
          report.target % mib == 0, let chunk = report.map?.chunk, chunk > 0, chunk % mib == 0,
          report.folder.hasPrefix("DriveCheck-"), report.folder.count == 47,
          UUID(uuidString: String(report.folder.dropFirst(11))) != nil else { throw DiskError(EINVAL) }
    let direct = report.directFile != nil
    var parent: Int32 = -1
    var dir: Int32 = -1
    defer {
        if dir >= 0 { close(dir) }
        if parent >= 0 { close(parent) }
    }
    if let files = report.mediaFiles {
        guard files.count == (report.target - 1) / chunk + 1 else { throw DiskError(EINVAL) }
        dir = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { throw DiskError() }
    } else if direct {
        guard report.target <= chunk, root.pathComponents.suffix(3).joined(separator: "/") == report.directFile
        else { throw DiskError(EINVAL) }
    } else {
        parent = root.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard parent >= 0 else { throw DiskError() }
        dir = openat(parent, report.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard dir >= 0 else { throw DiskError() }
    }
    let expected = UnsafeMutableRawBufferPointer.allocate(byteCount: mib, alignment: 16)
    let actual = UnsafeMutableRawBufferPointer.allocate(byteCount: mib, alignment: 16)
    defer { expected.deallocate(); actual.deallocate() }
    for base in stride(from: 0, to: report.target, by: chunk) {
        var path = direct ? root.path : "block-\(base / chunk).bin"
        var anchor = direct ? AT_FDCWD : dir
        if let files = report.mediaFiles {
            let (folder, leaf) = try mediaParts(files[base / chunk])
            anchor = openat(dir, folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard anchor >= 0 else { throw DiskError() }
            path = leaf
        }
        defer { if report.mediaFiles != nil { close(anchor) } }
        let fd = openat(anchor, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DiskError() }
        defer { close(fd) }
        let length = min(chunk, report.target - base)
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              file.st_nlink == 1, file.st_size == length else { throw DiskError(EINVAL) }
        for pos in stride(from: base, to: base + length, by: mib) {
            if stopped() { throw DiskError(ECANCELED) }
            pattern(expected, seed: report.seed, offset: pos)
            var done = 0
            while done < mib {
                let n = read(fd, actual.baseAddress! + done, mib - done)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw DiskError(EIO) }
                done += n
            }
            guard memcmp(expected.baseAddress!, actual.baseAddress!, mib) == 0 else { throw DiskError(EINVAL) }
        }
        var current = stat()
        guard fstatat(anchor, path, &current, AT_SYMLINK_NOFOLLOW) == 0,
              current.st_dev == file.st_dev, current.st_ino == file.st_ino,
              current.st_size == file.st_size, current.st_nlink == 1 else { throw DiskError(EINVAL) }
        if stopped() { throw DiskError(ECANCELED) }
        guard unlinkat(anchor, path, 0) == 0 else { throw DiskError() }
    }
    if !direct && report.mediaFiles == nil {
        var opened = stat(), named = stat()
        guard fstat(dir, &opened) == 0, fstatat(parent, report.folder, &named, AT_SYMLINK_NOFOLLOW) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { throw DiskError(EINVAL) }
        if unlinkat(parent, report.folder, AT_REMOVEDIR) != 0 && errno != ENOTEMPTY { throw DiskError() }
    }
}

private func validMediaPath(_ path: String) -> Bool {
    let parts = path.components(separatedBy: "/")
    return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
        && path.lowercased().hasSuffix(".bin")
}

private func mediaParts(_ path: String) throws -> (String, String) {
    guard validMediaPath(path) else { throw DiskError(EINVAL) }
    let parts = path.components(separatedBy: "/")
    return (parts[0], parts[1])
}
