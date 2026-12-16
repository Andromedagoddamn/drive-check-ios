import SwiftUI
import UIKit
import AVFoundation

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
    @Published var drives = [DriveChoice]()
    @Published var currentID = ""
    @Published var selecting = false
    @Published var searching = true
    @Published var discoveryAvailable = false
    @Published var authorization = AVAuthorizationStatus.notDetermined
    @Published var remembered = UserDefaults.standard.data(forKey: "driveFolder") != nil
    private var session: AVExternalStorageDeviceDiscoverySession?
    private var observation: NSKeyValueObservation?
    var current: DriveChoice? { drives.first { $0.id == currentID } }
    var selection: URL? { current?.url }
    var volumeName: String { current?.name ?? "" }
    var free: Int { current?.free ?? 0 }
    private var deviceID: dev_t? { current?.device }
    private var folders = [URL]()
    private var revision = 0

    @Published private(set) var connectionEvents = [String]()
    private var lastConnection = ""
    var canRequestAccess: Bool { discoveryAvailable && authorization == .notDetermined }
    private var backgroundStop = false

    func recordConnection(_ text: String) {
        guard lastConnection != text else { return }
        lastConnection = text
        connectionEvents.append(Date().formatted(date: .omitted, time: .standard) + " · " + text)
        if connectionEvents.count > 30 { connectionEvents.removeFirst() }
    }

    var connectionLog: String {
        let version = UIDevice.current.systemVersion
        return (["DriveCheck · " + UIDevice.current.model + " · " + version] + connectionEvents).joined(separator: "\n")
    }

    func backgrounded() {
        guard report?.phase.running == true || cleaning else { return }
        backgroundStop = true
        stop()
        save()
    }

    func requestReread() {
        guard var value = report, value.phase == .passed, value.cleaned != true,
              !cleaning, !selecting, !history.isEmpty else { return }
        cleanupURL = nil
        value.mark(.waiting, "Запрошено повторное чтение после переподключения")
        receive(value)
    }

    func observeDisks() {
        let supported = AVExternalStorageDeviceDiscoverySession.isSupported
        if supported && session == nil { session = AVExternalStorageDeviceDiscoverySession.shared }
        discoveryAvailable = supported && session != nil
        if supported { authorization = AVExternalStorageDevice.authorizationStatus }
        guard observation == nil else { return }
        observation = session?.observe(\.externalStorageDevices, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in await self?.refresh() }
        }
    }

    func retryDiscovery(requestAccess: Bool = false) async {
        guard report == nil, !selecting else { return }
        searching = true
        defer { searching = false }
        observeDisks()
        if requestAccess && canRequestAccess {
            recordConnection("Запрос разрешения")
            _ = await AVExternalStorageDevice.requestAccess()
            observeDisks()
        }
        if remembered, let data = UserDefaults.standard.data(forKey: "driveFolder") {
            let restored = await Task.detached(priority: .utility) { () -> URL? in
                var stale = false
                return try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            }.value
            if remembered, let restored, !folders.contains(where: { $0.path == restored.path }) {
                folders.append(restored)
            }
        }
        for _ in 0..<8 {
            guard !Task.isCancelled, report == nil, !selecting else { return }
            await refresh()
            if !drives.isEmpty { break }
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        }
    }

    func rememberSelection() {
        guard let url = selection else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: "driveFolder")
            remembered = true
        } catch { issue = "Система не разрешила сохранить доступ к папке." }
    }

    func forgetSelection() {
        UserDefaults.standard.removeObject(forKey: "driveFolder")
        remembered = false
    }

    func refresh() async {
        guard report == nil, !selecting else { return }
        revision += 1
        let version = revision
        let urls = folders
        let list = await Task.detached(priority: .utility) { DriveChoice.scan(urls) }.value
        guard version == revision, report == nil, !selecting else { return }
        if !list.isEmpty { searching = false }
        let status: String
        switch authorization {
        case .authorized: status = "разрешено"
        case .denied: status = "отказ"
        case .restricted: status = "ограничено"
        default: status = "не запрошено"
        }
        let auto = list.filter { $0.storage != nil }
        let unknown = auto.filter { $0.free <= 0 }.count
        let support = discoveryAvailable ? "доступен" : "недоступен"
        recordConnection("Поиск \(support) · доступ: \(status) · авто: \(auto.count) · папок: \(list.count - auto.count) · без свободного места или данных: \(unknown)")
        drives = list
        if !list.contains(where: { $0.id == currentID }) { currentID = list.first?.id ?? "" }
    }
    @Published var issue: String?
    @Published var history = [Report]()
    @Published var stopping = false
    private var flag = StopFlag()
    private let file = URL.applicationSupportDirectory.appending(path: "reports.json")
    private var lastSave = Date.distantPast
    var target: Int { Report.plan(free: free, full: true) }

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
    private func receive(_ incoming: Report) {
        guard history.first?.folder == incoming.folder else { return }
        var value = incoming
        if backgroundStop && !value.phase.running {
            if value.phase == .cancelled || value.phase == .failed {
                value.mark(.interrupted, "Остановлено при переходе в фон")
            }
            backgroundStop = false
        }
        let changed = report?.phase != value.phase
        if changed { recordConnection("Этап: " + value.phase.rawValue) }
        report = value
        history[0] = value
        if changed || !value.phase.running || Date().timeIntervalSince(lastSave) > 2 { save() }
        UIApplication.shared.isIdleTimerDisabled = value.phase.running
        if !value.phase.running { stopping = false }
    }
    func select(_ url: URL) {
        guard !selecting, report?.phase.running != true else { return }
        let waiting = report?.phase == .waiting ? report : nil
        revision += 1
        let scoped = url.startAccessingSecurityScopedResource()
        selecting = true
        DispatchQueue.global(qos: .userInitiated).async {
            let probe = Result { try ExternalVolume(url, writing: waiting == nil, file: waiting?.directFile != nil) }
            let found = waiting.map { value in
                if value.mediaFiles != nil { return url.lastPathComponent.uppercased() == "DCIM" }
                if value.directFile != nil { return value.matchesFile(url) }
                return FileManager.default.fileExists(atPath: url.appending(path: value.folder).path)
            } ?? true
            DispatchQueue.main.async {
                defer { if scoped { url.stopAccessingSecurityScopedResource() }; self.selecting = false }
                let volume: ExternalVolume
                do { volume = try probe.get() } catch {
                    self.recordConnection("Ошибка выбора · код \((error as NSError).code)")
                    self.issue = error.localizedDescription
                    return
                }
                if let waiting {
                    guard self.report?.phase == .waiting else { return }
                    guard waiting.matchesVolume(id: volume.uuid, size: volume.total) else {
                        self.issue = "Выбран другой том. Подключите исходный накопитель."
                        return
                    }
                    guard found else { self.issue = "Выберите исходный тестовый файл или папку на диске."; return }
                    self.recordConnection("Повторное чтение · том проверен")
                    self.launch(waiting, url, verify: true)
                } else {
                    self.recordConnection("Внешняя папка проверена")
                    self.folders.removeAll { $0.path == url.path }
                    self.folders.insert(url, at: 0)
                    let id = volume.uuid ?? url.path
                    self.drives.removeAll { $0.id == id || $0.device == volume.device }
                    self.drives.insert(DriveChoice(id: id, name: volume.name, free: volume.free,
                                                   url: url, device: volume.device, total: volume.total), at: 0)
                    self.currentID = id
                }
            }
        }
    }
    private var confirmedBytes = 0
    private var confirmedDrive: DriveChoice?
    func prepareStart() {
        revision += 1
        confirmedBytes = target
        confirmedDrive = current
    }

    func start() {
        defer { confirmedDrive = nil }
        guard confirmedBytes == target, let confirmedDrive, confirmedDrive.id == currentID,
              confirmedDrive.url == selection, confirmedDrive.device == deviceID else {
            issue = "Выбранный диск изменился. Проверьте его и нажмите «Старт» ещё раз."
            return
        }
        guard report == nil, !selecting, target > 0 else { return }
        if let storage = confirmedDrive.storage {
            guard storage.isConnected else { issue = "Подключите диск заново."; return }
            selecting = true
            AVExternalStorageDevice.requestAccess { granted in
                DispatchQueue.main.async {
                    self.selecting = false
                    guard granted else {
                        self.issue = "Разрешите доступ к внешним накопителям в настройках или выберите папку вручную."
                        return
                    }
                    guard storage.isConnected, self.current?.storage === storage else {
                        self.issue = "Диск отключён. Выберите его заново."
                        return
                    }
                    self.begin(storage: storage)
                }
            }
        } else if selection != nil {
            begin(storage: nil)
        }
    }

    private func begin(storage: AVExternalStorageDevice?) {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let device = "\(version) (\(build)) · \(model) · \(ProcessInfo.processInfo.operatingSystemVersionString)"
        var r = Report(device: device, full: true, target: confirmedBytes)
        if let selection, currentID != selection.path { r.volumeID = currentID }
        r.volumeSize = current?.total
        r.driveName = current?.name
        if let storage { r.volumeID = storage.uuid?.uuidString.lowercased() }
        cleanupURL = nil
        history.insert(r, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
        let initialReport = r
        if let storage {
            let token = StopFlag()
            flag = token
            receive(r)
            DispatchQueue.global(qos: .userInitiated).async {
                let result = directRun(initialReport, storage: storage, token: token) { value in
                    DispatchQueue.main.async { self.receive(value) }
                }
                DispatchQueue.main.async { self.receive(result) }
            }
        } else if let url = selection {
            launch(r, url, verify: false)
        }
    }
    private func launch(_ input: Report, _ url: URL, verify: Bool) {
        var next = input
        let scoped = url.startAccessingSecurityScopedResource()
        next.phase = verify ? .reading : .writing
        if verify { next.read = 0; next.verified = 0; next.readTime = 0; next.readTrace = nil; next.map = nil }
        receive(next)
        let initial = next
        let token = StopFlag()
        flag = token
        let device = deviceID
        DispatchQueue.global(qos: .userInitiated).async {
            let result = coordinatedRun(initial, url: url, verify: verify, device: device, token: token) { value in
                DispatchQueue.main.async { self.receive(value) }
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
            DispatchQueue.main.async {
                if result.phase == .passed { self.cleanupURL = url }
                self.receive(result)
            }
        }
    }
    func stop() {
        if var r = report, r.phase == .waiting {
            r.mark(.cancelled)
            receive(r)
        } else { stopping = true; flag.stop() }
    }
    @Published private var cleanupURL: URL?
    @Published var cleaning = false
    var canClean: Bool { cleanupURL != nil && report?.phase == .passed && !cleaning }

    func clean() {
        guard canClean, let url = cleanupURL, let currentReport = report else { return }
        cleaning = true
        let token = StopFlag()
        flag = token
        UIApplication.shared.isIdleTimerDisabled = true
        DispatchQueue.global(qos: .utility).async {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let coordinator = NSFileCoordinator(filePresenter: nil)
            token.register(coordinator)
            defer { token.unregister() }
            var failure: NSError?
            var completed = false
            coordinator.coordinate(writingItemAt: url, options: [], error: &failure) { location in
                do {
                    let volume = try ExternalVolume(location, writing: true, file: currentReport.directFile != nil)
                    guard currentReport.matchesVolume(id: volume.uuid, size: volume.total) else { return }
                    try removeTestData(currentReport, root: location, stopped: { token.stopped })
                    completed = true
                } catch { return }
            }
            let success = completed && failure == nil
            DispatchQueue.main.async {
                self.backgroundStop = false
                self.cleaning = false
                self.stopping = false
                self.cleanupURL = nil
                UIApplication.shared.isIdleTimerDisabled = false
                if success {
                    var updated = currentReport
                    updated.cleaned = true
                    self.receive(updated)
                } else {
                    self.issue = "Очистка не завершена. Проверьте оставшиеся файлы в «Файлах». Изменённые файлы не удаляются."
                }
            }
        }
    }

    func clearHistory() {
        guard !cleaning, !selecting, report?.phase.running != true, report?.phase != .waiting else { return }
        connectionEvents.removeAll()
        lastConnection = ""
        history.removeAll()
        reset()
        save()
    }

    func reset() {
        guard !cleaning else { return }
        cleanupURL = nil
        report = nil
        searching = drives.isEmpty
        Task { await retryDiscovery() }
    }
}
