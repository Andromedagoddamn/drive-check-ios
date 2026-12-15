import Foundation
import Darwin

struct ExternalVolume {
    let device: dev_t
    let free: Int
    let name: String

    init(_ url: URL, writing: Bool) throws {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let info = try fresh.resourceValues(forKeys: [
            .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsReadOnlyKey,
            .isUbiquitousItemKey, .volumeAvailableCapacityKey, .volumeNameKey
        ])
        var home = stat()
        var selected = stat()
        guard info.volumeIsLocal == true, info.volumeIsInternal == false,
              info.isUbiquitousItem != true,
              !writing || (info.volumeIsReadOnly == false && info.volumeAvailableCapacity != nil),
              stat(NSHomeDirectory(), &home) == 0,
              lstat(url.path, &selected) == 0, selected.st_dev != home.st_dev,
              (selected.st_mode & S_IFMT) == S_IFDIR else { throw DiskError(EACCES) }
        device = selected.st_dev
        free = info.volumeAvailableCapacity ?? 0
        name = info.volumeName ?? url.lastPathComponent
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
                    token: StopFlag, update: @escaping (Report) -> Void) -> Report {
    var result = input
    var error: NSError?
    let coordinator = NSFileCoordinator(filePresenter: nil)
    token.register(coordinator)
    defer { token.unregister() }
    let access: (URL) -> Void = { location in
        do {
            let volume = try ExternalVolume(location, writing: !verify)
            guard verify || volume.device == device else { throw DiskError(ENODEV) }
            let engine = Engine(stopped: { token.stopped }, update: update,
                                validateDirectory: volume.validate)
            result = engine.run(input, root: location, verify: verify)
        } catch {
            result.mark(.failed, "Не удалось подтвердить внешний том. Выберите диск заново.")
        }
    }
    if token.stopped { result.mark(.cancelled); return result }
    if verify {
        coordinator.coordinate(readingItemAt: url, options: [], error: &error, byAccessor: access)
    } else {
        coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: access)
    }
    if let error { result.mark(token.stopped ? .cancelled : .failed, "Код доступа \\(error.code)") }
    return result
}
