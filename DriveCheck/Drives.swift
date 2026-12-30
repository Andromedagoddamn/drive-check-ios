import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct DriveChoice: Identifiable {
    let id: String
    let name: String
    let free: Int
    let url: URL?
    let device: dev_t?

    var storage: AVExternalStorageDevice? = nil

    var total: Int? = nil

    var permissionNeeded: Bool {
        storage != nil && AVExternalStorageDevice.authorizationStatus != .authorized
    }

    static func compactCapacity(free: Int, total: Int) -> String {
        let gib = 1024 * mib
        guard free > 0, total > 0, total >= gib else { return volume(free) + " / " + volume(total) }
        func format(_ bytes: Int) -> String {
            let value = Double(bytes) / Double(gib)
            if value >= 99.5 { return String(format: "%.0f", value) }
            let rounded = (value * 10).rounded() / 10
            return rounded == rounded.rounded() ? String(format: "%.0f", rounded) : String(format: "%.1f", rounded)
        }
        return format(free) + " / " + format(total) + " ГиБ"
    }

    func capacityLabel(compact: Bool = false) -> String {
        guard free >= 0 else { return "Объём неизвестен" }
        let available = volume(free)
        guard let total, total > 0 else { return "Свободно " + available }
        let size = volume(total)
        guard compact else { return "Свободно " + available + " из " + size }
        return Self.compactCapacity(free: free, total: total)
    }

    static func scan(_ folders: [URL]) -> [DriveChoice] {
        var result = [DriveChoice]()
        for url in folders {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let disk = try? ExternalVolume(url, writing: true),
                  !result.contains(where: { $0.device == disk.device }) else { continue }
            result.append(DriveChoice(id: disk.uuid ?? url.path, name: disk.name,
                                      free: disk.free, url: url, device: disk.device, total: disk.total))
        }
        if AVExternalStorageDeviceDiscoverySession.isSupported,
           let session = AVExternalStorageDeviceDiscoverySession.shared {
            for disk in session.externalStorageDevices where disk.isConnected {
                let id = disk.uuid?.uuidString.lowercased() ?? String(describing: ObjectIdentifier(disk))
                guard !result.contains(where: { $0.id == id }) else { continue }
                result.append(DriveChoice(id: id, name: disk.displayName ?? "Внешний диск",
                                          free: disk.freeSize, url: nil, device: nil, storage: disk, total: disk.totalSize))
            }
        }
        return result
    }
}

struct DriveBar: View {
    @ObservedObject var model: Model
    @Binding var confirm: Bool
    var onPickFolder: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @Environment(\.dynamicTypeSize) private var typeSize

    @Environment(\.colorScheme) private var scheme
    @State private var showList = false

    private func move(_ step: Int) {
        let choices = model.drives
        guard let index = choices.firstIndex(where: { $0.id == model.currentID }),
              choices.indices.contains(index + step) else { return }
        model.currentID = choices[index + step].id
    }

