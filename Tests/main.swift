import Foundation
let fm = FileManager.default
let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
try fm.createDirectory(at: root, withIntermediateDirectories: false)
defer { try? fm.removeItem(at: root) }
let privateFile = root.appendingPathComponent("private-name.txt")
try Data([42]).write(to: privateFile)
var engine = Engine(chunk: 2*mib, stopped: { false }, update: { _ in })
func input(_ full: Bool = true) -> Report {
    Report(device: "test", full: full, target: full ? 6*mib : 256*mib)
}
func check(_ r: Report, _ phase: Phase) throws {
    precondition(r.phase == phase, r.log)
    let url = root.appendingPathComponent("log.json")
    try JSONEncoder().encode(r).write(to: url, options: .atomic)
    let saved = try JSONDecoder().decode(Report.self, from: Data(contentsOf: url))
    var clipboard = ""
    saved.copy { clipboard = $0 }
    precondition(clipboard == r.log && !clipboard.contains(root.path) && !clipboard.contains("private-name"))
    print(phase.rawValue, r.verified, "log OK")
}
precondition(Report.plan(free: 320*mib, full: false) == 256*mib)
precondition(Report.plan(free: 319*mib, full: false) == 0)
precondition(Report.plan(free: 512*mib, full: true) == 448*mib)
let quickEngine = Engine(stopped: { false }, update: { _ in })
let initialQuick = quickEngine.run(input(false), root: root)
let quick = initialQuick.phase == .waiting ? quickEngine.run(initialQuick, root: root, verify: true) : initialQuick
try check(quick, .passed)
precondition(quick.verified == 256*mib)
let written = engine.run(input(), root: root)
try check(written, .waiting)
try check(engine.run(written, root: root, verify: true), .passed)
let dir = root.appendingPathComponent(written.folder)
try Data(contentsOf: dir.appendingPathComponent("block-2.bin")).write(to: dir.appendingPathComponent("block-0.bin"))
let damaged = engine.run(written, root: root, verify: true)
try check(damaged, .damaged)
precondition(damaged.verified >= 4*mib && damaged.verified < 5*mib && damaged.read == 6*mib && damaged.mismatches == damaged.read - damaged.verified)
try check(engine.run(written, root: root), .failed)
for (code,phase) in [(ENODEV,Phase.disconnected),(ENOSPC,.space),(EIO,.failed)] {
    var count = 0
    engine.checkIO = { count += 1; if count == 2 { throw DiskError(code) } }
    let failure = engine.run(input(), root: root)
    try check(failure, phase)
    precondition(failure.written == mib && failure.log.contains("POSIX \(code)"))
}
engine.stopped = { true }
try check(engine.run(input(), root: root), .cancelled)
let unchanged = try Data(contentsOf: privateFile)
precondition(unchanged == Data([42]))
let truncated = engineWithoutFaults()
func engineWithoutFaults() -> Engine {
    Engine(chunk: 2*mib, stopped: { false }, update: { _ in })
}
let fresh = truncated.run(input(), root: root)
let freshDir = root.appendingPathComponent(fresh.folder)
let handle = try FileHandle(forWritingTo: freshDir.appendingPathComponent("block-1.bin"))
try handle.truncate(atOffset: 1024)
try handle.close()
let short = truncated.run(fresh, root: root, verify: true)
try check(short, .damaged)
precondition(short.verified == 4*mib+1024 && short.read == 4*mib+1024)
try check(truncated.run(fresh, root: dir, verify: true), .failed)
let link = freshDir.appendingPathComponent("block-0.bin")
try fm.removeItem(at: link)
try fm.createSymbolicLink(at: link, withDestinationURL: privateFile)
try check(truncated.run(fresh, root: root, verify: true), .failed)

