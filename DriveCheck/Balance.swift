import SwiftUI
import UIKit

struct Balance: View {
    let report: Report
    let stopping: Bool
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var lastProgress = ContinuousClock.now
    @State private var stalled = false
    private var writing: Bool { report.phase == .writing }
    @Environment(\.colorScheme) private var scheme
    private var tint: Color {
        writing ? DrivePalette.accent(scheme) : DrivePalette.success(scheme)
    }
    private var backdrop: [Color] {
        if scheme == .light { return [.blue.opacity(0.10), Color(uiColor: .secondarySystemBackground)] }
        return [Color(red: 0.09, green: 0.25, blue: 0.34), Color(red: 0.06, green: 0.08, blue: 0.15)]
    }
    private var trace: WriteTrace? { writing ? report.trace : report.readTrace }
    private var currentSpeed: String {
        guard !stalled, !stopping, let point = trace?.points.last else { return "—" }
        return String(format: "%.1f", point.rate / Double(mib))
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
            Text(value).font(.title2.bold()).monospacedDigit()
                .contentTransition(.numericText())
                .animation(reducedMotion ? nil : .easeOut(duration: 0.18), value: value)
        }
        .frame(maxWidth: .infinity, alignment: .leading).glassPanel()
    }

    private var headerLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout())
    }

    private var diskHeader: some View {
        headerLayout {
            if typeSize.isAccessibilitySize {
                Text(report.driveName ?? "Накопитель").font(.footnote.bold())
            } else {
                Label(report.driveName ?? "Накопитель", systemImage: "externaldrive").font(.headline)
                Spacer()
            }
            if let size = report.volumeSize, size > 0 {
                Text("Всего \(volume(size))").font(.caption).foregroundStyle(DrivePalette.detail(scheme))
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            if !typeSize.isAccessibilitySize { diskHeader }
            if stalled && !stopping {
                Label("Нет прогресса более 15 с. Ждём ответа накопителя. Не отключайте диск.", systemImage: "clock")
                    .foregroundStyle(DrivePalette.warning(scheme)).font(.footnote)
            }
            if let checked = report.checkingPrefix {
                Label("Сверяем сохранённые данные", systemImage: "shield.lefthalf.filled").font(.headline)
                if checked > report.written {
                    ProgressView("Найдены данные сверх сохранённого прогресса")
                    Text("Сверено " + volume(checked))
                } else {
                    ProgressView(value: Double(checked), total: Double(max(1, report.written)))
                    Text(volume(checked) + " из " + volume(report.written))
                }
                Text("После сверки продолжим запись. Оставьте приложение открытым.")
            } else {
                headerLayout {
                    Text(writing ? "1 · Запись" : "2 · Чтение и сверка").bold().foregroundStyle(tint)
                    if !typeSize.isAccessibilitySize { Spacer() }
                    if !typeSize.isAccessibilitySize {
                        Text(writing ? "Далее · Чтение и сверка" : "Запись завершена").foregroundStyle(DrivePalette.detail(scheme))
                    }
                }.font(.footnote)
                VStack(alignment: .leading, spacing: 9) {
                    Text(report.stageFraction, format: .percent.precision(.fractionLength(1)))
                        .font(.largeTitle.bold()).monospacedDigit()
                        .accessibilityLabel(writing ? "Прогресс записи" : "Прогресс чтения")
                        .accessibilityValue(report.stageFraction.formatted(.percent.precision(.fractionLength(1))))
                    ProgressView(value: report.stageFraction).tint(tint).accessibilityHidden(true)
                    Text("\(writing ? "Записано" : "Прочитано") \(volume(report.stageBytes)) из \(volume(report.target))")
                        .font(.subheadline)
                    Text("Оба этапа по объёму · \(report.ioFraction.formatted(.percent.precision(.fractionLength(1))))")
                        .font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                }
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout())
                layout {
                    metric(writing ? "До конца записи" : "До конца чтения",
                           stalled || stopping ? "—" : report.stageEstimate)
                    metric("Сейчас, МиБ/с", currentSpeed)
                }
                if writing && report.full {
                    if typeSize.isAccessibilitySize {
                        Text("После записи — сверка. Ждите команды.").font(.footnote)
                    } else {
                        Label("После записи переподключите диск", systemImage: "cable.connector").font(.subheadline)
                    }
                }
                VStack(alignment: .leading, spacing: 12) {
                    Text(report.durationLabel).font(.footnote).foregroundStyle(DrivePalette.detail(scheme))
                    DiagnosticsView(report: report, compact: true)
                    if let wrong = report.mismatches, wrong > 0 {
                        Text("Несовпавших байт: \(wrong)").foregroundStyle(DrivePalette.warning(scheme))
                    }
                    if report.cacheUnavailable == true {
                        Text("Кэш активен. Скорость может быть завышена.").font(.footnote)
                    }
                }
                .padding(.top, 6)
            }
            if typeSize.isAccessibilitySize { diskHeader }
        }
        .padding(15)
        .background(LinearGradient(colors: backdrop, startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 24))
        .onChange(of: report.checkingPrefix ?? report.stageBytes) { _, _ in
            lastProgress = .now
            stalled = false
        }
        .onChange(of: stalled) { _, waiting in
            guard UIAccessibility.isVoiceOverRunning, !stopping else { return }
            UIAccessibility.post(notification: .announcement, argument: waiting
                ? "Нет прогресса 15 секунд. Не отключайте диск."
                : "Накопитель снова отвечает. Проверка продолжается.")
        }
        .task(id: report.phase) {
            lastProgress = .now
            stalled = false
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if lastProgress.duration(to: .now) >= .seconds(15) { stalled = true }
            }
        }
    }
}

private extension View {
    func glassPanel() -> some View {
        padding(14).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.12)))
    }
}
