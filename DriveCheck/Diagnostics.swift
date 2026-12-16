import Foundation

struct WritePoint: Codable {
    let time: Double
    let bytes: Int
    var rate: Double
}

struct Slowdown: Codable {
    let offset: Int
    let before: Double
    let after: Double
    var percent: Int { Int(((1 - after / before) * 100).rounded()) }
}

// Detection always uses the original time windows. Only the displayed series is reduced.
struct WriteTrace: Codable {
    var points = [WritePoint]()
    var drop: Slowdown?
    private var recent = [WritePoint]()
    private var baseline = 0.0
    private var lastTime = 0.0
    private var lastBytes = 0

    mutating func record(bytes: Int, time: Double, final: Bool = false) {
        let duration = time - lastTime
        guard duration > 0, bytes >= lastBytes, duration >= 0.25 || final else { return }
        let point = WritePoint(time: time, bytes: bytes, rate: Double(bytes - lastBytes) / duration)
        if points.count >= 240 {
            // Merge pairs by elapsed time, preserving total bytes and end times.
            points = stride(from: 1, to: points.count, by: 2).map { i in
                let prior = i == 1 ? nil : points[i-2]
                var end = points[i]
                end.rate = Double(end.bytes - (prior?.bytes ?? 0)) / (end.time - (prior?.time ?? 0))
                return end
            }
        }
        points.append(point)
        defer { lastTime = time; lastBytes = bytes }
        guard drop == nil, duration >= 0.25, bytes > lastBytes else { return }
        recent.append(point)
        if recent.count > 6 { recent.removeFirst() }
        guard recent.count == 6 else { return }
        let rates = recent.suffix(5).map(\.rate).sorted()
        let median = rates[2]
        // A stable plateau must have at least four consistent samples.
        if baseline > 0, rates[3] < baseline * 0.6 {
            let start = recent.indices.dropFirst().first { recent[$0].rate < baseline * 0.6 } ?? 1
            drop = Slowdown(offset: recent[start - 1].bytes, before: baseline, after: median)
        } else if rates[3] <= rates[1] * 1.4 {
            baseline = max(baseline, median)
        }
    }
}

struct DamageCell: Codable {
    var checked = 0
    var wrong = 0
    var missing = 0
    var first: Int?
    var last: Int?
}

struct BlockMap: Codable {
    let chunk: Int
    let span: Int
    var cells: [DamageCell]

    init(target: Int, chunk: Int) {
        self.chunk = chunk
        let blocks = target / mib
        span = ((blocks - 1) / 64 + 1) * mib
        cells = Array(repeating: DamageCell(), count: (target - 1) / span + 1)
    }

    // Calls cover one aligned MiB or its readable prefix.
    mutating func record(at offset: Int, length: Int, wrong: Int = 0, first: Int? = nil, last: Int? = nil) {
        let i = offset / span
        cells[i].checked += length
        cells[i].wrong += wrong
        if let first { cells[i].first = cells[i].first ?? first }
        if let last { cells[i].last = last }
    }

    mutating func missing(from start: Int, to end: Int) {
        var offset = start
        while offset < end {
            let i = offset / span
            let length = min(end - offset, span - offset % span)
            cells[i].missing += length
            cells[i].first = cells[i].first ?? offset
            cells[i].last = offset + length - 1
            offset += length
        }
    }
}

extension Report {
    var verdict: String {
        guard phase == .passed else { return phase.rawValue }
        return reread == true ? "Повторное чтение пройдено" : "Предварительно пройдено"
    }
    func location(_ offset: Int) -> String {
        guard let map else { return "@ \(offset)" }
        return directFile == nil ? "block-\(offset / map.chunk).bin + \(offset % map.chunk) Б" : "Файл + \(offset) Б"
    }
    var analysisLog: String {
        var lines = [verdict]
        if let drop = trace?.drop {
            lines.append("Снижение на \(drop.percent)% после \(drop.offset) Б · \(speed(drop.before)) → \(speed(drop.after))")
        }
        if let map {
            for cell in map.cells {
                if let first = cell.first {
                    lines.append("\(location(first)) · отличий \(cell.wrong) Б · отсутствует \(cell.missing) Б")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension Report {
    func matchesVolume(id: String?, size: Int?) -> Bool {
        (volumeID == nil || volumeID == id) && (volumeSize == nil || volumeSize == size)
    }
}