let sample = truncated.run(input(), root: root)
let sampleURL = root.appendingPathComponent(sample.folder).appendingPathComponent("block-0.bin")
var bytes = try Data(contentsOf: sampleURL)
bytes[17] ^= 1
bytes[mib + 9] ^= 1
try bytes.write(to: sampleURL)
let two = truncated.run(sample, root: root, verify: true)
precondition(two.phase == .damaged && two.mismatches == 2 && two.verified == sample.target - 2)
precondition(two.log.contains("@ 17,") && two.log.contains("@ 1048585,"))
var guarded = truncated
var checks = 0
guarded.validateDirectory = { _, _ in
    checks += 1
    if checks == 3 { throw DiskError(ENOSPC) }
}
let limited = guarded.run(input(), root: root)
precondition(limited.phase == .space && limited.written == 2*mib)
var cached = input(false)
cached.cacheUnavailable = true
cached.target = mib
precondition(truncated.run(cached, root: root).phase == .waiting)
var cancel = false
guarded = truncated
guarded.stopped = { cancel }
guarded.checkIO = { cancel = true }
let cancelled = guarded.run(input(), root: root)
precondition(cancelled.phase == .cancelled && cancelled.written == 0)

let directURL = root.appendingPathComponent("IMG_0001.BIN")
var direct = input(false)
direct.target = 2 * mib
var directEngine = truncated
directEngine.cacheError = { _ in nil }
let directResult = directEngine.run(direct, root: directURL, singleFile: true)
precondition(directResult.phase == .passed && directResult.verified == direct.target)
precondition(directResult.directFile?.hasSuffix("IMG_0001.BIN") == true)
let collision = truncated.run(direct, root: directURL, singleFile: true)
precondition(collision.phase == .failed && collision.written == 0)
precondition(collision.directFile == nil)
precondition(two.map?.cells[0].first == 17 && two.map?.cells[1].first == mib + 9)
precondition(short.map?.cells[2].missing == mib - 1024 && short.map?.cells[4].checked == mib)
precondition(quick.verificationLabel.contains("сразу") || quick.reread == true)
let lost = truncated.run(input(), root: root)
try fm.removeItem(at: root.appendingPathComponent(lost.folder).appendingPathComponent("block-1.bin"))
let partial = truncated.run(lost, root: root, verify: true)
precondition(partial.phase == .damaged && partial.verified == 4*mib && partial.map?.cells[3].missing == mib)
try check(partial, .damaged)
func trace(_ rates: [Int]) -> WriteTrace {
    var series = WriteTrace()
    var total = 0
    for (index, rate) in rates.enumerated() {
        total += rate * mib
        series.record(bytes: total, time: Double(index + 1))
    }
    return series
}
let steady = Array(repeating: 100, count: 10)
precondition(trace(steady + [5] + steady).drop == nil)
precondition(trace([100,100,10,10]).drop == nil)
let drop = trace(steady + [10,11,10,9,10]).drop
precondition(drop?.percent == 90 && drop?.offset == 1000*mib)
let long = trace(Array(repeating: 20, count: 10000))
precondition(long.points.count <= 240 && long.points.allSatisfy { $0.rate == Double(20*mib) } && long.drop == nil)
print("Trace, drop, collision, sparse damage and missing file OK")
var identity = input()
identity.volumeID = "card-a"
identity.volumeSize = 512*mib
precondition(identity.matchesVolume(id: "card-a", size: 512*mib))
precondition(!identity.matchesVolume(id: "card-b", size: 512*mib))
precondition(!identity.matchesVolume(id: "card-a", size: 256*mib))
precondition(Report.plan(free: 200*1024*mib, full: true) == 199*1024*mib)
let oldData = try JSONSerialization.jsonObject(with: JSONEncoder().encode(quick)) as! [String:Any]
let legacy = try JSONDecoder().decode(Report.self, from: JSONSerialization.data(withJSONObject: oldData.filter { !["map","trace","reread"].contains($0.key) }))
precondition(legacy.map == nil && legacy.trace == nil && legacy.phase == .passed)

