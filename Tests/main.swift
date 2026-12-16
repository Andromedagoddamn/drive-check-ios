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
let directResult = truncated.run(direct, root: directURL, singleFile: true)
precondition(directResult.phase == .passed && directResult.verified == direct.target)
precondition(directResult.directFile?.hasSuffix("IMG_0001.BIN") == true)
let collision = truncated.run(direct, root: directURL, singleFile: true)
precondition(collision.phase == .failed && collision.written == 0)
precondition(collision.directFile == nil)
precondition(two.map?.cells[0].first == 17 && two.map?.cells[1].first == mib + 9)
precondition(short.map?.cells[2].missing == mib - 1024 && short.map?.cells[4].checked == mib)
precondition(quick.verdict.contains("Предварительно") || quick.reread == true)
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
