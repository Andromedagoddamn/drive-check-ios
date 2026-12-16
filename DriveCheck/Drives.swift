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

    func capacityLabel(compact: Bool = false) -> String {
        guard free >= 0 else { return "Объём неизвестен" }
        let available = ByteCountFormatter.string(fromByteCount: Int64(free), countStyle: .file)
        guard let total, total > 0 else { return "Свободно " + available }
        let size = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        return compact ? available + " / " + size : "Свободно " + available + " из " + size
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
    @Binding var picker: Bool
    @Binding var confirm: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                    .font(.caption.bold()).foregroundStyle(.cyan)
            }
            .frame(width: 36, height: 48)
            .background(Color.white.opacity(0.08), in: UnevenRoundedRectangle(
                topLeadingRadius: previous ? 3 : 13, bottomLeadingRadius: previous ? 3 : 13,
                bottomTrailingRadius: previous ? 13 : 3, topTrailingRadius: previous ? 13 : 3))
            .frame(width: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel((previous ? "Предыдущий диск, " : "Следующий диск, ") + disk.name)
    }

    private func card(_ disk: DriveChoice, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(disk.name).font(.subheadline.bold()).lineLimit(1).truncationMode(.middle)
                Image(systemName: disk.permissionNeeded ? "lock.fill" : "checkmark.circle.fill")
                    .font(.caption2).foregroundStyle(disk.permissionNeeded ? Color.orange : Color.mint)
                    .accessibilityLabel(disk.permissionNeeded ? "Нужно разрешение" : "Доступ разрешён")
                Spacer(minLength: 0)
                if model.drives.count > 1 {
                    Text("\(index + 1)/\(model.drives.count)").monospacedDigit()
                        .font(.caption2.weight(.medium)).foregroundStyle(.secondary).fixedSize()
                }
            }
            ViewThatFits(in: .horizontal) {
                Text(disk.capacityLabel()).fixedSize()
                Text(disk.capacityLabel(compact: true)).lineLimit(1).minimumScaleFactor(0.75)
            }
            .font(.caption).foregroundStyle(.secondary)
            .accessibilityLabel(disk.capacityLabel())
            if let total = disk.total, total > 0, disk.free >= 0 {
                ProgressView(value: Double(max(0, total - disk.free)), total: Double(total))
                    .progressViewStyle(.linear).controlSize(.mini)
                    .accessibilityLabel("Занято")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityAdjustableAction { direction in move(direction == .increment ? 1 : -1) }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button { picker = true } label: {
                Image(systemName: "folder.badge.plus").frame(width: 44, height: 44)
            }.accessibilityLabel("Выбрать папку вручную")
            if model.drives.isEmpty {
                HStack {
                    if model.searching { ProgressView().controlSize(.small) }
                    Text(model.searching ? "Поиск…" : "Нет дисков").font(.subheadline)
                }.frame(maxWidth: .infinity)
            } else if let disk = model.current,
                      let index = model.drives.firstIndex(where: { $0.id == disk.id }) {
                HStack(spacing: 0) {
                    let last = index == model.drives.count - 1
                    if index > 0 {
                        neighbor(model.drives[index - 1], step: -1)
                    }
                    card(disk, index: index).id(disk.id)
                    if !last {
                        neighbor(model.drives[index + 1], step: 1)
                    }
                }
                .padding(.trailing, 5)
                .contentShape(Rectangle())
                .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        move(value.translation.width < 0 ? 1 : -1)
                    }
                })
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: model.currentID)
            }
            Button {
                model.prepareStart()
                confirm = true
            } label: {
                Text("Старт").font(.subheadline.bold()).foregroundStyle(.black)
                    .padding(.horizontal, 14).frame(height: 42)
                    .background(Color(red: 0.62, green: 0.92, blue: 0.95), in: Capsule())
                    .frame(minHeight: 44)
            }.disabled(model.target == 0).opacity(model.target == 0 ? 0.4 : 1)
        }.buttonStyle(.plain).padding(.horizontal, 6).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
    }
}

func directRun(_ report: Report, storage: AVExternalStorageDevice, token: StopFlag, retainFile: (URL) -> Void,
               update: @escaping (Report) -> Void) -> Report {
    var result = report
    do {
        guard storage.isConnected else { throw DiskError(ENODEV) }
        guard storage.freeSize >= report.target + 64 * mib else { throw DiskError(ENOSPC) }
        guard let file = try storage.nextAvailableURLs(withPathExtensions: ["bin"]).first,
              file.startAccessingSecurityScopedResource() else { throw DiskError(EACCES) }
        defer { file.stopAccessingSecurityScopedResource() }
        let engine = Engine(stopped: { token.stopped }, update: update, validateDirectory: { fd, remaining in
            var fs = statfs()
            var home = stat()
            var dest = stat()
            guard storage.isConnected, fstat(fd, &dest) == 0,
                  stat(NSHomeDirectory(), &home) == 0, dest.st_dev != home.st_dev,
                  fstatfs(fd, &fs) == 0 else { throw DiskError(ENODEV) }
            guard fs.f_bsize > 0, fs.f_bavail >= UInt64(remaining + 64 * mib) / UInt64(fs.f_bsize)
            else { throw DiskError(ENOSPC) }
        })
        var completed = engine.run(report, root: file, singleFile: true)
        if completed.directFile != nil, let volume = try? ExternalVolume(file, writing: false, file: true) {
            completed.fileVolumeID = volume.uuid
            completed.fileVolumeSize = volume.total
        }
        if completed.directFile != nil && completed.fileVolumeID == nil && completed.fileVolumeSize == nil {
            if completed.phase == .waiting {
                completed.mark(.failed, "Система не предоставила идентификатор или размер тома для повторной сверки.")
            }
        } else if completed.phase == .passed { retainFile(file) }
        return completed
    } catch let failure as DiskError {
        result.mark(failure.phase, failure.message + ". Можно выбрать папку вручную.")
    } catch {
        result.mark(.failed, error.localizedDescription + " Выберите папку вручную.")
    }
    return result
}

struct FolderPicker: UIViewControllerRepresentable {
    var selectFile = false
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: selectFile ? [.data] : [.folder], asCopy: false)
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