let recovered = trace(steady + [10,10,10,10,10] + steady)
precondition(recovered.drop?.ended == 15 && recovered.drop?.started == 10)
let repeated = trace(steady + [10,10,10,10,10] + steady + [20,20,20,20,20])
precondition(repeated.episodeCount == 2 && repeated.episodes?.last?.ended == nil)
var tail = WriteTrace()
tail.record(bytes: mib, time: 0.3)
tail.record(bytes: mib, time: 0.8, final: true)
precondition(tail.points.count == 1 && tail.points[0].rate > 0)
precondition(quick.readTrace?.points.last?.bytes == quick.target)
var a = directResult
a.volumeID = "a"
a.volumeSize = 512*mib
a.trace = recovered
a.startedAt = Date(timeIntervalSince1970: 1000)
var b = a
b.startedAt = Date(timeIntervalSince1970: 900)
b.folder = input().folder
precondition(a.comparison(with: [b])?.contains("2 из 2") == true)
b.volumeID = "other"
precondition(a.comparison(with: [b]) == nil)
try removeTestData(directResult, root: directURL, stopped: { false })
precondition(!fm.fileExists(atPath: directURL.path))
try Data(repeating: 42, count: direct.target).write(to: directURL)
do {
    try removeTestData(directResult, root: directURL, stopped: { false })
    preconditionFailure("Replaced file was removed")
} catch {}
precondition(fm.fileExists(atPath: directURL.path))
let cleanRun = truncated.run(input(), root: root)
let cleanPass = truncated.run(cleanRun, root: root, verify: true)
let unrelated = root.appendingPathComponent(cleanPass.folder).appendingPathComponent("mine")
try Data([17]).write(to: unrelated)
try removeTestData(cleanPass, root: root, stopped: { false })
precondition(fm.fileExists(atPath: unrelated.path))
print("Recovery, repeated dips, final samples, comparison and cleanup OK")
precondition(!input().matchesVolume(id: nil, size: nil))
precondition(repeated.summary(elapsed: 30, running: false).contains("восстановление не зафиксировано"))
let secondURL = root.appendingPathComponent("IMG_0002.BIN")
var noCache = truncated
noCache.cacheError = { _ in EINVAL }
let pending = noCache.run(direct, root: secondURL, singleFile: true)
precondition(pending.phase == .waiting && pending.verified == direct.target)
var cancelledFile = pending
cancelledFile.mark(.cancelled)
cancelledFile.fileVolumeSize = 32 * 1024 * mib
let restoredFile = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(cancelledFile))
precondition(restoredFile.canRecover)
precondition(noCache.run(restoredFile, root: secondURL, verify: true, singleFile: true).phase == .passed)
cancelledFile.written -= 1
precondition(!cancelledFile.canRecover)
cancelledFile = restoredFile
cancelledFile.fileVolumeSize = nil
cancelledFile.fileVolumeID = nil
precondition(!cancelledFile.canRecover)
cancelledFile.fileVolumeID = ""
cancelledFile.fileVolumeSize = 0
precondition(!cancelledFile.canRecover && !cancelledFile.hasVolumeIdentity)
precondition(restoredFile.selectionGuidance.contains("IMG_0002.BIN"))
var folderHint = input()
precondition(folderHint.selectionGuidance.contains(folderHint.folder))
folderHint.mediaFiles = ["100APPLE/IMG_0001.BIN"]
precondition(folderHint.selectionGuidance.contains("DCIM") && !folderHint.selectionGuidance.contains("IMG_"))
cancelledFile = restoredFile
cancelledFile.cleaned = true
precondition(!cancelledFile.canRecover)
print("Legacy single-file recovery guards OK")
let again = noCache.run(pending, root: secondURL, verify: true, singleFile: true)
precondition(again.phase == .passed && again.reread == true && again.verdict.contains("ограничениями"))
precondition(noCache.run(pending, root: directURL, verify: true, singleFile: true).phase == .failed)
let appendHandle = try FileHandle(forWritingTo: secondURL)
try appendHandle.seekToEnd()
try appendHandle.write(contentsOf: Data([1]))
try appendHandle.close()
let longer = noCache.run(pending, root: secondURL, verify: true, singleFile: true)
precondition(longer.phase == .damaged && longer.excessBytes == 1)
var corrupt = try Data(contentsOf: secondURL)
corrupt.removeLast()
corrupt[17] ^= 1
try corrupt.write(to: secondURL)
let singleDamage = noCache.run(pending, root: secondURL, verify: true, singleFile: true)
precondition(singleDamage.phase == .damaged && singleDamage.mismatches == 1)
var unplugRead = noCache
unplugRead.checkIO = { throw DiskError(ENODEV) }
precondition(unplugRead.run(pending, root: secondURL, verify: true, singleFile: true).phase == .disconnected)
print("Cache rejection, re-read, identity, extra byte, read disconnect and latest slowdown OK")

