import SwiftUI
import Charts

struct TraceChart: View {
    let trace: WriteTrace
    let reading: Bool
    let running: Bool
    let average: Double
    let elapsed: Double

    var body: some View {
        let samples = trace.samples
        let tint = reading ? Color.mint : Color.cyan
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(running ? "Сейчас" : "Средняя").font(.subheadline)
                Spacer()
                Text(speed(running ? samples.last?.rate ?? average : average))
                    .monospacedDigit().foregroundStyle(tint)
            }
            if samples.isEmpty {
                if running { ProgressView("Измеряем скорость…") }
                else { Text("Нет замеров").foregroundStyle(.secondary) }
            } else {
                Chart {
                    ForEach(samples, id: \.time) { point in
                        LineMark(x: .value("Время, с", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                            .foregroundStyle(tint)
                        if samples.count == 1 {
                            PointMark(x: .value("Время, с", point.time), y: .value("МиБ/с", point.rate / Double(mib)))
                                .foregroundStyle(tint)
                        }
                    }
                    ForEach(trace.episodes ?? [], id: \.offset) { event in
                        if let start = event.started {
                            RectangleMark(xStart: .value("Начало", start), xEnd: .value("Конец", event.ended ?? elapsed))
                                .foregroundStyle(Color.orange.opacity(0.18))
                        }
                    }
                }
                .chartXAxisLabel("Время, с")
                .chartXScale(domain: 0...max(0.1, elapsed))
                .chartYScale(domain: 0...max(1, (samples.map(\.rate).max() ?? 0) / Double(mib) * 1.1))
                .frame(height: 130)
                Text(trace.statistics).font(.caption).foregroundStyle(.secondary)
                Text(trace.summary(elapsed: elapsed, running: running))
                    .font(.footnote).foregroundStyle(trace.drop == nil ? Color.secondary : Color.orange)
                if let drop = trace.latestEvent {
                    Text("После \(volume(drop.offset)) · \(speed(drop.before)) → \(speed(drop.after))").font(.caption)
                }
            }
        }
    }
}

struct DiagnosticsView: View {
    let report: Report
    @State private var selected: Int?
    @State private var expanded = false
    @State private var reading = false

    var body: some View {
        if let write = report.trace {
            VStack(alignment: .leading, spacing: 10) {
                if let read = report.readTrace, report.phase == .reading || !read.points.isEmpty {
                    Picker("Скорость", selection: $reading) {
                        Text("Запись").tag(false)
                        Text("Чтение").tag(true)
                    }.pickerStyle(.segmented)
                    TraceChart(trace: reading ? read : write, reading: reading,
                               running: report.phase == (reading ? .reading : .writing),
                               average: reading ? report.readRate : report.writeRate,
                               elapsed: reading ? report.readTime : report.writeTime)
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
        if let map = report.map, report.phase != .writing, report.phase != .waiting {
            DisclosureGroup(isExpanded: $expanded) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
                    ForEach(map.cells.indices, id: \.self) { i in
                        let cell = map.cells[i]
                        Button { selected = i } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(color(cell, size: min(map.span, report.target - i * map.span)))
                                .frame(height: 22)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(selected == i ? Color.white : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Область \(i + 1), проверено \(cell.checked) байт, отличий \(cell.wrong), отсутствует \(cell.missing)")
                    }
                }
                HStack {
                    Text("● Совпало").foregroundStyle(.mint)
                    Text("● Ошибка").foregroundStyle(.red)
                    Text("● Нет данных").foregroundStyle(.orange)
                }.font(.caption)
                Text("Серый — не проверено. Нажмите на область для деталей.").font(.caption).foregroundStyle(.secondary)
                let index = selected ?? map.cells.firstIndex(where: { $0.first != nil })
                if let i = index, map.cells.indices.contains(i) {
                    let cell = map.cells[i]
                    let start = i * map.span
                    Text("Область \(i + 1) · \(volume(start)) – \(volume(min(report.target, start + map.span)))")
                    Text("Прочитано \(cell.checked) Б · отличий \(cell.wrong) Б · отсутствует \(cell.missing) Б")
                    if let first = cell.first {
                        Text("Первый сбой · " + report.location(first)).textSelection(.enabled)
                        if let last = cell.last, last != first {
                            Text("Последний · " + report.location(last)).textSelection(.enabled)
                        }
                    } else {
                        Text(report.location(start))
                    }
                }
            } label: {
                let failures = map.cells.filter { $0.first != nil }.count
                Text(failures == 0 ? "Карта чтения · \(map.cells.count) областей" : "Карта чтения · проблемных областей: \(failures)")
                    .font(.subheadline.bold())
            }.font(.footnote)
            .onAppear { expanded = map.cells.contains { $0.first != nil } }
            .onChange(of: report.phase) { _, phase in
                if phase == .damaged { expanded = true }
            }
        }
    }

    private func color(_ cell: DamageCell, size: Int) -> Color {
        if cell.wrong > 0 { return .red }
        if cell.missing > 0 { return .orange }
        return cell.checked == size ? .mint : .gray.opacity(0.35)
    }
}
