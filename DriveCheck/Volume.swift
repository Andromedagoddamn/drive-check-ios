import Foundation
import Darwin

struct ExternalVolume {
    let device: dev_t
    let free: Int
    let total: Int?
    let name: String

    let uuid: String?

    enum Problem: String, LocalizedError {
        case internalDisk = "Это внутренняя память устройства. Откройте внешний диск в разделе «Обзор»."
        case remote = "Выберите локальный USB-диск или карту памяти, а не сетевую или облачную папку."
        case locked = "Диск доступен только для чтения. Проверьте переключатель Lock на SD-карте."
        case capacity = "Не удалось определить свободное место."
        var errorDescription: String? { rawValue }
    }

    init(_ url: URL, writing: Bool, file: Bool = false) throws {
        let fd = url.withUnsafeFileSystemRepresentation { open($0!, O_RDONLY | (file ? O_NONBLOCK : O_DIRECTORY) | O_NOFOLLOW) }
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var home = stat()
        var selected = stat()
        var fs = statfs()
        guard stat(NSHomeDirectory(), &home) == 0, fstat(fd, &selected) == 0,
              fstatfs(fd, &fs) == 0 else { throw POSIXError(.EIO) }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let info = try? fresh.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsLocalKey,
            .volumeIsReadOnlyKey, .isUbiquitousItemKey, .volumeNameKey, .volumeUUIDStringKey])
        guard selected.st_dev != home.st_dev, info?.volumeIsInternal != true,
              fs.f_flags & UInt32(MNT_ROOTFS) == 0 else { throw Problem.internalDisk }
        guard fs.f_flags & UInt32(MNT_LOCAL) != 0, info?.volumeIsLocal != false,
              info?.isUbiquitousItem != true else { throw Problem.remote }
        if writing && (fs.f_flags & UInt32(MNT_RDONLY) != 0 || info?.volumeIsReadOnly == true) {
            throw Problem.locked
        }
        let bytes = UInt64(fs.f_bavail).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        guard fs.f_bsize > 0, !bytes.overflow, let capacity = Int(exactly: bytes.partialValue)
        else { throw Problem.capacity }
        device = selected.st_dev
        free = capacity
        let size = UInt64(fs.f_blocks).multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        total = size.overflow ? nil : Int(exactly: size.partialValue)
        uuid = info?.volumeUUIDString?.lowercased()
        name = info?.volumeName ?? url.lastPathComponent
    }

    func validate(_ fd: Int32, remaining: Int) throws {
        var current = stat()
        guard fstat(fd, &current) == 0, current.st_dev == device else { throw DiskError(ENODEV) }
        if remaining > 0 {
            var fs = statfs()
            guard fstatfs(fd, &fs) == 0 else { throw DiskError() }
            let size = UInt64(fs.f_bsize)
            guard size > 0, UInt64(fs.f_bavail) >=
                (UInt64(remaining) + UInt64(64 * mib) + size - 1) / size else {
                throw DiskError(ENOSPC)
            }
        }
    }
}

func coordinatedRun(_ input: Report, url: URL, verify: Bool, device: dev_t?,
                    token: StopFlag, resume: Bool = false, update: @escaping (Report) -> Void) -> Report {
    var result = input
    var error: NSError?
    let coordinator = NSFileCoordinator(filePresenter: nil)
    token.register(coordinator)
    defer { token.unregister() }
    let access: (URL) -> Void = { location in
        do {
            let single = verify && input.directFile != nil
            let volume = try ExternalVolume(location, writing: !verify, file: single)
            guard input.matchesVolume(id: volume.uuid, size: volume.total), verify || volume.device == device else { throw DiskError(ENODEV) }
            let engine = Engine(stopped: { token.stopped }, update: update,
                                validateDirectory: volume.validate)
            result = engine.run(input, root: location, verify: verify, singleFile: single, resume: resume)
        } catch {
            result.mark(.failed, error is DiskError ? "Диск изменился. Выберите папку заново." : error.localizedDescription)
        }
    }
    if token.stopped { result.mark(.cancelled); return result }
    if verify {
        coordinator.coordinate(readingItemAt: url, options: [], error: &error, byAccessor: access)
    } else {
        coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: access)
    }
    if let error, result.phase.running || result.phase == .waiting || result.phase == .passed {
        result.mark(token.stopped ? .cancelled : .failed, "Код доступа \(error.code)")
    }
    return result
}
