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
let quick = Engine(stopped: { false }, update: { _ in }).run(input(false), root: root)
try check(quick, .passed)
precondition(quick.verified == 256*mib)
let written = engine.run(input(), root: root)
try check(written, .waiting)
try check(engine.run(written, root: root, verify: true), .passed)
let dir = root.appendingPathComponent(written.folder)
try Data(contentsOf: dir.appendingPathComponent("block-2.bin")).write(to: dir.appendingPathComponent("block-0.bin"))
let damaged = engine.run(written, root: root, verify: true)
try check(damaged, .damaged)
precondition(damaged.verified == 4*mib && damaged.read == 6*mib)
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
precondition(short.verified == 2*mib && short.read == 2*mib+1024)
try check(truncated.run(fresh, root: dir, verify: true), .failed)
let link = freshDir.appendingPathComponent("block-0.bin")
try fm.removeItem(at: link)
try fm.createSymbolicLink(at: link, withDestinationURL: privateFile)
try check(truncated.run(fresh, root: root, verify: true), .failed)