let dcim = root.appendingPathComponent("DCIM")
precondition(compactCapacity(free: 10_342 * mib, total: 10_650 * mib) == "10.1 / 10.4 ГиБ")
precondition(compactCapacity(free: 9_960 * mib, total: 10_000 * mib) == "9.7 / 9.8 ГиБ")
precondition(compactCapacity(free: 512 * mib, total: 1024 * mib) == "0.5 / 1 ГиБ")
precondition(compactCapacity(free: 0, total: 500 * 1024 * mib) == "0 / 500 ГиБ")
precondition(compactCapacity(free: 32 * mib, total: 128 * 1024 * mib) == "<0.1 / 128 ГиБ")
let images = dcim.appendingPathComponent("100APPLE")
try fm.createDirectory(at: images, withIntermediateDirectories: true)
let photo = images.appendingPathComponent("IMG_0010.jpg")
try Data([42]).write(to: photo)
var multi = truncated
var generated = 0, released = 0
multi.nextMediaFile = {
    generated += 1
    return images.appendingPathComponent("IMG_000\(generated).bin")
}
multi.releaseMediaFile = { _ in released += 1 }
multi.mediaIdentity = { _ in ("test-volume", 128*mib) }
var plan = input()
plan.target = 5*mib
let media = multi.run(plan, root: root)
precondition(media.phase == .waiting && media.written == plan.target && media.mediaFiles?.count == 3 && released == 3)
let restored = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(media))
let verifiedMedia = truncated.run(restored, root: dcim, verify: true)
precondition(verifiedMedia.phase == .passed && verifiedMedia.verified == plan.target)
precondition(verifiedMedia.location(4*mib).contains("IMG_0003.bin"))
var badPath = media
badPath.mediaFiles?[0] = "../other.bin"
precondition(truncated.run(badPath, root: dcim, verify: true).phase == .failed)
generated = 0
let duplicate = multi.run(plan, root: root)
precondition(duplicate.phase == .failed && duplicate.mediaFiles?.isEmpty == true)
try removeTestData(verifiedMedia, root: dcim, stopped: { false })
let preserved = try fm.contentsOfDirectory(atPath: images.path)
precondition(preserved == ["IMG_0010.jpg"])
print("Full DCIM test: 3 files, final partial block, verified after reload, cleanup and collision OK")

var progressReport = input()
progressReport.phase = .writing
progressReport.written = progressReport.target / 2
precondition(progressReport.stageFraction == 0.5 && progressReport.ioFraction == 0.25)
precondition(progressReport.stageEstimate == "Считаем…")
progressReport.writeTime = 120
precondition(progressReport.stageEstimate == "≈ 2 мин")
progressReport.written = progressReport.target
progressReport.phase = .reading
precondition(progressReport.stageFraction == 0 && progressReport.ioFraction == 0.5)
progressReport.read = progressReport.target
precondition(progressReport.ioFraction == 1 && progressReport.stageEstimate == "Завершаем…")
print("Balance progress OK")
progressReport.phase = .writing
progressReport.written = progressReport.target / 2
progressReport.writeTime = 763
precondition(progressReport.stageEstimate == "≈ 15 мин")
var steadyTrace = WriteTrace()
for i in 1...8 { steadyTrace.record(bytes: i * mib, time: Double(i)) }
progressReport.trace = steadyTrace
precondition(progressReport.stageEstimate == "≈ 13 мин")
progressReport.writeTime = 8
precondition(progressReport.stageEstimate == "< 1 мин")
print("Adaptive ETA OK")

