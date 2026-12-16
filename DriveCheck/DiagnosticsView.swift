import SwiftUI
import Charts

struct DiagnosticsView: View {
    let report: Report
    @State private var selected: Int?

    var body: some View {
        if let trace = report.trace {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Скорость записи").font(.headline)
                    Spacer()
                    if let point = trace.points.last {
                        Text(speed(point.rate)).monospacedDigit().foregroundStyle(.cyan)
                    }
                }
                if trace.points.isEmpty {
                    ProgressView("Измеряем скорость…")
                } else {
                    Chart {
                        ForEach(trace.points, id: \.time) { point in
                            LineMark(x: .value("Время, с", point.time),
                                     y: .value("МиБ/с", point.rate / Double(mib)))
                                .foregroundStyle(Color.cyan)
                            if trace.points.count == 1 {
                                PointMark(x: .value("Время, с", point.time),
                                          y: .value("МиБ/с", point.rate / Double(mib)))
                                    .foregroundStyle(Color.cyan)
                            }
                        }
                        if let drop = trace.drop {
                            RuleMark(y: .value("До снижения", drop.before / Double(mib)))
                                .foregroundStyle(Color.orange).lineStyle(StrokeStyle(dash: [4, 4]))
                        }
                    }
                    .chartXAxisLabel("Время, с")
                    .chartYScale(domain: 0...max(1, (trace.points.map(\.rate).max() ?? 0) / Double(mib) * 1.1))
                    .frame(height: 145)
                    if let drop = trace.drop {
                        Text("−\(drop.percent)% после \(volume(drop.offset))").bold().foregroundStyle(.orange)
                        Text("\(speed(drop.before)) → \(speed(drop.after)). Возможная причина — заполнение кэша.").font(.footnote)
                    } else if report.phase != .writing {
                        Text(trace.points.count < 10 ? "Слишком мало замеров для оценки просадки." : "Устойчивого падения скорости не обнаружено.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if let map = report.map, report.phase != .writing, report.phase != .waiting {
            VStack(alignment: .leading, spacing: 10) {
                Text("Карта чтения").font(.headline)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 8), spacing: 4) {
                    ForEach(map.cells.indices, id: \.self) { i in
                        let cell = map.cells[i]
                        Button { selected = i } label: {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(color(cell, size: min(map.span, report.target - i * map.span)))
                                .frame(height: 24)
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
            }.font(.footnote)
        }
    }

    private func color(_ cell: DamageCell, size: Int) -> Color {
        if cell.wrong > 0 { return .red }
        if cell.missing > 0 { return .orange }
        return cell.checked == size ? .mint : .gray.opacity(0.35)
    }
}
