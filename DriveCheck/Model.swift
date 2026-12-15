import SwiftUI
import UIKit

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func stop() { lock.withLock { value = true } }
    var stopped: Bool { lock.withLock { value } }
}

@MainActor
final class Model: ObservableObject {
    @Published var report: Report?
    @Published var selection: URL?
    @Published var free = 0
    @Published var full = false
    @Published var issue: String?
    @Published var history = [Report]()
    @Published var stopping = false
    private var flag = StopFlag()
    private let file = URL.applicationSupportDirectory.appending(path: "reports.json")
    private var lastSave = Date.distantPast
    var target: Int { Report.plan(free: free, full: full) }

    init() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                history = try JSONDecoder().decode([Report].self, from: Data(contentsOf: file))
                if history.first?.phase.running == true {
                    history[0].mark(.interrupted)
                    save()
                }
                report = history.first
            }
        } catch { issue = "Не удалось открыть журнал. \((error as NSError).code)" }
    }
    private func save() {
        do {
            try JSONEncoder().encode(history).write(to: file, options: .atomic)
            lastSave = Date()
        } catch { issue = "Журнал не сохранён. Код \((error as NSError).code)" }
    }
    private func receive(_ value: Report) {
        let changed = report?.phase != value.phase
        report = value
        history[0] = value
        if changed || !value.phase.running || Date().timeIntervalSince(lastSave) > 2 { save() }
        UIApplication.shared.isIdleTimerDisabled = value.phase.running
        if !value.phase.running { stopping = false }
    }
    func select(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else { issue = "Нет доступа к папке."; return }
        defer { url.stopAccessingSecurityScopedResource() }
        if let r = report, r.phase == .waiting {
            guard FileManager.default.fileExists(atPath: url.appending(path: r.folder).path) else {
                issue = "Тестовая папка не найдена. Выберите ту же папку, что и при записи."
                return
            }
            launch(r, url, verify: true)
            return
        }
        do {
            let info = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeIsReadOnlyKey, .volumeIsLocalKey, .isUbiquitousItemKey])
            guard info.volumeIsLocal != false, info.isUbiquitousItem != true, info.volumeIsReadOnly != true,
                  let bytes = info.volumeAvailableCapacity else {
                issue = "Нужен локальный накопитель с доступом на запись и известным свободным местом."
                return
            }
            selection = url
            free = bytes
        } catch { issue = "Не удалось проверить свободное место. Код \((error as NSError).code)" }
    }
    func start() {
        guard let url = selection, target > 0 else { return }
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = "\(version) (\(build)) · \(model) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
        let r = Report(device: device, full: full, target: target)
        history.insert(r, at: 0)
        launch(r, url, verify: false)
    }
    private func launch(_ input: Report, _ url: URL, verify: Bool) {
        var next = input
        guard url.startAccessingSecurityScopedResource() else {
            next.mark(.failed, "startAccessingSecurityScopedResource = false")
            receive(next)
            return
        }
        next.phase = verify ? .reading : .writing
        receive(next)
        let initial = next
        let token = StopFlag()
        flag = token
        DispatchQueue.global(qos: .userInitiated).async {
            let engine = Engine(stopped: { token.stopped }, update: { value in
                DispatchQueue.main.async { self.receive(value) }
            })
            let result = engine.run(initial, root: url, verify: verify)
            url.stopAccessingSecurityScopedResource()
            DispatchQueue.main.async { self.receive(result) }
        }
    }
    func stop() {
        if var r = report, r.phase == .waiting {
            r.mark(.cancelled)
            receive(r)
        } else { stopping = true; flag.stop() }
    }
    func reset() { selection = nil; report = nil; full = false }
}