for onCamera in [false, true] {
    var writer = onCamera ? multi : truncated
    var ticks = 0
    writer.checkIO = {
        ticks += 1
        if ticks == 4 { throw DiskError(ECANCELED) }
    }
    var session = input()
    session.volumeID = "test-volume"
    let partial = writer.run(session, root: root)
    precondition(partial.canRecover && partial.written == 3*mib)
    let checkpoint = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(partial))
    let source = onCamera ? dcim : root
    var wrong = checkpoint
    wrong.seed ^= 1
    precondition(truncated.run(wrong, root: source, resume: true).phase == .failed)
    let continued = truncated.run(checkpoint, root: source, resume: true)
    precondition(continued.phase == .waiting && continued.written == session.target, continued.log)
    var earlyExit = continued
    earlyExit.map = nil
    earlyExit.mark(.interrupted)
    let reopened = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(earlyExit))
    precondition(reopened.canRecover)
    earlyExit.written -= mib
    precondition(!earlyExit.canRecover)
    let checked = truncated.run(reopened, root: source, verify: true)
    precondition(checked.phase == .passed && checked.verified == session.target)
    try removeTestData(checked, root: source, stopped: { false })
}
print("Recovered folder + DCIM, early read interruption, rejected wrong seed OK")

let retryWritten = truncated.run(input(), root: root)
let retryPassed = truncated.run(retryWritten, root: root, verify: true)
let retryDir = root.appendingPathComponent(retryPassed.folder)
let retryFirst = retryDir.appendingPathComponent("block-0.bin")
do {
    try removeTestData(retryPassed, root: root, stopped: { !fm.fileExists(atPath: retryFirst.path) })
    preconditionFailure("Interrupted cleanup was marked complete")
} catch let e as DiskError { precondition(e.code == ECANCELED) }
var retryBytes = 0
try removeTestData(retryPassed, root: root, stopped: { false }, progress: { retryBytes = $0 })
precondition(retryBytes == retryPassed.target - truncated.chunk)
precondition(!fm.fileExists(atPath: retryDir.path))
do {
    try removeTestData(verifiedMedia, root: dcim, stopped: { false })
    preconditionFailure("Empty DCIM reported as a successful cleanup")
} catch let e as DiskError { precondition(e.code == ENOENT) }
print("Cleanup retry and absent files OK")

var historical = a
historical.startedAt = nil
historical.events = ["2026-12-16T03:05:59Z Запись"]
precondition(historical.startDate != nil)
var earlier = a
earlier.folder = input().folder
earlier.startedAt = Date(timeIntervalSince1970: 910)
earlier.writeTime = a.writeTime * 2
var newer = earlier
newer.folder = input().folder
newer.startedAt = Date(timeIntervalSince1970: 1100)
var newest = newer
newest.folder = input().folder
newest.startedAt = Date(timeIntervalSince1970: 1200)
precondition(a.comparison(with: [a, newest, newer]) == nil)
precondition(a.comparison(with: [a, newest, newer, earlier]) == a.comparison(with: [earlier]))
print("Legacy timestamps and chronological comparison OK")

do {
    let journal = root.appendingPathComponent("journal.json")
    var pendingRun = input()
    pendingRun.written = pendingRun.target
    pendingRun.mark(.waiting)
    var finished = input()
    finished.mark(.passed)
    finished.cleaned = true
    let current = input()
    let saved = try ReportJournal.starting(current, in: Array(repeating: finished, count: 99) + [pendingRun], at: journal)
    precondition(saved.count == 100 && saved.last?.folder == pendingRun.folder)
    let loaded = try JSONDecoder().decode([Report].self, from: Data(contentsOf: journal))
    precondition(loaded.first?.folder == current.folder && loaded.last?.folder == pendingRun.folder)
    do {
        _ = try ReportJournal.starting(current, in: loaded, at: journal.appendingPathComponent("unwritable"))
        preconditionFailure("An unavailable journal must prevent starting")
    } catch {}
    let valid = try ReportJournal.load(at: journal)
    precondition(valid.backup == nil && valid.reports.count == 100)
    let invalid = Data("[{".utf8)
    try invalid.write(to: journal)
    let isolated = try ReportJournal.load(at: journal)
    precondition(isolated.reports.isEmpty && isolated.backup != nil)
    _ = try ReportJournal.starting(current, in: isolated.reports, at: journal)
    let original = try Data(contentsOf: isolated.backup!)
    precondition(original == invalid)
    try fm.removeItem(at: isolated.backup!)
    try fm.removeItem(at: journal)
    print("Journal preflight, retention and corrupt backup OK")
}

