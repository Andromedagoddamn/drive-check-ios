import SwiftUI
import Darwin
import AVFoundation
import UniformTypeIdentifiers
import UIKit

@main
struct DriveCheckApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        WindowGroup { Dashboard(m: model).preferredColorScheme(.dark) }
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
    @State private var copied = false
    var body: some View {
        Button {
            report.copyToPasteboard()
            copied = true
        } label: {
            Label(copied ? "Лог скопирован" : "Скопировать лог", systemImage: copied ? "checkmark" : "doc.on.doc")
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
    @State private var confirm = false
    @State private var confirmClean = false
    @State private var confirmHistory = false
    private let accent = Color(red: 0.62, green: 0.92, blue: 0.95)
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let r = m.report { result(r) }
                    else if let url = m.selection {
                        Label(url.lastPathComponent, systemImage: "externaldrive").font(.title2.bold())
                        Text("Том: \(m.volumeName)")
                        Text("Свободно \(volume(m.free))").foregroundStyle(.secondary)
                        fullPlan
                        Button("Запомнить эту папку на устройстве") { m.rememberSelection() }
                        Button("Выбрать другую папку") { picker = true }
                    } else if let disk = m.current {
                        Label(disk.name, systemImage: "externaldrive").font(.title2.bold())
                        if disk.permissionNeeded {
                            Label("Для записи потребуется разрешение iOS", systemImage: "lock")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        fullPlan
                        Text("Запись в DCIM. После переподключения выберите папку DCIM для чтения.").font(.footnote)
                        Button("Выбрать другую папку") { picker = true }
                    } else {
                        Image(systemName: "sdcard").font(.largeTitle).foregroundStyle(accent)
                        Text("Проверить карту или диск").font(.title2.bold())
                        if !m.searching {
                            Text(m.discoveryAvailable ? "Автопоиск не нашёл диск." : "На этом устройстве автопоиск недоступен.")
                        }
                        if UIDevice.current.userInterfaceIdiom == .pad && m.acceptsFolder {
                            FolderDrop(model: m)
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
                                Label("Создать папку на флешке", systemImage: "externaldrive.badge.plus")
                            }.buttonStyle(.borderedProminent).foregroundStyle(.black)
                            Text("В окне сохранения выберите флешку в боковом меню и нажмите «Сохранить». После подключения нажмите «Старт».").font(.subheadline)
                        }
                        Button { picker = true } label: {
                            Label("Выбрать папку на диске", systemImage: "folder.badge.plus")
                        }.buttonStyle(.bordered)
                        Text("В «Файлах» откройте «Обзор» → накопитель. Если «Открыть» неактивно, создайте на диске папку DriveCheck, войдите в неё и нажмите «Открыть».").font(.subheadline)
                        Text("Если накопителя нет и в «Файлах», проверьте подключение и питание USB-хаба.").font(.footnote).foregroundStyle(.secondary)
                        if m.discoveryAvailable || m.remembered {
                            Button("Повторить поиск") { Task { await m.retryDiscovery() } }.disabled(m.searching)
                        }
                    }
                    if UIDevice.current.userInterfaceIdiom == .pad && m.acceptsFolder && (m.report != nil || m.current != nil) {
                        FolderDrop(model: m)
                    }
                    if m.report == nil {
                        if m.canRequestAccess {
                            Button("Разрешить доступ к накопителям") {
                                Task { await m.retryDiscovery(requestAccess: true) }
                            }.buttonStyle(.bordered)
                        } else if m.discoveryAvailable && m.authorization == .denied {
                            Button("Открыть настройки доступа") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                        } else if m.authorization == .restricted {
                            Text("Система ограничила доступ. Выберите папку через «Файлы».")
                        }
                        DisclosureGroup("Диагностика подключения") {
                            Text(m.connectionLog).font(.caption.monospaced()).textSelection(.enabled)
                            Button("Скопировать диагностику") {
                                UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: m.connectionLog]],
                                    options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
                            }
                        }
                    }
                    if m.remembered && m.report == nil {
                        Button("Забыть сохранённую папку") { m.forgetSelection() }.foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(22)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 24))
                .padding().frame(maxWidth: 620).frame(maxWidth: .infinity)
            }
            .navigationTitle("DriveCheck · \(buildNumber)")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Журнал", systemImage: "clock.arrow.circlepath") { history = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Помощь", systemImage: "questionmark.circle") { help = true }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack {
                    if m.cleaning {
                        ProgressView("Сверяем файлы перед удалением…")
                        Button("Остановить очистку") { m.stop() }.disabled(m.stopping)
                    } else if m.selecting { ProgressView("Проверяем расположение…") }
                    else if let r = m.report {
                        if r.phase == .waiting {
                            Button(r.mediaFiles != nil ? "Выбрать DCIM для чтения" : (r.directFile == nil ? "Выбрать папку для чтения" : "Выбрать файл для чтения")) { picker = true }
                            Button("Стоп", role: .destructive) { m.stop() }
                        } else if r.phase.running {
                            Button(m.stopping ? "Остановка…" : "Стоп", role: .destructive) { m.stop() }.disabled(m.stopping)
                        } else { Button("Новая проверка") { m.reset() } }
                    } else {
                        DriveBar(model: m, picker: $picker, confirm: $confirm)
                    }
                }.buttonStyle(DriveButton()).frame(maxWidth: 620).padding()
                    .frame(maxWidth: .infinity).background(.bar)
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { m.backgrounded() }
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
                switch result {
                case .success(let urls):
                    guard let url = urls.first else {
                        m.recordConnection("Система не вернула URL")
                        m.issue = "Не получен доступ. Попробуйте перетащить папку из «Файлов»."
                        return
                    }
                    m.recordConnection("Система вернула URL")
                    m.select(url)
                case .failure(let error):
                    m.recordConnection("Ошибка диалога · \((error as NSError).code)")
                    m.issue = error.localizedDescription
                }
            } onCancellation: {
                m.recordConnection("Системный выбор отменён")
            }
            .alert("Удалить тестовые данные?", isPresented: $confirmClean) {
                Button("Отмена", role: .cancel) {}
                Button("Удалить", role: .destructive) { m.clean() }
            } message: { Text("Каждый файл будет перечитан и сверён перед удалением. При остановке часть файлов может остаться.") }
            .alert("Диск пустой?", isPresented: $confirm) {
                Button("Отмена", role: .cancel) {}
                Button("Начать запись", role: .destructive) { m.start() }
            } message: { Text("Том «\(m.volumeName)», запись \(volume(m.target)). Будет занято почти всё свободное место. Поддельный накопитель может повредить другие файлы. Используйте пустой диск без важных данных.") }
            .alert("DriveCheck", isPresented: Binding(get: { m.issue != nil }, set: { if !$0 { m.issue = nil } })) {
                Button("OK") { m.issue = nil }
            } message: { Text(m.issue ?? "") }
            .sheet(isPresented: $history) {
                NavigationStack {
                    List(m.history, id: \.folder) { r in
                        VStack(alignment: .leading, spacing: 12) {
                            if let name = r.driveName { Text(name).bold() }
                            Text(r.log).font(.footnote.monospaced())
                            if r.trace != nil {
                                DisclosureGroup("График и карта") { DiagnosticsView(report: r) }
                            }
                            CopyLog(report: r)
                        }
                    }.navigationTitle("Журнал").toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Очистить", role: .destructive) { confirmHistory = true }
                                .disabled(m.history.isEmpty || m.cleaning || m.selecting || m.report?.phase.running == true || m.report?.phase == .waiting)
                        }
                        ToolbarItem(placement: .confirmationAction) { Button("Готово") { history = false } }
                    }
                    .alert("Удалить историю проверок?", isPresented: $confirmHistory) {
                        Button("Отмена", role: .cancel) {}
                        Button("Удалить", role: .destructive) { m.clearHistory(); history = false }
                    } message: { Text("Файлы на диске останутся. Кнопка их очистки доступна только до закрытия результата.") }
                }
            }
            .sheet(isPresented: $help) {
                NavigationStack {
                    List {
                        Text("Если диска нет в «Обзоре», проверьте кабель, питание и доступ в приложении «Файлы». Выбирайте сам накопитель или папку на нём, без облачных хранилищ.")
                        Text("Во время теста держите DriveCheck открытым. Скорость включает обработку данных. Полный тест проверяет только записанную область.")
                        Text("Просадка отмечается, если четыре из пяти замеров ниже 60% устойчивой скорости. Причиной могут быть кэш, нагрев или подключение. Карта показывает смещения в тестовых файлах, а не физические секторы.")
                        Text("После успешного теста очистка доступна до закрытия результата. Если iOS запретит удаление, удалите только созданные тестом файлы через «Файлы».")
                    }.navigationTitle("Как проверить диск").toolbar { Button("Готово") { help = false } }
                }.presentationDetents([.medium, .large])
            }
        }.tint(accent)
    }

    @ViewBuilder private var fullPlan: some View {
        if m.target > 0 {
            Text("Полная проверка · " + volume(m.target)).font(.headline)
            Text("Свободный резерв · " + volume(m.free - m.target)).foregroundStyle(.secondary)
            Text("Запишем и сверим доступное место. Это может занять несколько часов. Оставьте приложение открытым и подключите питание. Используйте пустой диск без важных данных.").font(.subheadline)
        } else {
            Text("Недостаточно места или нет доступа к ёмкости диска.")
        }
    }

    @ViewBuilder func result(_ r: Report) -> some View {
        if let name = r.driveName {
            Label(name, systemImage: "externaldrive").font(.headline)
            if let size = r.volumeSize, size > 0 { Text(volume(size)).foregroundStyle(.secondary) }
        }
        Text(r.verdict).font(.title2.bold())
        if r.phase == .passed { Text(r.verificationLabel).font(.subheadline) }
        Text(r.durationLabel).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
        if let comparison = r.comparison(with: m.history) {
            Text(comparison).font(.subheadline).foregroundStyle(.cyan)
        }
        if r.phase.running {
            let writing = r.phase == .writing
            let count = writing ? r.written : r.read
            let rate = writing ? r.writeRate : r.readRate
            ProgressView(value: Double(count), total: Double(r.target))
            Text("\(volume(count)) из \(volume(r.target)) · \(Int(Double(count) / Double(r.target) * 100))%")
            Text(rate > 0 ? "До конца этапа ≈ \(Duration.seconds(Double(r.target-count)/rate).formatted(.time(pattern: .hourMinuteSecond)))" : "Оцениваем время…")
            Text(m.stopping ? "Ждём завершения операции диска. Не отключайте его." : "Оставьте приложение открытым.").foregroundStyle(.secondary)
        }
        if r.phase == .waiting {
            Text("Безопасно извлеките диск в «Файлах» и подключите снова. " + (r.mediaFiles != nil ? "Выберите папку DCIM на этом диске." : (r.directFile == nil ? "Выберите исходную папку." : "Выберите указанный ниже файл в DCIM.")))
            Text("Повторное чтение начнётся с нуля, без новой записи.").font(.footnote)
        }
        DiagnosticsView(report: r).id(r.folder)
        LabeledContent("Записано", value: volume(r.written))
        LabeledContent("Прочитано", value: volume(r.read))
        LabeledContent("Проверено", value: volume(r.verified)).bold()
        LabeledContent("Запись", value: speed(r.writeRate))
        LabeledContent("Чтение", value: speed(r.readRate))
        if let extra = r.excessBytes, extra > 0 { Text("Лишних байт в файлах: \(extra)").foregroundStyle(.orange) }
        if r.phase == .interrupted { Text("Проверка прервана. Перед новой проверкой проверьте оставшиеся файлы.") }
        if let count = r.mismatches, count > 0 {
            Text("Обнаружены отличия: \(count) байт").foregroundStyle(.orange)
        }
        if r.cacheUnavailable == true {
            Text("Не удалось отключить кэш. Скорость может быть завышена.").foregroundStyle(.orange)
        }
        if !r.full { Text("Быстрый тест не подтверждает полную ёмкость.") }
        if !r.phase.running {
            if r.phase == .failed || r.phase == .space || r.phase == .disconnected {
                Text(r.events.last ?? "").font(.footnote)
            }
            if r.phase == .damaged { Text("Данные не совпали с записанными. Причина может быть в носителе или подключении.") }
            if r.full && r.phase == .passed { Text("Подтверждена только проверенная область диска.") }
            if r.cleaned == true {
                Label("Тестовые файлы удалены", systemImage: "checkmark.circle")
            } else if let files = r.mediaFiles, !files.isEmpty {
                DisclosureGroup("Файлы в DCIM · \(files.count)") {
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
            if r.phase == .passed && r.cleaned != true && !m.cleaning &&
                (r.directFile == nil || r.fileVolumeID != nil || r.fileVolumeSize != nil) {
                Button("Перепроверить после переподключения") { m.requestReread() }
            }
            if m.canClean {
                Button("Удалить тестовые данные", role: .destructive) { confirmClean = true }
            }
            CopyLog(report: r)
        }
    }
}
struct DriveButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.headline).frame(maxWidth: .infinity).padding()
            .foregroundStyle(.black).background(configuration.role == .destructive ? Color.red : Color(red: 0.62, green: 0.92, blue: 0.95), in: Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
