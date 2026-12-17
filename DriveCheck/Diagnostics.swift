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
    var started: Double?
    var ended: Double?
    var percent: Int { Int(((1 - after / before) * 100).rounded()) }
}

// Detection always uses the original time windows. Only the displayed series is reduced.
struct WriteTrace: Codable {
    var points = [WritePoint]()
    var drop: Slowdown?
    var episodes: [Slowdown]?
    var episodeCount: Int?
    var latest: Slowdown?
    var latestEvent: Slowdown? { active ?? latest ?? episodes?.last ?? drop }
    private var active: Slowdown?
    private var recent = [WritePoint]()
    private var baseline = 0.0
    private var lastTime = 0.0
    private var lastBytes = 0

    mutating func record(bytes: Int, time: Double, final: Bool = false) {
        let duration = time - lastTime
        guard duration > 0, bytes > lastBytes, duration >= 0.25 || final else { return }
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
        guard duration >= 0.25 else { return }
        recent.append(point)
        if recent.count > 6 { recent.removeFirst() }
        guard recent.count == 6 else { return }
        let rates = recent.suffix(5).map(\.rate).sorted()
        let median = rates[2]
        // A stable plateau must have at least four consistent samples.
        if var event = active {
            // End only after three consecutive samples return to at least 80%.
            if recent.suffix(3).allSatisfy({ $0.rate >= event.before * 0.8 }) {
                event.ended = recent[2].time
                if episodeCount == 1 { drop = event }
                if (episodeCount ?? 0) <= 16, let index = episodes?.indices.last { episodes?[index] = event }
                latest = event
                active = nil
                recent.removeAll(keepingCapacity: true)
                baseline = median
            }
        } else if baseline > 0, rates[3] < baseline * 0.6 {
            let start = recent.indices.dropFirst().first { recent[$0].rate < baseline * 0.6 } ?? 1
            let event = Slowdown(offset: recent[start - 1].bytes, before: baseline, after: median,
                                 started: recent[start - 1].time)
            active = event
            if drop == nil { drop = event }
            episodeCount = (episodeCount ?? 0) + 1
            if episodes == nil { episodes = [] }
            if (episodes?.count ?? 0) < 16 { episodes?.append(event) }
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
        if phase == .cancelled { return "Проверка остановлена" }
        guard phase == .passed else { return phase.displayName }
        return cacheUnavailable == true ? "Совпадение с ограничениями" : "Ошибок не обнаружено"
    }
    func location(_ offset: Int) -> String {
        guard let map else { return "@ \(offset)" }
        if let files = mediaFiles, files.indices.contains(offset / map.chunk) {
            return "DCIM/" + files[offset / map.chunk] + " + " + String(offset % map.chunk) + " Б"
        }
        return directFile == nil ? "block-\(offset / map.chunk).bin + \(offset % map.chunk) Б" : "Файл + \(offset) Б"
    }
    var analysisLog: String {
        var lines = [verdict, durationLabel]
        if let excessBytes, excessBytes > 0 { lines.append("Лишних байт: \(excessBytes)") }
        if phase == .passed { lines.append(verificationLabel) }
        if let trace { lines.append("Запись · " + trace.summary(elapsed: writeTime, running: phase == .writing)) }
        if let readTrace, !readTrace.points.isEmpty { lines.append("Чтение · " + readTrace.summary(elapsed: readTime, running: phase == .reading)) }
        if let drop = trace?.latestEvent {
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
    var hasVolumeIdentity: Bool {
        let local = directFile == nil && mediaFiles == nil
        return matchesVolume(id: local ? volumeID : fileVolumeID, size: local ? volumeSize : fileVolumeSize)
    }

    var selectionGuidance: String {
        if let directFile { return "Выберите файл «" + directFile + "»." }
        if mediaFiles != nil { return "Выберите папку DCIM, не открывая её подпапки." }
        return "Выберите папку, в которой находится «" + folder + "»."
    }

    func matchesVolume(id: String?, size: Int?) -> Bool {
        let uuid = directFile == nil && mediaFiles == nil ? volumeID : fileVolumeID
        let capacity = directFile == nil && mediaFiles == nil ? volumeSize : fileVolumeSize
        guard uuid?.isEmpty == false || (capacity ?? 0) > 0 else { return false }
        return (uuid == nil || uuid == id) && (capacity == nil || capacity == size)
    }

    func matchesFile(_ url: URL) -> Bool {
        guard let directFile else { return false }
        return url.pathComponents.suffix(3).joined(separator: "/") == directFile
    }
}

extension WriteTrace {
    func adjacentTime(to cursor: Double?, forward: Bool) -> Double? {
        let values = samples
        guard let cursor else { return forward ? values.first?.time : values.last?.time }
        guard let index = values.indices.min(by: {
            abs(values[$0].time - cursor) < abs(values[$1].time - cursor)
        }) else { return nil }
        return values[max(0, min(index + (forward ? 1 : -1), values.count - 1))].time
    }

    // Older reports may contain a zero-byte sample after fsync.
    var samples: [WritePoint] { points.filter { $0.rate > 0 } }

    var statistics: String {
        let rates = samples.map(\.rate).sorted()
        guard let low = rates.first, let high = rates.last else { return "Нет замеров" }
        let mid = (rates[(rates.count - 1) / 2] + rates[rates.count / 2]) / 2
        let spread = rates[(rates.count - 1) * 9 / 10] - rates[(rates.count - 1) / 10]
        let label = rates.count < 10 ? "" : (spread <= mid * 0.3 ? " · ровная" : " · переменная")
        return String(format: "Мин. %.1f · медиана %.1f · макс. %.1f МиБ/с", low / Double(mib), mid / Double(mib), high / Double(mib)) + label
    }

    func summary(elapsed: Double, running: Bool) -> String {
        guard let first = latestEvent else {
            if running { return "Идёт измерение" }
            return samples.count < 10 || baseline <= 0 ? "Мало данных для оценки просадки" : "Устойчивого снижения нет"
        }
        guard let start = first.started else { return "Просадка на \(first.percent)% · восстановление не измерялось" }
        let count = episodeCount ?? 1
        let duration = max(0, (first.ended ?? elapsed) - start)
        let state = first.ended != nil ? "скорость восстановилась" : running ? "снижение продолжается" : "восстановление не зафиксировано"
        let prefix = count > 1 ? "Просадок: \(count). Последняя " : "Просадка "
        return prefix + String(format: "−%d%% · %.1f с · ", first.percent, duration) + state
    }
}

extension Report {
    var startDate: Date? {
        if let startedAt { return startedAt }
        guard let timestamp = events.first?.split(separator: " ").first else { return nil }
        return try? Date(String(timestamp), strategy: .iso8601)
    }

    var shortDuration: String {
        let seconds = Int((writeTime + readTime).rounded())
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var durationLabel: String { "Время проверки " + shortDuration }

    var verificationLabel: String {
        if cacheUnavailable == true { return "Данные совпали, но кэш не отключён. Чтение с самого носителя не подтверждено." }
        return reread == true ? "Данные совпали при повторном чтении." : "Данные совпали сразу после записи. Сохранность после переподключения не проверена."
    }

    func comparison(with history: [Report]) -> String? {
        guard phase == .passed, let id = volumeID, !id.isEmpty, let size = volumeSize else { return nil }
        guard let startDate else { return nil }
        let prior = history.filter {
            $0.folder != folder && $0.volumeID == id && $0.volumeSize == size && $0.phase == .passed &&
            $0.target == target && $0.full == full && $0.reread == reread && $0.writeRate > 0 && $0.readRate > 0
        }
        let older = prior.compactMap { item -> (Date, Report)? in
            guard let date = item.startDate, date < startDate else { return nil }
            return (date, item)
        }
        guard let previous = older.max(by: { $0.0 < $1.0 })?.1 else { return nil }
        var result = String(format: "К прошлой проверке · запись %+.0f%% · чтение %+.0f%%",
                            (writeRate / previous.writeRate - 1) * 100, (readRate / previous.readRate - 1) * 100)
        if let offset = trace?.drop?.offset {
            let comparable = older.compactMap { $0.1.trace }.filter { $0.samples.count >= 10 || $0.drop != nil }
            let tolerance = max(4 * mib, offset / 10)
            let matches = comparable.filter { abs(($0.drop?.offset ?? -tolerance - 1) - offset) <= tolerance }
            if !comparable.isEmpty {
                result += "\nПросадка около \(offset / mib) МиБ в \(matches.count + 1) из \(comparable.count + 1) проверок (±\(tolerance / mib) МиБ)."
            }
        }
        return result
    }
}

// Progress counts I/O, not time or verified capacity. A full run pauses between passes.
extension Report {
    var stageBytes: Int { phase == .writing ? written : read }
    var stageFraction: Double { min(1, Double(stageBytes) / Double(max(1, target))) }
    var ioFraction: Double {
        min(1, (Double(written) + Double(read)) / (2 * Double(max(1, target))))
    }

    var stageEstimate: String {
        let writing = phase == .writing
        let elapsed = writing ? writeTime : readTime
        let rate = writing ? writeRate : readRate
        guard stageBytes < target else { return "Завершаем…" }
        guard elapsed >= 5, rate > 0 else { return "Считаем…" }
        let rates = (writing ? trace : readTrace)?.points.suffix(12).map(\.rate).sorted() ?? []
        let stable = rates.count >= 6 && rates[rates.count - 2] <= rates[1] * 1.4
        let seconds = Double(target - stageBytes) / rate
        if seconds < 60 { return "< 1 мин" }
        let step = stable || seconds < 600 ? 1.0 : 5.0
        let minutes = Int((seconds / 60 / step).rounded() * step)
        let hours = minutes / 60
        let rest = minutes % 60
        if hours == 0 { return "≈ \(rest) мин" }
        return rest == 0 ? "≈ \(hours) ч" : "≈ \(hours) ч \(rest) мин"
    }
}

extension Report {
    var recoveryAdvice: String? {
        if prefixRejected == true { return "Содержимое или имя файла изменилось. Продолжение заблокировано. Проверьте диск и сохраните важные данные." }
        switch phase {
        case .disconnected: return "Проверьте кабель и питание хаба. Подключите тот же диск."
        case .failed: return "Проверьте доступ в «Файлах» и исходную папку. Не меняйте содержимое тестовых файлов."
        case .space: return "Не хватает места для записи и резерва. Проверьте свободное место на диске."
        case .cancelled, .interrupted:
            if canRecover {
                return written == target ? "Запись сохранена. Извлеките и подключите диск заново для сверки." : "Перед продолжением проверим записанную часть."
            }
            return "Проверка прервана. Сохранённых данных недостаточно для продолжения."
        default: return nil
        }
    }
}

// A new run must have a durable record before it can create files on the drive.
enum ReportJournal {
    static func load(at url: URL) throws -> (reports: [Report], backup: URL?) {
        let data = try Data(contentsOf: url)
        do {
            return (try JSONDecoder().decode([Report].self, from: data), nil)
        } catch is DecodingError {
            let backup = url.deletingLastPathComponent().appendingPathComponent("reports-\(UUID().uuidString).backup")
            try FileManager.default.moveItem(at: url, to: backup)
            return ([], backup)
        }
    }

    static func starting(_ report: Report, in history: [Report], at url: URL) throws -> [Report] {
        var next = [report] + history
        while next.count > 100 {
            guard let index = next.indices.dropFirst().last(where: {
                let item = next[$0]
                return item.cleaned == true || (item.written == 0 && item.mediaFiles?.isEmpty != false && item.directFile == nil && !item.phase.running)
            }) else { break }
            next.remove(at: index)
        }
        try JSONEncoder().encode(next).write(to: url, options: .atomic)
        return next
    }
}