    private func neighbor(_ disk: DriveChoice, step: Int) -> some View {
        let previous = step < 0
        return Button { move(step) } label: {
            VStack(spacing: 3) {
                ViewThatFits(in: .horizontal) {
                    Text(disk.name).font(.caption2.bold()).fixedSize()
                    Image(systemName: "externaldrive").font(.caption)
                }
                Image(systemName: previous ? "chevron.left" : "chevron.right")
                    .font(.caption.bold()).foregroundStyle(.tint)
            }
            .frame(width: 36, height: 48)
            .background(Color.primary.opacity(0.08), in: UnevenRoundedRectangle(
                topLeadingRadius: previous ? 3 : 13, bottomLeadingRadius: previous ? 3 : 13,
                bottomTrailingRadius: previous ? 13 : 3, topTrailingRadius: previous ? 13 : 3))
            .frame(width: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel((previous ? "Предыдущий диск, " : "Следующий диск, ") + disk.name)
    }

    private func card(_ disk: DriveChoice, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(disk.name)
                    .font(.subheadline.bold())
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
                Image(systemName: disk.permissionNeeded ? "lock.fill" : "checkmark.circle.fill")
                    .font(.caption2).foregroundStyle(disk.permissionNeeded ? DrivePalette.warning(scheme) : DrivePalette.success(scheme))
                    .accessibilityLabel(disk.permissionNeeded ? "Нужно разрешение" : "Доступ разрешён")
            }
            HStack(spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    Text(disk.capacityLabel()).fixedSize()
                    Text(disk.capacityLabel(compact: true)).lineLimit(1).minimumScaleFactor(0.9)
                }
                .font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                .accessibilityLabel(disk.capacityLabel())
                if model.drives.count > 1 {
                    Spacer(minLength: 2)
                    Text("\(index + 1)/\(model.drives.count)").monospacedDigit()
                        .font(.caption2.weight(.medium)).foregroundStyle(DrivePalette.detail(scheme)).fixedSize()
                }
            }
            if let total = disk.total, total > 0, disk.free >= 0 {
                ProgressView(value: Double(max(0, total - disk.free)), total: Double(total))
                    .progressViewStyle(.linear).controlSize(.mini)
                    .accessibilityLabel("Занято")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(Color.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .combine)
        .accessibilityAdjustableAction { direction in move(direction == .increment ? 1 : -1) }
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize || (model.drives.count > 2 && typeSize >= .xLarge) {
                VStack(spacing: 6) {
                    if let disk = model.current {
                        Text(disk.name).font(.subheadline.bold())
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.center)
                        if let index = model.drives.firstIndex(where: { $0.id == disk.id }) {
                            let prefix = model.drives.count > 1 ? "\(index + 1) из \(model.drives.count) · " : ""
                            Text(prefix + disk.capacityLabel())
                                .font(.subheadline.monospacedDigit()).foregroundStyle(DrivePalette.detail(scheme))
                                .multilineTextAlignment(.center)
                        }
                    }
                    if typeSize.isAccessibilitySize {
                        if model.drives.count > 1 { listButton }
                        startButton
                    } else {
                        HStack {
                            if model.drives.count > 1 { listButton }
                            startButton
                        }
                    }
                }
            } else {
                compactBar
            }
        }
        .sheet(isPresented: $showList) {
            NavigationStack {
                List {
                    ForEach(model.drives) { item in
                        Button {
                            model.currentID = item.id
                            showList = false
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Label(item.name, systemImage: item.id == model.currentID ? "checkmark.circle.fill" : "externaldrive")
                                    .font(.headline).fixedSize(horizontal: false, vertical: true)
                                Text(item.capacityLabel()).font(.subheadline).foregroundStyle(DrivePalette.detail(scheme))
                                Text(item.url.map { "Папка: \($0.lastPathComponent)" } ?? "Обнаружен автоматически")
                                    .font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                            }.frame(minHeight: 44)
                        }
                        .accessibilityAddTraits(item.id == model.currentID ? .isSelected : [])
                    }
                    if let onPickFolder {
                        Button {
                            showList = false
                            onPickFolder()
                        } label: {
                            Label("Выбрать другую папку…", systemImage: "folder.badge.plus")
                                .frame(minHeight: 44)
                        }
                    }
                }
                .navigationTitle("Накопители")
                .toolbar { Button("Готово") { showList = false } }
            }
        }
    }

    private var startButton: some View {
        Button {
            model.prepareStart()
            confirm = true
        } label: {
            Text("Старт").font(.headline).padding(.horizontal, 13).frame(minHeight: 44)
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
                .background(DrivePalette.accent(scheme), in: Capsule())
        }
        .buttonStyle(CompactPressStyle())
        .accessibilityLabel("Начать проверку · " + model.volumeName)
        .accessibilityHint(model.target > 0 ? "Подтвердите запись " + volume(model.target) : "Проверьте доступ и свободное место")
        .disabled(model.target == 0).opacity(model.target == 0 ? 0.55 : 1)
    }

    private var listButton: some View {
        Button { showList = true } label: {
            if typeSize.isAccessibilitySize {
                Label("Все диски", systemImage: "list.bullet").frame(minHeight: 44)
            } else {
                Image(systemName: "list.bullet").frame(width: 44, height: 44).contentShape(Rectangle())
            }
        }.buttonStyle(.plain).accessibilityLabel("Все диски и объёмы")
    }

    private var compactBar: some View {
        HStack(spacing: 0) {
            if model.drives.count > 1 { listButton }
            if model.drives.isEmpty {
                HStack {
                    if model.searching { ProgressView().controlSize(.small) }
                    Text(model.searching ? "Поиск…" : "Нет дисков").font(.subheadline)
                }.frame(maxWidth: .infinity)
            } else if let disk = model.current,
                      let index = model.drives.firstIndex(where: { $0.id == disk.id }) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                    let last = index == model.drives.count - 1
                    if index > 0 {
                        neighbor(model.drives[index - 1], step: -1)
                    }
                    card(disk, index: index).frame(minWidth: 140).id(disk.id)
                    if !last {
                        neighbor(model.drives[index + 1], step: 1)
                    }
                    }
                    card(disk, index: index).id(disk.id)
                }
                .padding(.trailing, 4)
                .contentShape(Rectangle())
                .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        move(value.translation.width < 0 ? 1 : -1)
                    }
                })
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.currentID)
            }
            startButton
        }.buttonStyle(.plain).padding(.horizontal, 4).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(scheme == .dark ? .white.opacity(0.12) : .black.opacity(0.08)))
    }
}

