import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

struct DriveChoice: Identifiable {
    let id: String
    let name: String
    let free: Int
    let url: URL?
    let device: dev_t?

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
                                          free: disk.freeSize, url: nil, device: nil))
            }
        }
        return result
    }
}

struct DriveBar: View {
    @ObservedObject var model: Model
    @Binding var picker: Bool
    @Binding var confirm: Bool

    var body: some View {
        HStack(spacing: 10) {
            Button { picker = true } label: {
                Image(systemName: "plus").frame(width: 44, height: 54)
            }.accessibilityLabel("Добавить папку диска")
            if model.drives.isEmpty {
                Button("Выбрать диск") { picker = true }.frame(maxWidth: .infinity)
            } else {
                TabView(selection: $model.currentID) {
                    ForEach(model.drives) { disk in
                        Button { picker = true } label: {
                            VStack(spacing: 3) {
                                Text(disk.name).font(.headline).lineLimit(1)
                                Text(disk.url == nil ? "Выбрать папку" : "Свободно " + volume(disk.free))
                                    .font(.caption).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity).padding(.bottom, model.drives.count > 1 ? 22 : 0)
                        }.tag(disk.id)
                    }
                }.tabViewStyle(.page(indexDisplayMode: model.drives.count > 1 ? .always : .never))
                .frame(height: 82)
            }
            Button("Старт") {
                if model.selection == nil { picker = true } else { model.prepareStart(); confirm = true }
            }
            .font(.headline).foregroundStyle(.black).padding(.horizontal, 20).frame(height: 52)
            .background(Color(red: 0.62, green: 0.92, blue: 0.95), in: Capsule())
            .disabled(model.selection != nil && model.target == 0)
            .opacity(model.selection != nil && model.target == 0 ? 0.45 : 1)
        }.buttonStyle(.plain).padding(.horizontal, 8).frame(minHeight: 68)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
    }
}
