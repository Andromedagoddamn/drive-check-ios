import SwiftUI
import UIKit
@preconcurrency import AVFoundation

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
    @Published private(set) var rememberedPath: String?
    var selectionIsRemembered: Bool { remembered && selection != nil && selection?.path == rememberedPath }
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

    private var backgroundID: UIBackgroundTaskIdentifier = .invalid
    private var grace: Task<Void, Never>?

    func prepareForBackground() {
        guard backgroundID == .invalid, report?.phase.running == true || cleaning else { return }
        backgroundID = UIApplication.shared.beginBackgroundTask(withName: "DriveCheck") { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.backgroundID != .invalid else { return }
                self.backgrounded()
                self.endGrace()
            }
        }
    }

    func enteredBackground() {
        guard backgroundID != .invalid else { backgrounded(); return }
        guard grace == nil else { return }
        grace = Task { [weak self] in
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                let remaining = UIApplication.shared.backgroundTimeRemaining
                if remaining.isFinite && remaining <= 10 { break }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
            // Keep at least ~10 s of system allowance for outstanding I/O and the journal.
            self?.backgrounded()
        }
    }

    func endGrace() {
        grace?.cancel()
        grace = nil
        guard backgroundID != .invalid else { return }
        let id = backgroundID
        backgroundID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func backgrounded() {
        guard report?.phase.running == true || cleaning else { endGrace(); return }
        guard !backgroundStop else { return }
        backgroundStop = true
        stop()
        save()
    }

    func requestReread() {
        guard var value = report, value.canReread,
              !cleaning, !selecting, !history.isEmpty else { return }
        value.mark(.waiting, "Запрошено повторное чтение после переподключения")
        report = value // Keep the successful journal entry until reading actually starts.
    }

    var pendingReread: Bool {
        guard let r = report, r.phase == .waiting else { return false }
        return history.first(where: { $0.folder == r.folder })?.phase == .passed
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
            if remembered, let restored {
                rememberedPath = restored.path
                if !folders.contains(where: { $0.path == restored.path }) {
                    folders.append(restored)
                }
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
            rememberedPath = url.path
        } catch { issue = "Система не разрешила сохранить доступ к папке." }
    }

    func forgetSelection() {
        UserDefaults.standard.removeObject(forKey: "driveFolder")
        remembered = false
        rememberedPath = nil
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
    private var journalUnavailable = false
    private var savedMediaCount: Int?
    private var lastSave = Date.distantPast
    var target: Int { Report.plan(free: free, full: true) }

    init() {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: file.path) {
                let loaded = try ReportJournal.load(at: file)
                history = loaded.reports
                if loaded.backup != nil {
                    issue = "Не удалось прочитать старый журнал. Оригинал сохранён отдельно в приложении. Начат новый журнал. Файлы прошлых проверок на диске остались без изменений."
                }
                if let runningIndex = history.firstIndex(where: { $0.phase.running }) {
                    history[runningIndex].checkingPrefix = nil
                    history[runningIndex].mark(.interrupted)
                    save()
                    report = history[runningIndex]
                } else {
                    report = history.first
                }
            }
        } catch {
            journalUnavailable = true
            issue = "Не удалось открыть журнал. Существующие записи сохранены. Проверьте свободное место на устройстве и перезапустите DriveCheck. Код \((error as NSError).code)"
        }
    }
    @discardableResult private func save() -> Bool {
        guard !journalUnavailable else { return false }
        do {
            try JSONEncoder().encode(history).write(to: file, options: .atomic)
            savedMediaCount = report?.mediaFiles?.count ?? history.first?.mediaFiles?.count
            lastSave = Date()
            return true
        } catch {
            if report?.phase == .writing { stopping = true; flag.stop() }
            issue = "Журнал не сохранён. Проверьте свободное место на устройстве. Код \((error as NSError).code)"
            return false
        }
    }
    private func receive(_ incoming: Report) {
        guard let index = history.firstIndex(where: { $0.folder == incoming.folder }) else { return }
        var value = incoming
        if backgroundStop && !value.phase.running {
            if value.phase == .cancelled {
                value.mark(.interrupted, "Остановлено при переходе в фон")
            }
            backgroundStop = false
        }
        if !value.phase.running { value.checkingPrefix = nil }
        let changed = report?.phase != value.phase
        if changed { recordConnection("Этап: " + value.phase.displayName) }
        report = value
        history[index] = value
        if changed || value.mediaFiles?.count != savedMediaCount || !value.phase.running || Date().timeIntervalSince(lastSave) > 2 { save() }
        UIApplication.shared.isIdleTimerDisabled = value.phase.running
        if !value.phase.running { stopping = false; endGrace() }
    }
    func select(_ url: URL, recovery: Bool = false) {
        guard !selecting, report?.phase.running != true else { return }
        guard !cleaning else { return }
        let restoreClean = recovery && canRestoreCleanup
        guard !recovery || restoreClean || report?.canRecover == true else { return }
        let waiting = (recovery || report?.phase == .waiting) ? report : nil
        let resumeWrite = recovery && !restoreClean && waiting?.written != waiting?.target
        revision += 1
        let scoped = url.startAccessingSecurityScopedResource()
        selecting = true
        DispatchQueue.global(qos: .userInitiated).async {
            let probe = Result { try ExternalVolume(url, writing: waiting == nil || restoreClean || resumeWrite, file: waiting?.directFile != nil) }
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
                    guard self.report?.folder == waiting.folder, self.report?.phase == waiting.phase else { return }
                    guard waiting.matchesVolume(id: volume.uuid, size: volume.total) else {
                        self.issue = "Выбран другой том. Подключите исходный накопитель."
                        return
                    }
                    guard found else { self.issue = waiting.selectionGuidance; return }
                    self.recordConnection("Исходный том и расположение проверены")
                    if restoreClean {
                        self.cleanupURL = url
                        self.issue = "Доступ восстановлен. Нажмите «Удалить тестовые данные», чтобы начать сверку перед удалением."
                    } else {
                        self.launch(waiting, url, verify: !resumeWrite, resumeDevice: resumeWrite ? volume.device : nil)
                    }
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
        r.startedAt = Date()
        if let selection, currentID != selection.path { r.volumeID = currentID }
        r.volumeSize = current?.total
        r.driveName = current?.name
        if let storage { r.volumeID = storage.uuid?.uuidString.lowercased() }
        guard !journalUnavailable else {
            issue = "Запись не начата. Журнал недоступен. Перезапустите приложение, чтобы повторить загрузку."
            return
        }
        do {
            history = try ReportJournal.starting(r, in: history, at: file)
        } catch {
            issue = "Запись на диск не начата. Не удалось сохранить журнал. Проверьте свободное место на устройстве и повторите попытку. Код \((error as NSError).code)"
            return
        }
        cleanupURL = nil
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
    private func launch(_ input: Report, _ url: URL, verify: Bool, resumeDevice: dev_t? = nil) {
        var next = input
        let scoped = url.startAccessingSecurityScopedResource()
        next.checkingPrefix = resumeDevice == nil ? nil : 0
        next.phase = verify ? .reading : .writing
        if verify {
            next.read = 0
            next.verified = 0
            next.readTime = 0
            next.readTrace = nil
            next.mismatches = 0
            next.excessBytes = 0
            next.map = nil
        }
        let token = StopFlag()
        flag = token
        if verify { cleanupURL = nil }
        receive(next)
        let initial = next
        let device = resumeDevice ?? deviceID
        DispatchQueue.global(qos: .userInitiated).async {
            let result = coordinatedRun(initial, url: url, verify: verify, device: device, token: token, resume: resumeDevice != nil) { value in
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
        if pendingReread, let folder = report?.folder, let saved = history.first(where: { $0.folder == folder }) {
            report = saved
            return
        }
        if var r = report, r.phase == .waiting {
            r.mark(.cancelled)
            receive(r)
        } else { stopping = true; flag.stop() }
    }
    @Published private var cleanupURL: URL?
    @Published var cleaning = false
    @Published private(set) var cleanupBytes = 0
    var canRestoreCleanup: Bool {
        guard let r = report, !cleaning, cleanupURL == nil, r.phase == .passed,
              r.cleaned != true, r.verified == r.target, r.map != nil else { return false }
        return r.hasVolumeIdentity
    }

    var canClean: Bool { cleanupURL != nil && report?.phase == .passed && !cleaning }

    func clean() {
        guard canClean, let url = cleanupURL, let currentReport = report else { return }
        guard let index = history.firstIndex(where: { $0.folder == currentReport.folder }) else { return }
        var pending = currentReport
        pending.cleanupStarted = true
        pending.cleanupIssue = nil
        history[index] = pending
        guard save() else { history[index] = currentReport; return }
        report = pending
        cleanupBytes = 0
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
            var removed = false
            var recorded = false
            var reason: String?
            coordinator.coordinate(writingItemAt: url, options: [], error: &failure) { location in
                do {
                    let volume = try ExternalVolume(location, writing: true, file: currentReport.directFile != nil)
                    guard currentReport.matchesVolume(id: volume.uuid, size: volume.total) else { throw DiskError(ENODEV) }
                    try removeTestData(currentReport, root: location, stopped: { token.stopped },
                                       onRemoval: { removed = true }, beforeDirectoryRemoval: {
                        // Persist verified file removal while the session folder still exists for retries.
                        recorded = DispatchQueue.main.sync {
                            guard let idx = self.history.firstIndex(where: { $0.folder == currentReport.folder }) else { return false }
                            let previous = self.history[idx]
                            self.history[idx].cleaned = true
                            self.history[idx].mark(.passed, "Тестовые файлы удалены")
                            guard self.save() else { self.history[idx] = previous; return false }
                            return true
                        }
                        if !recorded { throw DiskError(EIO) }
                    }) { bytes in
                        DispatchQueue.main.async { self.cleanupBytes = bytes }
                    }
                    completed = true
                } catch let error as DiskError {
                    switch error.code {
                    case ECANCELED: reason = "Очистка остановлена. Можно повторить удаление оставшихся файлов."
                    case ENOENT: reason = "Файлы не найдены. Проверьте диск и папку. Если файлов больше нет, подтвердите это в результате."
                    case EINVAL: reason = "Файл изменился. Для защиты данных удаление остановлено."
                    case ENODEV, ENXIO: reason = "Подключите исходный накопитель и повторите очистку."
                    default: reason = "Не удалось очистить диск. " + error.message
                    }
                } catch { reason = error.localizedDescription }
            }
            let message = token.stopped && !completed ? "Очистка остановлена. Проверьте оставшиеся файлы." : reason ?? failure?.localizedDescription
            let success = recorded || (completed && failure == nil)
            let keepLock = removed || currentReport.cleanupStarted == true
            let folderWarning = recorded && !completed
            let retryHere = token.stopped && !success && failure == nil
            DispatchQueue.main.async {
                self.backgroundStop = false
                self.cleaning = false
                self.stopping = false
                self.cleanupURL = retryHere ? url : nil
                UIApplication.shared.isIdleTimerDisabled = false
                var updated = currentReport
                updated.cleanupStarted = keepLock
                updated.cleaned = success
                updated.cleanupIssue = success ? nil : (message ?? "Очистка не завершена. Проверьте оставшиеся файлы.")
                updated.mark(.passed, updated.cleanupIssue ?? "Тестовые файлы удалены")
                self.receive(updated)
                if folderWarning { self.issue = "Файлы удалены. Не удалось убрать рабочую папку." }
                else if let issue = updated.cleanupIssue { self.issue = issue }
            }
        }
    }

    func confirmManualCleanup() {
        guard !selecting, !cleaning, var value = report, value.mayHaveFiles,
              !value.phase.running, value.phase != .waiting,
              let index = history.firstIndex(where: { $0.folder == value.folder }) else { return }
        let prior = history[index]
        value.cleaned = true
        value.manualCleanup = true
        value.cleanupIssue = nil
        value.mark(value.phase, value.cleanupLabel)
        history[index] = value
        guard save() else { history[index] = prior; return }
        cleanupURL = nil
        report = value
    }

    func clearHistory() -> Bool {
        guard !cleaning, !selecting, report?.phase.running != true, report?.phase != .waiting else { return false }
        let previous = history
        history.removeAll()
        guard save() else { history = previous; return false }
        connectionEvents.removeAll()
        lastConnection = ""
        reset()
        return true
    }

    func reopen(_ previous: Report) {
        guard !cleaning, !selecting, report?.phase.running != true, report?.phase != .waiting,
              let restored = history.first(where: { $0.folder == previous.folder }) else { return }
        if report?.folder != previous.folder { cleanupURL = nil }
        report = restored
    }

    func reset() {
        guard !cleaning else { return }
        cleanupURL = nil
        report = nil
        searching = drives.isEmpty
        Task { await retryDiscovery() }
    }
}