do {
    var series = WriteTrace()
    precondition(series.adjacentTime(to: nil, forward: true) == nil)
    series.points = [1, 2, 4, 7].map { WritePoint(time: Double($0), bytes: $0 * mib, rate: $0 == 2 ? 0 : Double(mib)) }
    precondition(series.adjacentTime(to: nil, forward: true) == 1)
    precondition(series.adjacentTime(to: nil, forward: false) == 7)
    precondition(series.adjacentTime(to: 1, forward: true) == 4)
    precondition(series.adjacentTime(to: 3.9, forward: false) == 1)
    precondition(series.adjacentTime(to: 7, forward: true) == 7)
    precondition(series.adjacentTime(to: 1, forward: false) == 1)
    print("Accessible chart traversal and bounds OK")
}

do {
    var original = input()
    original.volumeID = "short-write"
    var saved = truncated.run(original, root: root)
    let folder = root.appendingPathComponent(saved.folder)
    let offset = mib + 17
    let partial = try FileHandle(forWritingTo: folder.appendingPathComponent("block-0.bin"))
    try partial.truncate(atOffset: UInt64(offset))
    try partial.close()
    for name in try fm.contentsOfDirectory(atPath: folder.path) where name != "block-0.bin" {
        try fm.removeItem(at: folder.appendingPathComponent(name))
    }
    saved.written = offset
    saved.mark(.cancelled)
    precondition(saved.canRecover)
    let resumed = truncated.run(saved, root: root, resume: true)
    precondition(resumed.phase == .waiting && resumed.written == original.target)
    var checked = truncated.run(resumed, root: root, verify: true)
    precondition(checked.phase == .passed && checked.canReread && checked.mayHaveFiles)
    checked.cleanupStarted = true
    let reloaded = try JSONDecoder().decode(Report.self, from: JSONEncoder().encode(checked))
    precondition(!reloaded.canReread && reloaded.mayHaveFiles)
    for name in try fm.contentsOfDirectory(atPath: folder.path) {
        try fm.removeItem(at: folder.appendingPathComponent(name))
    }
    try removeTestData(reloaded, root: root, stopped: { false })
    precondition(!fm.fileExists(atPath: folder.path))
    print("Unaligned resume and cleanup state OK")
}

do {
    var session = input()
    session.volumeID = "ahead"
    var saved = truncated.run(session, root: root)
    let folder = root.appendingPathComponent(saved.folder)
    let block = folder.appendingPathComponent("block-1.bin")
    let handle = try FileHandle(forWritingTo: block)
    try handle.truncate(atOffset: 113)
    try handle.close()
    try fm.removeItem(at: folder.appendingPathComponent("block-2.bin"))
    saved.written = truncated.chunk
    saved.mark(.interrupted)
    let correct = try Data(contentsOf: block)
    let unrelated = Data(repeating: 0, count: 113)
    try unrelated.write(to: block)
    let rejected = truncated.run(saved, root: root, resume: true)
    let intact = try Data(contentsOf: block)
    precondition(rejected.prefixRejected == true && intact == unrelated)
    try correct.write(to: block)
    let restored = truncated.run(saved, root: root, resume: true)
    precondition(restored.phase == .waiting)
    var verified = truncated.run(restored, root: root, verify: true)
    precondition(verified.phase == .passed)
    var removed = 0
    do {
        try removeTestData(verified, root: root, stopped: { false },
                           onRemoval: { removed += 1 }, beforeDirectoryRemoval: { throw DiskError(EIO) })
        preconditionFailure("Journal failure must leave the session directory")
    } catch let error as DiskError { precondition(error.code == EIO) }
    precondition(removed == 3 && fm.fileExists(atPath: folder.path))
    verified.cleanupStarted = true
    try removeTestData(verified, root: root, stopped: { false })
    precondition(!fm.fileExists(atPath: folder.path))
    print("Ahead-of-journal recovery, unrelated file refusal and cleanup checkpoint OK")
}
