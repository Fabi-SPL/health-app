import SwiftUI

struct Ring: View {
    let share: Double?
    let color: Color, text: String, size: Double, font: Double
    var body: some View {
        ZStack {
            Circle().inset(by: size * 0.0425 + size * 0.0175).stroke((share == nil ? Color(0x7B6E73) : color).opacity(0.2), lineWidth: size * 0.085)
            if let share, share > 0 {
                Circle().inset(by: size * 0.06).trim(from: 0, to: min(1, share)).stroke(color, style: StrokeStyle(lineWidth: size * 0.085, lineCap: .round)).rotationEffect(.degrees(-90))
            }
            Text(text).type(font, .bold).tracking(-0.4)
        }.frame(width: size, height: size)
    }
}

// One line over time, with the first and last time and a few in between, all on his clock
struct Curve: View {
    struct Mark { var dot: Dot; var word: String?; var below = false }
    var points: [Dot], lo: Double, hi: Double, color: Color, marks: [Mark], last: String, back: Color, sub: Color, rule: Color, say: String

    private var a: Double { points.first?.t ?? 0 }
    private var b: Double { max((points.first?.t ?? 0) + 60, points.last?.t ?? 1) }

    private func line(_ s: CGSize) -> Path {
        let p = points.map { at($0, s) }
        var l = Path()
        guard let first = p.first else { return l }
        l.move(to: first)
        func q(_ i: Int) -> CGPoint { p[max(0, min(p.count - 1, i))] }
        for i in p.indices.dropFirst() {
            let x = q(i - 2), y = q(i - 1), z = q(i + 1)
            l.addCurve(to: p[i], control1: CGPoint(x: y.x + (p[i].x - x.x) / 6, y: y.y + (p[i].y - x.y) / 6), control2: CGPoint(x: p[i].x - (z.x - y.x) / 6, y: p[i].y - (z.y - y.y) / 6))
        }
        return l
    }
    private func at(_ d: Dot, _ s: CGSize) -> CGPoint { CGPoint(x: (d.t - a) / (b - a) * s.width, y: (1 - (d.v - lo) / (hi - lo)) * s.height) }

    // full hours that sit on a multiple of three on his clock
    private var ticks: [Double] {
        let w = b - a, cal = Words.cal(Words.berlin)
        var out: [Double] = [], t = (a / 3600).rounded(.up) * 3600
        while t < b - w * 0.18 { if t > a + w * 0.18, cal.component(.hour, from: Date(timeIntervalSince1970: t)) % 3 == 0 { out.append(t) }; t += 3600 }
        return out.count < 4 ? out : out.enumerated().filter { $0.offset % 2 == (out.count > 4 ? 1 : 0) }.map(\.element)
    }

    var body: some View {
        VStack(spacing: 8) {
            GeometryReader { g in
                let s = g.size, l = line(s)
                ZStack(alignment: .topLeading) {
                    Path { p in p.addPath(l); p.addLine(to: CGPoint(x: s.width, y: s.height)); p.addLine(to: CGPoint(x: 0, y: s.height)); p.closeSubpath() }.fill(color.opacity(0.15))
                    l.stroke(color, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    ForEach(marks.indices, id: \.self) { i in
                        let m = marks[i], p = at(m.dot, s)
                        Circle().fill(color).frame(width: 13, height: 13).background { Circle().fill(back).padding(-3.5) }.position(p)
                        if let w = m.word {
                            Text(w).type(16, .bold).fixedSize().position(x: min(max(p.x, 14), s.width - 14), y: p.y + (m.below ? 21 : -22))
                        }
                    }
                }
            }
            .frame(height: 112).overlay(alignment: .bottom) { rule.frame(height: 1.5) }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Text(Words.clock(a)).frame(maxWidth: .infinity, alignment: .leading)
                    Text(last).frame(maxWidth: .infinity, alignment: .trailing)
                    ForEach(ticks, id: \.self) { t in Text(Words.clock(t)).fixedSize().position(x: (t - a) / (b - a) * g.size.width, y: 9) }
                }.type(14, .regular, sub)
            }.frame(height: 18)
        }
        .padding(.top, 20)
        .accessibilityElement(children: .ignore).accessibilityLabel(say)
    }
}

