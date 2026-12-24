import SwiftUI

// Keeps the beat running smoothly while the pulse changes
private final class Beat {
    var phase = 0.0, last: Date?
    func step(_ d: Date, _ bpm: Double?) -> Double {
        defer { last = d }
        guard let bpm, let l = last else { return phase }
        phase += min(0.2, max(0, d.timeIntervalSince(l))) * bpm / 60
        return phase
    }
}

// The pulse line through the heart
struct Wave: View {
    var phase: Double, color: Color, flat: Bool
    var body: some View {
        Canvas { c, size in
            let k = max(size.width / 200, size.height / 40), ox = (size.width - 200 * k) / 2, oy = (size.height - 40 * k) / 2
            func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: ox + x * k, y: oy + y * k) }
            if flat {
                var l = Path(); l.move(to: p(4, 34)); l.addLine(to: p(196, 34))
                c.stroke(l, with: .color(Color(0x5A4A50)), style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round, dash: [0.5 * k, 7.5 * k]))
                return
            }
            var l = Path(), x = -40 * (phase - phase.rounded(.down))
            l.move(to: p(x, 34))
            for _ in 0..<7 {
                l.addCurve(to: p(x + 8, 8), control1: p(x + 3, 34), control2: p(x + 4, 8))
                l.addCurve(to: p(x + 16, 24), control1: p(x + 12, 8), control2: p(x + 13, 22))
                l.addCurve(to: p(x + 23, 20), control1: p(x + 19, 26), control2: p(x + 20, 19))
                l.addCurve(to: p(x + 40, 34), control1: p(x + 26, 21), control2: p(x + 29, 34))
                x += 40
            }
            c.stroke(l, with: .color(color.opacity(0.62)), style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round, lineJoin: .round))
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14), .init(color: .black, location: 0.86), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
        .accessibilityHidden(true)
    }
}

private struct Press: ButtonStyle {
    func makeBody(configuration c: Configuration) -> some View { c.label.scaleEffect(c.isPressed ? 0.95 : 1).animation(.easeOut(duration: 0.15), value: c.isPressed) }
}

struct Orb: View {
    @Environment(AppModel.self) private var m
    @Environment(\.accessibilityReduceMotion) private var calm
    let size: Double
    @State private var beat = Beat()

    private static func swell(_ phase: Double) -> Double {
        let t = phase - phase.rounded(.down), s: [(Double, Double)] = [(0, 1), (0.16, 1.1), (0.30, 1.02), (0.38, 1.05), (0.55, 1), (1, 1)]
        for i in 1..<s.count where t <= s[i].0 { let f = (t - s[i - 1].0) / (s[i].0 - s[i - 1].0); return s[i - 1].1 + (s[i].1 - s[i - 1].1) * (1 - (1 - f) * (1 - f)) }
        return 1
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: calm ? 0.5 : 1 / 30)) { tl in
            let d = tl.date, p = m.pulse(at: d), was = m.faded(at: d), phase = calm ? 0 : beat.step(d, p), color = Look.orb(m.state)
            ZStack {
                Wave(phase: phase, color: m.state == .asleep ? Color(0xB184B8) : color, flat: p == nil).frame(height: 76).offset(y: -4)
                rings(d)
                Circle().fill(Look.nowBack).frame(width: size + 22, height: size + 22)
                Button { m.tap() } label: {
                    ZStack {
                        Circle().fill(color)
                        ZStack {
                            HeartShape().fill(.white.opacity(p == nil ? 0.45 : 1)).frame(width: size * 0.74, height: size * 0.74)
                            if let n = p ?? was { Text("\(Int(n.rounded()))").font(.system(size: size * 0.265, weight: .heavy)).monospacedDigit().tracking(-size * 0.006).foregroundStyle((m.state == .asleep ? Color(0x4B2B4E) : p == nil ? Color(0x7A1024) : Color(0xD3243F)).opacity(p == nil ? 0.75 : 1)).offset(y: -size * 0.033) }
                        }.scaleEffect(p == nil ? 1 : Self.swell(phase))
                    }
                    .frame(width: size, height: size).contentShape(Circle())
                }
                .buttonStyle(Press())
                .accessibilityIdentifier("heart")
                .accessibilityLabel(p.map { "His heart, \(Int($0.rounded())) beats a minute" } ?? was.map { "His heart, last at \(Int($0.rounded())) beats a minute" } ?? "His heart, no live pulse")
                .accessibilityHint("Taps his wrist")
                if m.waits(at: d) {
                    Circle().fill(Look.heart).frame(width: size * 0.26, height: size * 0.26)
                        .overlay { HeartShape().fill(.white).padding(size * 0.055) }
                        .background { Circle().fill(Look.nowBack).padding(-5) }
                        .offset(x: size * 0.35, y: -size * 0.35).transition(.scale.combined(with: .opacity)).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity).frame(height: size)
    }

    @ViewBuilder private func rings(_ d: Date) -> some View {
        if let o = m.out, d.timeIntervalSince(o.at) < 2.2 {
            let e = d.timeIntervalSince(o.at), long = o.kind == .long
            let list: [(Double, Double)] = long ? [(0, 1.5)] : o.kind == .double ? [(0, 0.9), (0.34, 0.9)] : [(0, 0.8), (0.2, 0.8), (0.95, 0.8), (1.15, 0.8)]
            ForEach(list.indices, id: \.self) { i in
                let f = (e - list[i].0) / list[i].1
                if f > 0, f < 1 {
                    let q = 1 - (1 - f) * (1 - f)
                    Circle().strokeBorder(Look.heart, lineWidth: long ? 15 - 7 * q : 4.5).frame(width: size, height: size).scaleEffect(1 + (long ? 0.55 : 0.5) * q).opacity(0.9 * (1 - q))
                }
            }
        }
        if let b = m.back, d.timeIntervalSince(b) < 1.2 {
            ForEach(0..<2, id: \.self) { i in
                let f = (d.timeIntervalSince(b) - Double(i) * 0.25) / 0.8
                if f > 0, f < 1 {
                    let q = f * f, o = f < 0.35 ? 0.95 * f / 0.35 : f < 0.9 ? 0.95 - 0.15 * (f - 0.35) / 0.55 : 0.8 * (1 - f) / 0.1
                    Circle().strokeBorder(Color(0xFFC2CB), lineWidth: 4.5).frame(width: size, height: size).scaleEffect(1.5 - 0.5 * q).opacity(o)
                }
            }
        }
    }
}

struct BuzzMark: View {
    let kind: Buzz, color: Color
    var body: some View {
        HStack(spacing: 5) {
            switch kind {
            case .long: bar(44)
            case .double: bar(17); bar(17)
            case .beat: bar(9); bar(17); Color.clear.frame(width: 1, height: 9); bar(9); bar(17)
            }
        }.frame(height: 12).accessibilityHidden(true)
    }
    private func bar(_ w: Double) -> some View { Capsule().fill(color).frame(width: w, height: 9) }
}
