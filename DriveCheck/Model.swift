import SwiftUI
import UIKit

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    private var coordinator: NSFileCoordinator?
    func register(_ item: NSFileCoordinator) { lock.withLock { coordinator = item } }
    func unregister() { lock.withLock { coordinator = nil } }
    func stop() {
        let pending = lock.withLock { value = true; return coordinator }
        pending?.cancel()
    }
    var stopped: Bool { lock.withLock { value } }
}

@MainActor
final class Model: ObservableObject {
    @Published var report: Report?
    @Published var selection: URL?
    @Published var volumeName = ""
    @Published var selecting = false
    private var deviceID: dev_t?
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
        guard !selecting, report?.phase.running != true else { return }
        let waiting = report?.phase == .waiting ? report : nil
        if waiting == nil { selection = nil; free = 0; deviceID = nil }
        guard url.startAccessingSecurityScopedResource() else { issue = "Нет доступа к папке."; return }
        selecting = true
        DispatchQueue.global(qos: .userInitiated).async {
            let volume = try? ExternalVolume(url, writing: waiting == nil)
            let found = waiting.map { FileManager.default.fileExists(atPath: url.appending(path: $0.folder).path) } ?? true
            DispatchQueue.main.async {
                defer { url.stopAccessingSecurityScopedResource(); self.selecting = false }
                guard let volume else {
                    self.issue = "Не удалось подтвердить внешний локальный диск. Проверьте расположение и доступ."
                    return
                }
                if let waiting {
                    guard self.report?.phase == .waiting else { return }
                    guard found else { self.issue = "Выберите исходную папку на диске."; return }
                    self.launch(waiting, url, verify: true)
                } else {
                    self.selection = url
                    self.deviceID = volume.device
                    self.volumeName = volume.name
                    self.free = volume.free
                }
            }
        }
    }
    func start() {
        guard report == nil, !selecting, let url = selection, target > 0 else { return }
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
        let device = deviceID
        DispatchQueue.global(qos: .userInitiated).async {
            let result = coordinatedRun(initial, url: url, verify: verify, device: device, token: token) { value in
                DispatchQueue.main.async { self.receive(value) }
            }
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
