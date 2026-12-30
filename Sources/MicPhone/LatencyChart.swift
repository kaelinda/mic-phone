import MicPhoneNetwork
import SwiftUI

struct LatencyChart: View {
    let samples: [LineSample]
    let live: Bool
    @State private var cursor: Double?

    var body: some View {
        if samples.count > 1, let end = samples.last?.time {
            let peak = samples.compactMap(\.https.milliseconds).max()
            let point = cursor.flatMap { position -> LineSample? in
                let date = end.addingTimeInterval((position - 1) * 60)
                let nearest = samples.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }
                guard let nearest, abs(nearest.time.timeIntervalSince(date)) <= 3 else { return nil }
                return nearest
            }
            VStack(spacing: 4) {
                GeometryReader { geometry in
                    Canvas { context, size in
                        draw(in: &context, size: size, end: end, peak: peak ?? 0, focus: point?.time)
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            cursor = min(max(0, (location.x - 4) / max(1, geometry.size.width - 8)), 1)
                        case .ended:
                            cursor = nil
                        }
                    }
                }
                HStack(spacing: 5) {
                    if let point {
                        Text(point.time, format: .dateTime.hour().minute().second())
                        Spacer()
                        Text("HTTPS " + point.https.descriptionText)
                        Spacer()
                        Text("网关 " + point.gateway.descriptionText)
                    } else {
                        Text("−60 秒")
                        Spacer()
                        if let peak { Text("峰值 \(peak) ms") }
                        else { Text("未测得 HTTPS 延迟") }
                        Spacer()
                        Text(live ? "最新" : "上次检测")
                    }
                }
                .monospacedDigit().font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("最近 60 秒 HTTPS 延迟，\(samples.count) 次检测")
            .help("移动指针查看采样时间、HTTPS 延迟和网关响应。红点表示延迟达到 800 毫秒，底部灰点表示检测失败。")
        } else {
            Label(live ? "已采样 1 次，等待下一次检测" : "仅有一次结果，开启持续检测查看趋势",
                  systemImage: "chart.xyaxis.line")
                .font(.callout).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(orange.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, end: Date, peak: Int, focus: Date?) {
        let baseline = size.height - 4
        let top = max(100, Double(peak) * 1.12)
        let gradient = GraphicsContext.Shading.linearGradient(
            Gradient(colors: [orange.opacity(0.23), orange.opacity(0.015)]),
            startPoint: .zero, endPoint: CGPoint(x: 0, y: baseline))
        for y in [4, size.height / 2, baseline] {
            var grid = Path()
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: size.width, y: y))
            context.stroke(grid, with: .color(.secondary.opacity(0.17)), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
        }
        var previous: (CGPoint, Date)?
        for sample in samples {
            let x = 4 + (size.width - 8) * (1 - end.timeIntervalSince(sample.time) / 60)
            if sample.time == focus {
                var rule = Path()
                rule.move(to: CGPoint(x: x, y: 0))
                rule.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(rule, with: .color(.secondary), lineWidth: 1)
            }
            guard let ms = sample.https.milliseconds else {
                if sample.https != .unavailable {
                    context.fill(Path(ellipseIn: CGRect(x: x - 3, y: baseline - 3, width: 6, height: 6)), with: .color(.secondary))
                }
                previous = nil
                continue
            }
            let point = CGPoint(x: x, y: baseline - (baseline - 4) * Double(ms) / top)
            if let (from, date) = previous, sample.time.timeIntervalSince(date) <= 6 {
                var path = Path()
                path.move(to: from)
                path.addLine(to: point)
                context.stroke(path, with: .color(orange), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                path.addLine(to: CGPoint(x: x, y: baseline))
                path.addLine(to: CGPoint(x: from.x, y: baseline))
                path.closeSubpath()
                context.fill(path, with: gradient)
            }
            let radius: CGFloat = sample.time == focus ? 4 : (ms >= 800 || sample.time == end ? 3 : 1.5)
            context.fill(Path(ellipseIn: CGRect(x: x - radius, y: point.y - radius,
                                                width: 2 * radius, height: 2 * radius)),
                         with: .color(ms >= 800 ? .red : orange))
            previous = (point, sample.time)
        }
    }
}
