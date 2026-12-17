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
        VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 3 : 6) {
            Text(label).font(typeSize.isAccessibilitySize ? .caption : .footnote).foregroundStyle(DrivePalette.detail(scheme))
            Spacer(minLength: 0)
            Text(value).font(typeSize.isAccessibilitySize ? .headline.bold() : .title2.bold()).monospacedDigit()
                .contentTransition(reducedMotion ? .identity : .numericText())
                .animation(reducedMotion ? nil : .easeOut(duration: 0.18), value: value)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .glassPanel(scheme, compact: typeSize.isAccessibilitySize)
    }

    private var headerLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout())
    }

    @ViewBuilder private var diskHeader: some View {
        let driveTitle = report.driveName ?? "Накопитель"
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 2) {
                Text(driveTitle)
                    .font(.caption.bold())
                    .fixedSize(horizontal: false, vertical: true)
                if let size = report.volumeSize, size > 0 {
                    Text("Всего \(volume(size))")
                        .font(.caption2)
                        .foregroundStyle(DrivePalette.detail(scheme))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(driveTitle + (report.volumeSize.flatMap { $0 > 0 ? ", всего \(volume($0))" : nil } ?? ""))
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(driveTitle, systemImage: "externaldrive").font(.headline)
                Spacer(minLength: 8)
                if let size = report.volumeSize, size > 0 {
                    Text("Всего \(volume(size))")
                        .font(.caption)
                        .foregroundStyle(DrivePalette.detail(scheme))
                        .fixedSize()
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 10 : 15) {
            diskHeader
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
                    if !typeSize.isAccessibilitySize {
                        Spacer()
                        Text(writing ? "Далее · Чтение и сверка" : "Запись завершена").foregroundStyle(DrivePalette.detail(scheme))
                    }
                }.font(typeSize.isAccessibilitySize ? .caption : .footnote)
                VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 6 : 9) {
                    Text(report.stageFraction, format: .percent.precision(.fractionLength(1)))
                        .font(typeSize.isAccessibilitySize ? .title.bold() : .largeTitle.bold()).monospacedDigit()
                        .accessibilityLabel(writing ? "Прогресс записи" : "Прогресс чтения")
                        .accessibilityValue(report.stageFraction.formatted(.percent.precision(.fractionLength(1))))
                    ProgressView(value: report.stageFraction).tint(tint).accessibilityHidden(true)
                    Text("\(writing ? "Записано" : "Прочитано") \(volume(report.stageBytes)) из \(volume(report.target))")
                        .font(typeSize.isAccessibilitySize ? .footnote : .subheadline)
                    Text((typeSize.isAccessibilitySize ? "Оба этапа: " : "Оба этапа по объёму · ") + report.ioFraction.formatted(.percent.precision(.fractionLength(1))))
                        .font(typeSize.isAccessibilitySize ? .caption2 : .caption).foregroundStyle(DrivePalette.detail(scheme))
                        .accessibilityLabel("Общий прогресс обоих этапов, \(report.ioFraction.formatted(.percent.precision(.fractionLength(1))))")
                }
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(spacing: 8))
                    : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
                layout {
                    metric(writing ? "До конца записи" : "До конца чтения",
                           stalled || stopping ? "—" : report.stageEstimate)
                    metric("Сейчас, МиБ/с", currentSpeed)
                }
                .fixedSize(horizontal: false, vertical: true)
                if writing && report.full {
                    if typeSize.isAccessibilitySize {
                        Text("После записи переподключите диск.").font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label("После записи переподключите диск", systemImage: "cable.connector").font(.subheadline)
                    }
                }
                VStack(alignment: .leading, spacing: typeSize.isAccessibilitySize ? 8 : 12) {
                    Text(typeSize.isAccessibilitySize ? "Время: \(report.shortDuration)" : report.durationLabel)
                        .font(typeSize.isAccessibilitySize ? .caption2 : .footnote).foregroundStyle(DrivePalette.detail(scheme))
                    DiagnosticsView(report: report, compact: true, stopping: stopping)
                    if let wrong = report.mismatches, wrong > 0 {
                        Text("Несовпавших байт: \(wrong)").foregroundStyle(DrivePalette.warning(scheme))
                    }
                    if report.cacheUnavailable == true {
                        Text("Кэш активен. Скорость может быть завышена.").font(.footnote)
                    }
                }
                .padding(.top, typeSize.isAccessibilitySize ? 2 : 6)
            }
        }
        .padding(typeSize.isAccessibilitySize ? 12 : 15)
        .background(LinearGradient(colors: backdrop, startPoint: .topLeading, endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 24))
        .overlay(RoundedRectangle(cornerRadius: 24).stroke(scheme == .dark ? .white.opacity(0.10) : .black.opacity(0.06)))
        .animation(reducedMotion ? nil : .easeInOut(duration: 0.2), value: stalled)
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
    func glassPanel(_ scheme: ColorScheme, compact: Bool = false) -> some View {
        padding(compact ? 10 : 14).background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(scheme == .dark ? .white.opacity(0.12) : .black.opacity(0.06)))
    }
}
