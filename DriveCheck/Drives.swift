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

    static func scan(_ folders: [URL]) -> [DriveChoice] {
        var result = [DriveChoice]()
        for url in folders {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let disk = try? ExternalVolume(url, writing: true),
                  !result.contains(where: { $0.device == disk.device }) else { continue }
            result.append(DriveChoice(id: disk.uuid ?? url.path, name: disk.name,
                                      free: disk.free, url: url, device: disk.device))
        }
        if AVExternalStorageDeviceDiscoverySession.isSupported,
           let session = AVExternalStorageDeviceDiscoverySession.shared {
            for disk in session.externalStorageDevices where disk.isConnected {
                let id = disk.uuid?.uuidString.lowercased() ?? String(describing: ObjectIdentifier(disk))
                guard !result.contains(where: { $0.id == id }) else { continue }
                result.append(DriveChoice(id: id, name: disk.displayName ?? "Внешний диск",
                                          free: disk.freeSize, url: nil, device: nil, storage: disk))
            }
        }
        return result
    }
}

struct DriveBar: View {
    @ObservedObject var model: Model
    @Binding var picker: Bool
    @Binding var confirm: Bool

    private func move(_ step: Int) {
        let choices = model.drives
        guard let index = choices.firstIndex(where: { $0.id == model.currentID }) else { return }
        model.currentID = choices[(index + step + choices.count) % choices.count].id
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
            } else {
                HStack(spacing: 0) {
                    if model.drives.count > 1 {
                        Button { move(-1) } label: {
                            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                        }.accessibilityLabel("Предыдущий диск")
                    }
                    Text(model.volumeName).font(.subheadline.weight(.semibold))
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, minHeight: 44)
                        .id(model.currentID).transition(.opacity)
                    if model.drives.count > 1 {
                        Button { move(1) } label: {
                            Image(systemName: "chevron.right").frame(width: 44, height: 44)
                        }.accessibilityLabel("Следующий диск")
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        move(value.translation.width < 0 ? 1 : -1)
                    }
                })
                .animation(.easeOut(duration: 0.15), value: model.currentID)
            }
            Button {
                model.prepareStart()
                confirm = true
            } label: {
                Text("Старт").font(.subheadline.bold()).foregroundStyle(.black)
                    .padding(.horizontal, 17).frame(height: 40)
                    .background(Color(red: 0.62, green: 0.92, blue: 0.95), in: Capsule())
                    .frame(minHeight: 44)
            }.disabled(model.target == 0).opacity(model.target == 0 ? 0.4 : 1)
        }.buttonStyle(.plain).padding(.horizontal, 6).padding(.vertical, 4)
        .background(.regularMaterial, in: Capsule())
    }
}

func directRun(_ report: Report, storage: AVExternalStorageDevice, token: StopFlag,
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
        return engine.run(report, root: file, singleFile: true)
    } catch let failure as DiskError {
        result.mark(failure.phase, failure.message + ". Можно выбрать папку вручную.")
    } catch {
        result.mark(.failed, error.localizedDescription + " Выберите папку вручную.")
    }
    return result
}

struct FolderPicker: UIViewControllerRepresentable {
    let finish: (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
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
