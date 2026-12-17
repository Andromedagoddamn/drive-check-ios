import SwiftUI
import Darwin
import AVFoundation
import UniformTypeIdentifiers
import UIKit

@main
struct DriveCheckApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup { Dashboard(m: model) }
    }
}

func volume(_ n: Int) -> String {
    n >= 1024*mib ? String(format: "%.2f ГиБ", Double(n)/Double(1024*mib)) :
    String(format: "%.1f МиБ", Double(n)/Double(mib))
}

extension Report {
    @MainActor func copyToPasteboard() {
        copy { UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: $0]], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)]) }
    }
}

struct CopyLog: View {
    let report: Report
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copyID: UUID?
    var body: some View {
        Button {
            report.copyToPasteboard()
            copyID = UUID()
        } label: {
            Label(copyID != nil ? "Отчёт скопирован" : "Скопировать отчёт", systemImage: copyID != nil ? "checkmark" : "doc.on.doc")
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: copyID != nil)
        .task(id: copyID) {
            guard copyID != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copyID = nil
        }
    }
}

struct Dashboard: View {
    @ObservedObject var m: Model
    @Environment(\.scenePhase) private var scenePhase
    private let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    @State private var picker = false
    @State private var stagingFolder: URL?
    @State private var help = false
    @State private var history = false
    @State private var historyQuery = ""
    private var filteredHistory: [Report] {
        let term = historyQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.history.filter { item in
            term.isEmpty || (item.driveName ?? "").localizedCaseInsensitiveContains(term)
                || item.verdict.localizedCaseInsensitiveContains(term)
        }.sorted { ($0.startDate ?? .distantPast) > ($1.startDate ?? .distantPast) }
    }
    private var contentKey: String {
        if let r = m.report { return r.folder + r.phase.rawValue }
        return inlineActions ? "drive-selection" : m.currentID
    }
    @State private var confirm = false
    @State private var confirmStop = false
    @State private var leaveFiles = false
    @State private var manualCleanup = false
    @State private var confirmClean = false
    @State private var confirmHistory = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.horizontalSizeClass) private var widthClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var accent: Color { DrivePalette.accent(scheme) }
    @Environment(\.verticalSizeClass) private var heightClass
    private var inlineActions: Bool { typeSize.isAccessibilitySize || heightClass == .compact }
    @State private var recovery = false
    @State private var resumeAlert = false
    var body: some View {
        NavigationStack {
            dashboardContent
            .navigationBarTitleDisplayMode(m.report?.phase.running == true ? .inline : .automatic)
            .navigationTitle("DriveCheck")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Журнал", systemImage: "clock.arrow.circlepath") { history = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Помощь", systemImage: "questionmark.circle") { help = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if !inlineActions { actionBar }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .inactive: m.prepareForBackground()
                case .active: m.endGrace()
                case .background: m.enteredBackground()
                @unknown default: break
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                if !picker && !confirm { await m.retryDiscovery() }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    if !confirm && !picker && !m.searching {
                        m.observeDisks()
                        await m.refresh()
                    }
                }
            }
            .fullScreenCover(isPresented: Binding(get: { stagingFolder != nil }, set: { if !$0 { stagingFolder = nil } })) {
                if let folder = stagingFolder {
                    FolderPicker(moveFolder: folder) { destination in
                        stagingFolder = nil
                        if let destination {
                            m.recordConnection("Получена папка через сохранение")
                            m.select(destination)
                        } else { m.recordConnection("Сохранение отменено") }
                    }.onDisappear { _ = rmdir(folder.path) }
                }
            }
            .onChange(of: picker) { _, shown in
                if shown { m.recordConnection("Вызван системный выбор") }
            }
            .fileImporter(isPresented: $picker,
                          allowedContentTypes: m.report?.directFile != nil ? [.data] : [.folder],
                          allowsMultipleSelection: false) { result in
                defer { recovery = false }
                switch result {
                case .success(let urls):
                    guard let url = urls.first else {
                        m.recordConnection("Система не вернула URL")
                        m.issue = "Не получен доступ. Попробуйте перетащить папку из «Файлов»."
                        return
                    }
                    m.recordConnection("Система вернула URL")
                    m.select(url, recovery: recovery)
                case .failure(let error):
                    m.recordConnection("Ошибка диалога · \((error as NSError).code)")
                    m.issue = error.localizedDescription
                }
            } onCancellation: {
                recovery = false
                m.recordConnection("Системный выбор отменён")
            }
            .onChange(of: m.report?.phase) { previous, next in
                confirmStop = false
                guard previous?.running == true, let next else { return }
                if UIAccessibility.isVoiceOverRunning {
                    UIAccessibility.post(notification: .announcement, argument: next == .waiting
                        ? "Запись завершена. Переподключите диск для сверки." : m.report?.verdict ?? next.rawValue)
                }
                switch next {
                case .waiting, .reading: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                case .passed: UINotificationFeedbackGenerator().notificationOccurred(.success)
                case .damaged, .disconnected, .space, .failed:
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                default: break
                }
            }
            .alert("Продолжить запись?", isPresented: $resumeAlert) {
                Button("Отмена", role: .cancel) {}
                Button("Выбрать папку") { recovery = true; picker = true }
            } message: {
                Text("Выберите исходную папку на том же пустом диске. Сначала сверим записанные данные. При совпадении запись продолжится автоматически и займёт почти всё свободное место. Не сворачивайте приложение.")
            }
            .alert("Остановить проверку?", isPresented: $confirmStop) {
                Button("Продолжить", role: .cancel) {}
                Button("Остановить", role: .destructive) {
                    if m.report?.phase.running == true || m.report?.phase == .waiting { m.stop() }
                }
            } message: { Text("Проверка останется незавершённой. Записанные файлы останутся на диске.") }
            .alert("Подтвердить удаление вручную?", isPresented: $manualCleanup) {
                Button("Отмена", role: .cancel) {}
                Button("Файлов больше нет", role: .destructive) { m.confirmManualCleanup() }
            } message: {
                Text("Сначала проверьте в «Файлах», что все данные этой проверки удалены. Изменится только журнал. Продолжение проверки и автоматическая очистка станут недоступны.")
            }
            .alert("Оставить файлы на диске?", isPresented: $leaveFiles) {
                Button("Вернуться", role: .cancel) {}
                Button("Оставить и продолжить", role: .destructive) { m.reset() }
            } message: { Text(m.report?.phase == .passed ? "Файлы останутся на диске. Для очистки откройте результат в журнале." : "Файлы останутся на накопителе. Для автоматической очистки нужна успешная сверка. Путь сохранён в журнале.") }
            .alert("Удалить тестовые данные?", isPresented: $confirmClean) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить", role: .destructive) { m.clean() }
            } message: { Text("Каждый файл будет перечитан и сверён перед удалением. При остановке часть файлов может остаться.") }
            .alert("Диск пустой?", isPresented: $confirm) {
                Button("Отмена", role: .cancel) {}
                Button("Начать запись", role: .destructive) { m.start() }
            } message: { Text("Том «\(m.volumeName)», запись \(volume(m.target)). Будет занято почти всё свободное место. Не сворачивайте приложение до окончания этапа. Поддельный накопитель может повредить другие файлы. Используйте пустой диск без важных данных.") }
            .alert("DriveCheck", isPresented: Binding(get: { m.issue != nil }, set: { if !$0 { m.issue = nil } })) {
                Button("OK") { m.issue = nil }
            } message: { Text(m.issue ?? "") }
            .sheet(isPresented: $history) {
                historySheet
            }
            .sheet(isPresented: $help) {
                helpSheet
            }
        }.tint(accent)
    }

    private var dashboardContent: some View {
        ScrollViewReader { reader in
            ScrollView {
                if inlineActions { actionBar.id("active-controls") }
                VStack(alignment: .leading, spacing: 16) {
                    if let r = m.report, r.phase.running {
                        Balance(report: r, stopping: m.stopping)
                            .transition(reduceMotion ? .identity : .opacity)
                    } else if let r = m.report {
                        result(r)
                            .transition(reduceMotion ? .identity : .opacity)
                    } else if let url = m.selection {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(url.lastPathComponent, systemImage: "externaldrive.fill").font(.title2.bold())
                            Text("Том «\(m.volumeName)» · свободно \(volume(m.free))")
                                .font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
                        }
                        fullPlan
                        if m.selectionIsRemembered {
                            Label("Папка сохранена на устройстве", systemImage: "bookmark.fill")
                                .font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                        } else {
                            Button { m.rememberSelection() } label: { Text("Запомнить эту папку на устройстве").frame(minHeight: 44).contentShape(Rectangle()) }
                        }

                    } else if let disk = m.current {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(disk.name, systemImage: "externaldrive.fill").font(.title2.bold())
                            Text(disk.capacityLabel())
                                .font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
                        }
                        if disk.permissionNeeded {
                            Label("Для записи потребуется разрешение iOS", systemImage: "lock.fill")
                                .font(.footnote.weight(.medium)).foregroundStyle(DrivePalette.warning(scheme))
                        }
                        fullPlan

                    } else {
                        if m.searching { ProgressView("Поиск накопителей…") }
                        Image(systemName: "sdcard")
                            .font(.title.weight(.semibold))
                            .foregroundStyle(accent)
                            .frame(width: 52, height: 52)
                            .background(accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 14))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Проверка накопителя").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                            Text("Запишет контрольные данные и сверит их после переподключения.")
                                .font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Label("Подключите пустой диск", systemImage: "cable.connector")
                            Label("Выберите папку на накопителе", systemImage: "folder")
                            Label("Запись, переподключение и сверка", systemImage: "checkmark.shield")
                        }.font(.subheadline)
                        Button { picker = true } label: {
                            Label("Выбрать папку на диске", systemImage: "folder.badge.plus")
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(accent).foregroundStyle(scheme == .dark ? Color.black : Color.white)
                        DisclosureGroup("Если диск не появился") {
                            VStack(alignment: .leading, spacing: 12) {
                                if !m.searching {
                                    Text(m.discoveryAvailable ? "Автопоиск не нашёл диск." : "На этом устройстве автопоиск недоступен.")
                                }
                                if !m.discoveryAvailable {
                                    Button {
                                        do {
                                            let folder = FileManager.default.temporaryDirectory
                                                .appendingPathComponent("DriveCheck-" + String(UUID().uuidString.prefix(8)), isDirectory: true)
                                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                                            stagingFolder = folder
                                        } catch { m.issue = "Не удалось создать рабочую папку." }
                                    } label: {
                                        Label("Создать папку на флешке", systemImage: "externaldrive.badge.plus").frame(minHeight: 44)
                                    }.buttonStyle(.bordered)
                                    Text("Выберите накопитель в окне сохранения. После подключения он появится в списке.").font(.subheadline)
                                }
                                Text("В «Файлах» откройте «Обзор» → накопитель. Если «Открыть» неактивно, создайте на диске папку DriveCheck, войдите в неё и выберите её.").font(.subheadline)
                                Text("Если накопителя нет и в «Файлах», проверьте кабель и питание USB-хаба.").font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                                if m.discoveryAvailable || m.remembered {
                                    Button { Task { await m.retryDiscovery() } } label: { Text("Повторить поиск").frame(minHeight: 44).contentShape(Rectangle()) }.disabled(m.searching)
                                }
                            }.padding(.top, 10)
                        }
                    }
                    if m.report == nil, m.current != nil {
                        Divider()
                        Button { picker = true } label: { Label("Другая папка", systemImage: "folder.badge.plus").frame(minHeight: 44) }
                    }
                    if UIDevice.current.userInterfaceIdiom == .pad && m.acceptsFolder {
                        FolderDrop(model: m)
                    }
                    if m.report == nil {
                        if m.current == nil { Divider() }
                        if m.canRequestAccess {
                            Button {
                                Task { await m.retryDiscovery(requestAccess: true) }
                            } label: { Text("Разрешить доступ к накопителям").frame(minHeight: 44) }.buttonStyle(.bordered)
                        } else if m.discoveryAvailable && m.authorization == .denied {
                            Button {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            } label: { Text("Открыть настройки доступа").frame(minHeight: 44) }
                        } else if m.authorization == .restricted {
                            Text("Система ограничила доступ. Выберите папку через «Файлы».")
                        }
                        DisclosureGroup("Диагностика подключения") {
                            Text(m.connectionLog).font(.caption.monospaced()).textSelection(.enabled)
                            Button {
                                UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: m.connectionLog]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                            } label: { Text("Скопировать диагностику").frame(minHeight: 44).contentShape(Rectangle()) }
                        }.font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                    }
                    if m.remembered && m.report == nil {
                        Button { m.forgetSelection() } label: { Text("Забыть сохранённую папку").frame(minHeight: 44).contentShape(Rectangle()) }.foregroundStyle(DrivePalette.detail(scheme))
                    }
                }
                .id("dashboard-top")
                .frame(maxWidth: .infinity, alignment: .leading).padding(m.report?.phase.running == true ? 0 : 22)
                .background {
                    if m.report?.phase.running != true {
                        RoundedRectangle(cornerRadius: 24)
                            .fill(LinearGradient(colors: [accent.opacity(0.10), Color(uiColor: .secondarySystemBackground)], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(RoundedRectangle(cornerRadius: 24).stroke(scheme == .dark ? .white.opacity(0.10) : .black.opacity(0.06)))
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: contentKey)
                .transaction { if reduceMotion { $0.animation = nil } }
                .padding().frame(maxWidth: widthClass == .regular ? 920 : 620).frame(maxWidth: .infinity)
            }
            .onChange(of: contentKey) { _, _ in
                reader.scrollTo(inlineActions && (m.report != nil || m.current != nil || m.cleaning) ? "active-controls" : "dashboard-top", anchor: .top)
            }
        }
    }

    @ViewBuilder private var actionBar: some View {
        if m.cleaning || m.selecting || m.report != nil || m.current != nil {
        VStack {
            if m.cleaning {
                ProgressView("Сверено перед удалением · " + volume(m.cleanupBytes))
                    .accessibilityAddTraits(.updatesFrequently)
                if m.stopping {
                    Label("Останавливаем очистку. Не отключайте диск.", systemImage: "hourglass")
                } else {
                    Button("Остановить очистку") { m.stop() }
                }
            } else if m.selecting { ProgressView("Проверяем расположение…") }
            else if let r = m.report {
                if r.phase == .waiting {
                    Button(r.mediaFiles != nil ? "Выбрать DCIM для чтения" : (r.directFile == nil ? "Выбрать папку для чтения" : "Выбрать файл для чтения")) { picker = true }
                    if m.pendingReread {
                        Button("Вернуться к результату") { m.stop() }
                    } else {
                        Button("Завершить без сверки", role: .destructive) { confirmStop = true }
                    }
                } else if r.phase.running {
                    let actions = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                    actions {
                        Text(m.stopping ? "Не отключайте диск. Ждём завершения операции." : "Оставьте приложение открытым. В фоне проверка может остановиться.")
                            .font(.footnote).foregroundStyle(DrivePalette.detail(scheme)).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button(role: .destructive) { confirmStop = true } label: {
                            Label(m.stopping ? "Остановка…" : "Остановить", systemImage: "stop.fill")
                                .font(.subheadline.bold()).frame(minHeight: 44)
                        }
                        .buttonStyle(.bordered).buttonBorderShape(.capsule).tint(DrivePalette.danger(scheme)).disabled(m.stopping)
                    }
                } else {
                    if m.canClean {
                        Button(role: .destructive) { confirmClean = true } label: { Text(r.cleanupStarted == true ? "Продолжить очистку" : "Удалить тестовые данные · " + volume(r.written)).frame(minHeight: 44) }
                            .buttonStyle(.bordered)
                    }
                    Button("Новая проверка") {
                        if r.mayHaveFiles { leaveFiles = true } else { m.reset() }
                    }
                }
            } else if m.current != nil {
                DriveBar(model: m, confirm: $confirm, onPickFolder: { picker = true })
            }
        }.buttonStyle(DriveButton()).frame(maxWidth: 620).padding()
            .frame(maxWidth: .infinity).background(.bar)
            .transaction { if reduceMotion { $0.animation = nil } }
        }
    }

    private var historySheet: some View {
        NavigationStack {
            List(filteredHistory, id: \.folder) { r in
                VStack(alignment: .leading, spacing: 12) {
                    if let name = r.driveName { Text(name).bold() }
                    if let date = r.startDate {
                        Text(date.formatted(date: .abbreviated, time: .standard))
                            .font(.subheadline.monospacedDigit()).foregroundStyle(DrivePalette.detail(scheme))
                    } else {
                        Text("Дата проверки не сохранена").font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                    }
                    Text(r.verdict).font(.headline)
                    Text(r.durationLabel).font(.subheadline)
                    if r.written > 0 {
                        Text(r.phase == .passed ? "Проверено " + volume(r.verified) : "Записано " + volume(r.written))
                            .font(.subheadline.monospacedDigit())
                    }
                    if r.cleaned == true {
                        Label(r.cleanupLabel, systemImage: "checkmark.circle").font(.footnote)
                    }
                    Button("Открыть результат") { m.reopen(r); history = false }
                        .buttonStyle(.borderless)
                        .frame(minHeight: 44).contentShape(Rectangle())
                        .disabled(m.cleaning || m.selecting || m.report?.phase.running == true || m.report?.phase == .waiting)
                    DisclosureGroup("Технический журнал") {
                        Text(r.log).font(.footnote.monospaced()).textSelection(.enabled)
                    }
                    if r.trace != nil {
                        DisclosureGroup("График и карта") { DiagnosticsView(report: r) }
                    }
                    CopyLog(report: r)
                }
            }
            .overlay {
                if m.history.isEmpty {
                    ContentUnavailableView("Проверок пока нет", systemImage: "clock",
                        description: Text("Здесь сохранятся результаты и незавершённые проверки."))
                } else if filteredHistory.isEmpty {
                    ContentUnavailableView.search(text: historyQuery)
                }
            }
            .searchable(text: $historyQuery, prompt: "Диск или результат")
            .onDisappear { historyQuery = "" }
            .navigationTitle("Журнал").toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Очистить", role: .destructive) { confirmHistory = true }
                        .disabled(m.history.isEmpty || m.cleaning || m.selecting || m.report?.phase.running == true || m.report?.phase == .waiting)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { history = false } }
            }
            .alert("Удалить историю проверок?", isPresented: $confirmHistory) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить", role: .destructive) { if m.clearHistory() { history = false } }
            } message: { Text("Файлы на диске останутся. Без журнала автоматическая сверка и очистка станут недоступны.") }
        }
    }

    private var helpSheet: some View {
        NavigationStack {
            List {
                Text("Если диска нет в «Обзоре», проверьте кабель, питание и доступ в приложении «Файлы». Выбирайте сам накопитель или папку на нём, без облачных хранилищ.")
                Text("Во время проверки держите DriveCheck открытым. Скорость включает обработку данных. Результат относится только к записанной области.")
                Text("Просадка отмечается, если четыре из пяти замеров ниже 60% устойчивой скорости. Причиной могут быть кэш, нагрев или подключение. Карта показывает смещения в тестовых файлах, а не физические секторы.")
                Text("После успешной проверки можно удалить тестовые данные. Для старой проверки откройте журнал и выберите исходную папку. Если iOS запретит удаление, удалите только файлы DriveCheck через «Файлы».")
                Section {
                    LabeledContent("Сборка", value: buildNumber)
                        .font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                }
            }.navigationTitle("Как проверить диск").toolbar { Button("Готово") { help = false } }
        }.presentationDetents([.medium, .large])
    }

    @ViewBuilder private var fullPlan: some View {
        if m.target > 0 {
            VStack(alignment: .leading, spacing: 10) {
                Text("План проверки").font(.headline).accessibilityAddTraits(.isHeader)
                LabeledContent("Запишем и сверим", value: volume(m.target))
                LabeledContent("Останется свободно", value: volume(m.free - m.target))
                if m.selection == nil && m.current != nil {
                    LabeledContent("Папка записи", value: "DCIM")
                }
                LabeledContent("Этапы", value: "Запись → сверка")
                ProgressView(value: Double(m.target), total: Double(m.free))
                    .tint(accent)
                    .accessibilityLabel("Доля свободного места для проверки")
            }.padding(14).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(scheme == .dark ? .white.opacity(0.10) : .black.opacity(0.06)))
            Label("Используйте пустой диск без важных данных.", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.bold()).foregroundStyle(DrivePalette.warning(scheme))
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(DrivePalette.warning(scheme).opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
            Label("Проверка может занять несколько часов. Подключите питание и оставьте приложение открытым.", systemImage: "bolt.fill")
                .font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
        } else {
            if m.current?.permissionNeeded == true {
                Label("Для расчёта места разрешите доступ или выберите папку вручную.", systemImage: "lock")
            } else if m.free < 0 || (m.free == 0 && (m.current?.total ?? 0) <= 0) {
                Label("Объём неизвестен. Переподключите диск или выберите папку через «Файлы».", systemImage: "questionmark.folder")
            } else {
                Label("Мало места. Для записи с резервом нужно минимум 65 МиБ. Освободите место или выберите другой диск.", systemImage: "externaldrive.badge.exclamationmark")
            }
        }
    }

    private func verdictSymbol(_ r: Report) -> (String, Color) {
        switch r.phase {
        case .passed:
            return r.cacheUnavailable == true
                ? ("info.circle.fill", DrivePalette.warning(scheme))
                : ("checkmark.circle.fill", DrivePalette.success(scheme))
        case .damaged: return ("xmark.octagon.fill", DrivePalette.danger(scheme))
        case .waiting: return ("cable.connector", accent)
        case .cancelled: return ("stop.circle.fill", DrivePalette.detail(scheme))
        default: return ("exclamationmark.triangle.fill", DrivePalette.warning(scheme))
        }
    }

    @ViewBuilder func result(_ r: Report) -> some View {
        if let name = r.driveName {
            VStack(alignment: .leading, spacing: 5) {
                Label(name, systemImage: "externaldrive").font(.headline)
                if let size = r.volumeSize, size > 0 { Text("Ёмкость " + volume(size)).font(.subheadline).foregroundStyle(DrivePalette.detail(scheme)) }
            }
        }
        if let date = r.startDate {
            Text(date.formatted(date: .abbreviated, time: .standard)).font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
        }
        let status = verdictSymbol(r)
        Label {
            Text(r.verdict).font(.title2.bold())
        } icon: {
            Image(systemName: status.0).foregroundStyle(status.1).font(.title2)
        }
        .accessibilityAddTraits(.isHeader)
        if (r.cleanupStarted == true || r.cleanupIssue != nil) && r.cleaned != true && !m.cleaning {
            Label(r.cleanupIssue ?? "Очистка прервалась. Проверьте оставшиеся файлы.", systemImage: "folder.badge.questionmark")
                .font(.subheadline)
        }
        if let advice = r.recoveryAdvice {
            Label(advice, systemImage: "exclamationmark.triangle").font(.subheadline)
        }
        if r.phase == .passed {
            VStack(alignment: .leading, spacing: 8) {
                Label("Проверено " + volume(r.verified), systemImage: r.cacheUnavailable == true ? "info.circle" : "checkmark.circle.fill")
                    .font(.headline).foregroundStyle(r.cacheUnavailable == true ? DrivePalette.warning(scheme) : DrivePalette.success(scheme))
                Text(r.verificationLabel).font(.subheadline)
                if r.full { Text("Вывод относится только к проверенной области.").font(.footnote).foregroundStyle(DrivePalette.detail(scheme)) }
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
                .overlay(RoundedRectangle(cornerRadius: 16).stroke(scheme == .dark ? .white.opacity(0.10) : .black.opacity(0.06)))
        }
        if r.phase != .waiting {
            if r.written > 0 && r.cleaned != true && r.phase != .passed {
                Label(r.canRecover ? "На диске остались тестовые файлы для продолжения или сверки." : "На диске остались тестовые файлы.", systemImage: "folder")
                    .font(.subheadline)
            }
            if !r.canRecover && !m.canRestoreCleanup || r.mediaFiles != nil { fileStatus(r) }
            if r.mayHaveFiles && !m.cleaning && !m.selecting {
                Button { manualCleanup = true } label: {
                    Text("Я удалил файлы вручную").frame(minHeight: 44).contentShape(Rectangle())
                }.font(.subheadline)
            }
        }
        if r.canRecover || m.canRestoreCleanup {
            Text(r.selectionGuidance)
                .font(.footnote).foregroundStyle(DrivePalette.detail(scheme)).textSelection(.enabled)
            Button {
                if r.canRecover && r.written < r.target { resumeAlert = true }
                else { recovery = true; picker = true }
            } label: {
                Text(m.canRestoreCleanup ? "Восстановить доступ для очистки" : r.written < r.target ? "Сверить и продолжить запись" : "Повторить чтение с начала")
                    .frame(minHeight: 44)
            }.buttonStyle(.bordered).disabled(m.selecting || m.cleaning)
        }
        if r.phase == .damaged {
            VStack(alignment: .leading, spacing: 8) {
                if let count = r.mismatches, count > 0 {
                    Text("Несовпавших байт: \(count)").font(.headline).foregroundStyle(DrivePalette.danger(scheme))
                }
                Text("Данные не совпали. Не храните здесь единственную копию важных файлов.").font(.subheadline)
            }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(DrivePalette.danger(scheme).opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
        } else if r.phase == .waiting {
            Text("Запись завершена. Для сверки переподключите диск.").font(.headline)
            reconnectSteps(r)
        }
        Text(r.durationLabel).font(.subheadline.monospacedDigit()).foregroundStyle(DrivePalette.detail(scheme))
        if let comparison = r.comparison(with: m.history) {
            Text(comparison).font(.subheadline).foregroundStyle(accent)
        }
        if r.phase == .waiting {
            DisclosureGroup("Показатели записи") {
                DiagnosticsView(report: r).id(r.folder)
                LabeledContent("Записано", value: volume(r.written))
            }
        } else {
            DisclosureGroup("Скорость, график и карта") { measurements(r).padding(.top, 12) }
        }
        if let extra = r.excessBytes, extra > 0 { Text("Лишних байт в файлах: \(extra)").foregroundStyle(DrivePalette.warning(scheme)) }
        if r.cacheUnavailable == true && r.phase != .passed {
            Text("Не удалось отключить кэш. Скорость может быть завышена.").foregroundStyle(DrivePalette.warning(scheme))
        }
        if !r.full { Text("Быстрая проверка не подтверждает полную ёмкость.") }
        if r.phase != .waiting {
            if r.phase == .failed || r.phase == .space || r.phase == .disconnected {
                DisclosureGroup("Техническая причина") { Text(r.events.last ?? "").font(.footnote).textSelection(.enabled) }
            }
            if r.canReread && !m.cleaning {
                Button { m.requestReread() } label: { Text("Перепроверить после переподключения").frame(minHeight: 44).contentShape(Rectangle()) }
            }
            CopyLog(report: r)
        }
    }

    @ViewBuilder private func reconnectSteps(_ r: Report) -> some View {
            Label("Безопасно извлеките диск в «Файлах»", systemImage: "1.circle")
            Label("Подключите этот же накопитель", systemImage: "2.circle")
            Label(r.selectionGuidance, systemImage: "3.circle").textSelection(.enabled)
            Text("Чтение начнётся с нуля. Повторно записывать данные не нужно.").font(.footnote)
        }

    @ViewBuilder private func fileStatus(_ r: Report) -> some View {
            if r.cleaned == true {
                Label(r.cleanupLabel, systemImage: "checkmark.circle")
            } else if let files = r.mediaFiles, !files.isEmpty {
                DisclosureGroup("Список записи в DCIM · \(files.count)") {
                    ScrollView {
                        LazyVStack(alignment: .leading) {
                            ForEach(files, id: \.self) { path in Text(path).font(.caption.monospaced()).textSelection(.enabled) }
                        }
                    }.frame(maxHeight: 160)
                }
            } else if let file = r.directFile {
                Text("Тестовый файл: \(file)").font(.footnote).textSelection(.enabled)
            } else if r.written > 0 {
                Text("Тестовая папка: \(r.folder)").font(.footnote).textSelection(.enabled)
            }
    }

    @ViewBuilder private func measurements(_ r: Report) -> some View {
        let columns = widthClass == .regular && !typeSize.isAccessibilitySize
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 22)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
        columns {
            VStack(alignment: .leading, spacing: 10) {
                DiagnosticsView(report: r).id(r.folder)
            }.frame(maxWidth: .infinity)
            VStack(alignment: .leading, spacing: 12) {
                LabeledContent("Записано", value: volume(r.written))
                if r.read > 0 { LabeledContent("Прочитано", value: volume(r.read)) }
                if r.phase != .passed && r.read > 0 { LabeledContent("Проверено", value: volume(r.verified)).bold() }
                LabeledContent("Запись", value: speed(r.writeRate))
                if r.read > 0 { LabeledContent("Чтение", value: speed(r.readRate)) }
            }.frame(maxWidth: .infinity)
        }
    }
}
enum DrivePalette {
    static func detail(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.79, green: 0.85, blue: 0.92) : Color(red: 0.25, green: 0.30, blue: 0.37)
    }

    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .cyan : Color(red: 0, green: 0.29, blue: 0.55)
    }
    static func success(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .mint : Color(red: 0, green: 0.35, blue: 0.25)
    }
    static func warning(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .orange : Color(red: 0.55, green: 0.21, blue: 0)
    }
    static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 1.0, green: 0.45, blue: 0.45) : Color(red: 0.68, green: 0.08, blue: 0.08)
    }
}

struct DriveButton: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).frame(maxWidth: .infinity).padding()
            .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            .background(configuration.role == .destructive ? DrivePalette.danger(scheme) : DrivePalette.accent(scheme), in: Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
