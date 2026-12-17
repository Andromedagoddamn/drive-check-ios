import SwiftUI
import UniformTypeIdentifiers

struct FolderDrop: View {
    @ObservedObject var model: Model
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let accent = DrivePalette.accent(scheme)
        VStack(spacing: 8) {
            Image(systemName: "folder.badge.plus").font(.title2).foregroundStyle(accent)
            Text("Перетащите папку с USB сюда").font(.headline)
            Text("Откройте «Файлы» рядом с DriveCheck и перенесите папку с накопителя в эту область.")
                .font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
        }
        .multilineTextAlignment(.center)
        .padding(16).frame(maxWidth: .infinity)
        .background(accent.opacity(hovering ? 0.22 : 0.06), in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(accent, style: StrokeStyle(lineWidth: 1, dash: [6,4])))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: hovering)
        .onDrop(of: [UTType.folder], isTargeted: $hovering) { providers in
            guard providers.count == 1, let provider = providers.first,
                  model.acceptsFolder else { return false }
            model.recordConnection("Получено перетаскивание папки")
            _ = provider.loadInPlaceFileRepresentation(forTypeIdentifier: UTType.folder.identifier) { url, original, error in
                let code = (error as NSError?)?.code
                guard let url, original, error == nil else {
                    DispatchQueue.main.async {
                        model.rejectDrop(code: code)
                    }
                    return
                }
                let scoped = url.startAccessingSecurityScopedResource()
                DispatchQueue.main.async {
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if model.acceptsFolder { model.select(url) }
                }
            }
            return true
        }
    }
}

extension Model {
    var acceptsFolder: Bool {
        !cleaning && !selecting && (report == nil || (report?.phase == .waiting && report?.directFile == nil))
    }

    func rejectDrop(code: Int?) {
        recordConnection("Перетаскивание без доступа к оригиналу · " + (code.map(String.init) ?? "копия"))
        issue = "Система не передала исходную папку. Выберите папку на USB через «Открыть» или создайте её через «Сохранить»."
    }
}