struct Stages: View {
    let parts: [Part]
    static func color(_ k: Part.Kind) -> Color { k == .awake ? Color(0xFF9F7A) : k == .rem ? Color(0x59C7FF) : k == .light ? Color(0x5C83FF) : Color(0x7A56F0) }
    static func row(_ k: Part.Kind) -> Int { k == .awake ? 0 : k == .rem ? 1 : k == .light ? 2 : 3 }
    var body: some View {
        Canvas { c, s in
            let all = max(1, parts.reduce(0) { $0 + $1.mins }), r = s.height / 4
            var x = 0.0
            for (i, p) in parts.enumerated() {
                let y = Double(Self.row(p.kind))
                if i > 0 {
                    let o = Double(Self.row(parts[i - 1].kind)), top = min(o, y), end = max(o, y)
                    if end > top { c.fill(Path(CGRect(x: x / all * s.width - 0.75, y: (top + 0.5) * r, width: 1.5, height: (end - top) * r - 3)), with: .color(Color(0x4C4480))) }
                }
                x += p.mins
            }
            x = 0
            for p in parts {
                let box = CGRect(x: x / all * s.width, y: Double(Self.row(p.kind)) * r, width: max(3, p.mins / all * s.width), height: r - 5)
                c.fill(Path(roundedRect: box, cornerRadius: min(5, box.width / 2)), with: .color(Self.color(p.kind)))
                x += p.mins
            }
        }.frame(height: 108).accessibilityHidden(true)
    }
}

struct WeekBars: View {
    struct One { var name: String; var value: Double?; var text: String }
    let days: [One], top: Double, dim: Color, hot: Color, sub: Color
    @State private var pick: Int?
    var body: some View {
        let on = pick.map { min($0, days.count - 1) } ?? days.count - 1
        HStack(alignment: .bottom, spacing: 0) {
            ForEach(days.indices, id: \.self) { i in
                let d = days[i]
                Button { pick = i } label: {
                    VStack(spacing: 0) {
                        Text(d.text).type(16, .bold).fixedSize().opacity(on == i ? 1 : 0).frame(minWidth: 0, maxWidth: .infinity, alignment: i == 0 ? .leading : i == days.count - 1 ? .trailing : .center).frame(height: 28).padding(.horizontal, 6).padding(.bottom, 6)
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 8).fill(on == i ? hot : dim).frame(height: max(4, min(1, (d.value ?? 0) / top) * 104))
                        }.frame(height: 104).padding(.horizontal, 6)
                        Text(d.name).type(13, .regular, on == i ? .white : sub).lineLimit(1).fixedSize().frame(height: 28)
                    }.frame(maxWidth: .infinity).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityElement(children: .ignore).accessibilityLabel("\(d.name), \(d.text)")
            }
        }.padding(.horizontal, -6)
    }
}

struct Gauge270: View {
    let value: Double?
    var body: some View {
        GeometryReader { g in
            let k = g.size.width / 200, r = CGRect(x: 18 * k, y: 18 * k, width: 164 * k, height: 164 * k), st = StrokeStyle(lineWidth: 17 * k, lineCap: .round)
            ZStack {
                Circle().trim(from: 0, to: 0.75).stroke(Look.orange.opacity(0.2), style: st).rotationEffect(.degrees(135)).frame(width: r.width, height: r.height).position(x: 100 * k, y: 100 * k)
                if let value, value > 0 { Circle().trim(from: 0, to: 0.75 * min(1, value / 21)).stroke(Look.orange, style: st).rotationEffect(.degrees(135)).frame(width: r.width, height: r.height).position(x: 100 * k, y: 100 * k) }
                VStack(spacing: 5) {
                    Text(value.map { String(format: "%.1f", $0) } ?? "–").type(66, .bold).tracking(-2.3).frame(height: 66)
                    Text("of 21").type(17, .regular, Color(0xC0A592))
                }.position(x: 100 * k, y: 93 * k)
            }
        }.aspectRatio(200.0 / 172, contentMode: .fit)
    }
}
