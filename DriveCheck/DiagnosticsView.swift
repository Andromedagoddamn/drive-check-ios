import SwiftUI
import Charts

struct TraceChart: View {
    let trace: WriteTrace
    let reading: Bool
    let running: Bool
    let average: Double
    let elapsed: Double
    var compact = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric(relativeTo: .caption) private var plotHeight: CGFloat = 130
    @State private var cursor: Double?
    private var spokenValue: String {
        if let point = nearest {
            return String(format: "%.1f с, ", point.time) + volume(point.bytes) + ", " + speed(point.rate)
        }
        return trace.statistics + ". " + trace.summary(elapsed: elapsed, running: running)
    }
    private var nearest: WritePoint? {
        guard let cursor else { return nil }
        return trace.samples.min { abs($0.time - cursor) < abs($1.time - cursor) }
    }
    private static func axisTime(_ seconds: Double) -> String {
        if seconds < 1 { return String(format: "%.1f с", seconds) }
        let total = Int(seconds.rounded())
        if total >= 3600 { return "\(total / 3600) ч \((total % 3600) / 60) м" }
        if total >= 600 { return "\(total / 60) мин" }
        return "\(total) с"
    }

    var body: some View {
        let samples = trace.samples
        let tint = reading ? DrivePalette.success(scheme) : DrivePalette.accent(scheme)
        VStack(alignment: .leading, spacing: textSize.isAccessibilitySize ? 6 : 9) {
            if textSize.isAccessibilitySize {
                Text((compact || !running ? "Средняя: " : "Сейчас: ") + speed(compact || !running ? average : samples.last?.rate ?? average))
                    .font(.caption.monospacedDigit()).foregroundStyle(tint)
            } else if compact {
                HStack {
                    Text(reading ? "Чтение" : "Запись")
                    Spacer()
                    Text("В среднем " + speed(average)).foregroundStyle(DrivePalette.detail(scheme))
                }.font(.subheadline)
            } else {
                HStack {
                    Text(running ? "Сейчас" : "Средняя").font(.subheadline)
                    Spacer()
                    Text(speed(running ? samples.last?.rate ?? average : average))
                        .monospacedDigit().foregroundStyle(tint)
                }
            }
            if samples.isEmpty {
                if running { ProgressView("Измеряем скорость…") }
                else { Text("Нет замеров").foregroundStyle(DrivePalette.detail(scheme)) }
            } else {
                Chart {
                    if samples.count >= 2 && average > 0 {
                        RuleMark(y: .value("Средняя", average / Double(mib)))
                            .foregroundStyle(tint.opacity(0.45))
                            .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    }
                    ForEach(samples, id: \.time) { point in
                        if samples.count >= 2 {
                            AreaMark(x: .value("Время, с", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                                .interpolationMethod(.monotone)
                                .foregroundStyle(LinearGradient(
                                    colors: [tint.opacity(scheme == .dark ? 0.24 : 0.14), tint.opacity(0.01)],
                                    startPoint: .top, endPoint: .bottom))
                        }
                        LineMark(x: .value("Время, с", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                            .interpolationMethod(.monotone)
                            .foregroundStyle(tint)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                        if samples.count == 1 {
                            PointMark(x: .value("Время, с", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                                .foregroundStyle(tint)
                        }
                    }
                    if let point = nearest {
                        RuleMark(x: .value("Замер", point.time)).foregroundStyle(.primary.opacity(0.6))
                        PointMark(x: .value("Замер", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                            .foregroundStyle(.primary)
                    }
                    ForEach(trace.episodes ?? [], id: \.offset) { event in
                        if let start = event.started {
                            RectangleMark(xStart: .value("Начало", start), xEnd: .value("Конец", event.ended ?? elapsed))
                                .foregroundStyle(Color.orange.opacity(0.18))
                        }
                    }
                }
                .chartXSelection(value: $cursor)
                .chartYAxis {
                    AxisMarks(values: .automatic(desiredCount: textSize.isAccessibilitySize ? 3 : 5)) { _ in
                        AxisGridLine()
                        AxisValueLabel().foregroundStyle(DrivePalette.detail(scheme))
                    }
                }
                .chartXAxis {
                    if textSize.isAccessibilitySize {
                        let end = max(0.1, elapsed)
                        AxisMarks(values: [0.0, end]) { value in
                            AxisGridLine()
                            if let sec = value.as(Double.self) {
                                let isEnd = sec > 0
                                AxisValueLabel(anchor: isEnd ? .topTrailing : .topLeading, collisionResolution: .disabled) {
                                    Text(isEnd ? Self.axisTime(sec) : "0")
                                        .font(.caption2.monospacedDigit())
                                        .fixedSize()
                                        .foregroundStyle(DrivePalette.detail(scheme))
                                }
                            }
                        }
                    } else {
                        AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                            AxisGridLine()
                            AxisValueLabel().foregroundStyle(DrivePalette.detail(scheme))
                        }
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(reading ? "График скорости чтения" : "График скорости записи")
                .accessibilityValue(spokenValue)
                .accessibilityAdjustableAction { direction in
                    cursor = trace.adjacentTime(to: cursor, forward: direction == .increment)
                }
                .accessibilityAction(named: "Вернуться к сводке") { cursor = nil }
                .accessibilityHint("Смахните вверх или вниз для выбора замера. В подробностях есть таблица.")

                .chartXScale(domain: 0...max(0.1, elapsed))
                .chartYScale(domain: 0...max(1, (samples.map(\.rate).max() ?? 0) / Double(mib) * 1.1))
                .frame(height: textSize.isAccessibilitySize ? 170 : min(250, plotHeight + (compact ? 0 : 24)))
                if textSize.isAccessibilitySize {
                    Text("Пик " + speed(samples.map(\.rate).max() ?? 0))
                        .font(.caption.monospacedDigit()).foregroundStyle(DrivePalette.detail(scheme))
                } else {
                    Text("Время, с · Скорость, МиБ/с").font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                }
                if let point = nearest {
                    Text(String(format: "%.1f с · ", point.time) + volume(point.bytes) + " · " + speed(point.rate))
                        .monospacedDigit().font(.footnote.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                } else {
                    Text("Проведите по графику").font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                }
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(trace.statistics)
                        DisclosureGroup("Таблица замеров") {
                            LazyVStack(alignment: .leading, spacing: 10) {
                                ForEach(samples, id: \.time) { point in
                                    Text(String(format: "%.1f с · ", point.time) + volume(point.bytes) + " · " + speed(point.rate))
                                        .font(.subheadline.monospacedDigit())
                                }
                            }.padding(.vertical, 8)
                        }
                        Text(trace.summary(elapsed: elapsed, running: running))
                        if trace.latestEvent != nil {
                            Text("Снижение скорости само по себе не доказывает повреждение данных.")
                            if (trace.episodeCount ?? 0) > 16 { Text("Первые 16 просадок") }
                            ForEach(trace.episodes ?? [], id: \.offset) { event in
                                LabeledContent(volume(event.offset), value: speed(event.before) + " → " + speed(event.after))
                            }
                        }
                    }.font(.caption).padding(.vertical, 6)
                } label: {
                    if let event = trace.latestEvent {
                        VStack(alignment: .leading) {
                            Text("Просадок: \(trace.episodeCount ?? 1)").bold()
                            Text(event.ended != nil ? "Скорость восстановилась" : running ? "Скорость снижена" : "Восстановление не зафиксировано")
                                .foregroundStyle(event.ended != nil ? DrivePalette.detail(scheme) : DrivePalette.warning(scheme))
                        }.font(.footnote)
                    } else {
                        Text("Замеры").font(.footnote.bold()).foregroundStyle(tint)
                    }
                }.tint(tint)
            }
        }
    }
}

struct DiagnosticsView: View {
    let report: Report
    var compact = false
    var stopping = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selected: Int?
    @State private var expanded = false
    @State private var reading = false

    var body: some View {
        if let write = report.trace {
            if compact {
                let isRead = report.phase == .reading
                let chart = TraceChart(trace: isRead ? (report.readTrace ?? WriteTrace()) : write, reading: isRead,
                           running: report.phase.running && !stopping, average: isRead ? report.readRate : report.writeRate,
                           elapsed: isRead ? report.readTime : report.writeTime, compact: true)
                    .id(report.phase)
                if typeSize.isAccessibilitySize {
                    DisclosureGroup {
                        chart
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("График скорости").font(.footnote.bold())
                            if let event = (isRead ? report.readTrace : write)?.latestEvent {
                                Text(event.ended == nil ? "Скорость снизилась" : "Скорость восстановилась")
                                    .font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                            }
                        }.frame(minHeight: 44)
                    }.tint(DrivePalette.accent(scheme))
                } else {
                    chart
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    if let read = report.readTrace, report.phase == .reading || !read.points.isEmpty {
                        Picker("Скорость", selection: $reading) {
                            Text("Запись").tag(false)
                            Text("Чтение").tag(true)
                        }.pickerStyle(.segmented)
                        TraceChart(trace: reading ? read : write, reading: reading,
                                   running: report.phase == (reading ? .reading : .writing),
                                   average: reading ? report.readRate : report.writeRate,
                                   elapsed: reading ? report.readTime : report.writeTime).id(reading)
                    } else {
                        Text("Скорость записи").font(.headline)
                        TraceChart(trace: write, reading: false, running: report.phase == .writing,
                                   average: report.writeRate, elapsed: report.writeTime)
                    }
                }
                .onChange(of: report.phase, initial: true) { _, phase in
                    if phase == .reading { reading = true }
                    if phase == .passed || phase == .damaged { reading = false }
                }
            }
        }
        if let map = report.map, report.phase != .writing, report.phase != .waiting {
            let failures = map.cells.filter { $0.first != nil }.count
            let mapTint = failures == 0 ? DrivePalette.accent(scheme) : DrivePalette.danger(scheme)
            DisclosureGroup(isExpanded: $expanded) {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 64 : 44), spacing: 4)], spacing: 4) {
                        ForEach(map.cells.indices, id: \.self) { i in
                            let cell = map.cells[i]
                            Button { selected = i } label: {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(color(cell, size: min(map.span, report.target - i * map.span)))
                                    .frame(minHeight: 44)
                                    .overlay {
                                        let glyph = scheme == .dark ? Color.black : Color.white
                                        if cell.wrong > 0 || cell.missing > 0 {
                                            Image(systemName: cell.wrong > 0 ? "xmark" : "questionmark").foregroundStyle(glyph)
                                        } else if cell.checked == min(map.span, report.target - i * map.span) {
                                            Image(systemName: "checkmark").foregroundStyle(glyph)
                                        }
                                    }
                                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected == i ? Color.primary : .clear, lineWidth: 2))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Область \(i + 1), проверено \(volume(cell.checked)), отличий \(cell.wrong) байт, отсутствует \(cell.missing) байт")
                            .accessibilityAddTraits(selected == i ? .isSelected : [])
                        }
                    }
                    Text("✓ Совпало   × Ошибка   ? Нет данных").font(.caption)
                    Text("Серый — не проверено. Выберите область для деталей.").font(.caption).foregroundStyle(DrivePalette.detail(scheme))
                    let index = selected ?? map.cells.firstIndex(where: { $0.first != nil })
                    if let i = index, map.cells.indices.contains(i) {
                        let cell = map.cells[i]
                        let start = i * map.span
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Область \(i + 1) · \(volume(start)) – \(volume(min(report.target, start + map.span)))").bold()
                            Text("Прочитано \(cell.checked) Б · отличий \(cell.wrong) Б · отсутствует \(cell.missing) Б")
                                .foregroundStyle(DrivePalette.detail(scheme))
                            if let first = cell.first {
                                Text("Первый сбой · " + report.location(first)).textSelection(.enabled)
                                if let last = cell.last, last != first {
                                    Text("Последний · " + report.location(last)).textSelection(.enabled)
                                }
                            } else {
                                Text(report.location(start))
                            }
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding(.top, 8)
            } label: {
                Text(failures == 0 ? "Карта чтения · \(map.cells.count) областей" : "Карта чтения · проблемных областей: \(failures)")
                    .font(.subheadline.bold())
                    .multilineTextAlignment(.leading)
                    .foregroundStyle(mapTint)
            }.font(.footnote).tint(mapTint)
            .onAppear { expanded = map.cells.contains { $0.first != nil } }
            .onChange(of: report.phase) { _, phase in
                if phase == .damaged { expanded = true }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: selected)
        }
    }

    private func color(_ cell: DamageCell, size: Int) -> Color {
        if cell.wrong > 0 { return DrivePalette.danger(scheme) }
        if cell.missing > 0 { return DrivePalette.warning(scheme) }
        return cell.checked == size ? DrivePalette.success(scheme) : Color.primary.opacity(scheme == .dark ? 0.18 : 0.14)
    }
}