private struct CompactPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.78 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

func directRun(_ report: Report, storage: AVExternalStorageDevice, token: StopFlag,
               update: @escaping (Report) -> Void) -> Report {
    var engine = Engine(stopped: { token.stopped }, update: update)
    engine.nextMediaFile = {
        guard storage.isConnected else { throw DiskError(ENODEV) }
        guard let file = try storage.nextAvailableURLs(withPathExtensions: ["bin"]).first,
              file.startAccessingSecurityScopedResource() else { throw DiskError(EACCES) }
        return file
    }
    engine.releaseMediaFile = { $0.stopAccessingSecurityScopedResource() }
    var original: ExternalVolume?
    engine.mediaIdentity = { file in
        let volume = try ExternalVolume(file, writing: true, file: true)
        if let original, original.device != volume.device { throw DiskError(ENODEV) }
        original = volume
        return (volume.uuid, volume.total)
    }
    engine.validateDirectory = { fd, remaining in
        var home = stat(), dest = stat(), fs = statfs()
        guard storage.isConnected, fstat(fd, &dest) == 0,
              stat(NSHomeDirectory(), &home) == 0, dest.st_dev != home.st_dev,
              fstatfs(fd, &fs) == 0, fs.f_bsize > 0 else { throw DiskError(ENODEV) }
        let block = UInt64(fs.f_bsize)
        let reserve = max(64 * mib, min(1024 * mib, report.target / 100))
        guard fs.f_bavail >= (UInt64(remaining) + UInt64(reserve) + block - 1) / block
        else { throw DiskError(ENOSPC) }
    }
    return engine.run(report, root: URL(fileURLWithPath: "/"))
}

struct FolderPicker: UIViewControllerRepresentable {
    var selectFile = false
    var moveFolder: URL? = nil
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker: UIDocumentPickerViewController
        if let moveFolder {
            picker = UIDocumentPickerViewController(forExporting: [moveFolder], asCopy: false)
        } else {
            picker = UIDocumentPickerViewController(forOpeningContentTypes: selectFile ? [.data] : [.folder], asCopy: false)
        }
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let finish: (URL?) -> Void
        init(_ finish: @escaping (URL?) -> Void) { self.finish = finish }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { finish(nil) }
    }
}
