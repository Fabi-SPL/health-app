import SwiftUI

struct DayView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    private let sub = Color(0xC0A592), rule = Color(0x3A2718)

    var body: some View {
        Page(room: room, tab: .day) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Day").type(34, .bold).tracking(-0.7).frame(height: 41).accessibilityIdentifier("title-day").accessibilityAddTraits(.isHeader)
                if m.day?.state == "on", m.state != .paused, m.off("strain"), m.off("energy") { Quiet(room: room, kept: true) } else if let day = m.day, day.state == "on", m.state != .paused {
                    let s = m.state == .gone ? nil : day.strain
                    if !m.off("strain") {
                    Gauge270(value: s?.score).frame(width: min(room.w * 0.66, 280)).frame(maxWidth: .infinity).padding(.top, 20)
                        .accessibilityElement(children: .ignore).accessibilityLabel(s.map { String(format: "Strain %.1f of 21", $0.score) } ?? "Strain, no number")
                    scale(s?.score).padding(.top, 10)
                    Text("Strain is how hard his body worked today.").type(15, .regular, sub).multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, 10)
                    HStack(alignment: .top, spacing: 16) {
                        part("Physical", "moving", s?.physical, Look.orange)
                        part("Stress", "tension", s?.stress, Look.pink)
                        part("Autonomic", "nerves", s?.autonomic, Look.teal)
                    }.padding(.top, 24)
                    }
                    VStack(alignment: .leading, spacing: 36) {
                        energy(day)
                        if !m.off("strain") { week(day) }
                    }.padding(.top, m.off("strain") ? 24 : 36).id("mid")
                } else { Quiet(room: room) }
            }.padding(.top, room.top + 12).padding(.horizontal, 20)
        }
    }

    private func scale(_ v: Double?) -> some View {
        let list: [(String, Double, Double)] = [("Light", 0, 10), ("Moderate", 10, 14), ("Solid", 14, 18), ("Hard", 18, 99)]
        return HStack(spacing: 6) {
            ForEach(list, id: \.0) { w in
                let on = v.map { $0 >= w.1 && $0 < w.2 } ?? false
                Text(w.0).type(15, .semibold, on ? Color(0xFFB483) : Color(0xA58A78)).lineLimit(1).padding(.vertical, 5).padding(.horizontal, 11).background(on ? Color(0x4A2A15) : .clear, in: .capsule)
            }
        }.frame(maxWidth: .infinity).accessibilityHidden(true)
    }

    private func part(_ name: String, _ word: String, _ v: Double?, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).type(15, .semibold, c).row(19)
            Text(v.map { String(format: "%.1f", $0) } ?? "–").type(24, .bold).tracking(-0.5).row(31)
            GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(Color(0x2C1B10)); Capsule().fill(c).frame(width: min(1, (v ?? 0) / 9) * g.size.width) } }.frame(height: 6).padding(.top, 3).padding(.bottom, 6)
            Text(word).type(14, .regular, sub).row(18)
        }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func energy(_ day: Day) -> some View {
        if let p = day.energyDay, p.count > 1, let a = p.first, let b = p.last {
            let asleep = day.asleep == true, live = m.state != .gone, now = live ? day.energy ?? b.v : b.v, c = live ? Look.energy(now, asleep: asleep) : Color(0x8D7F85), h = (b.t - a.t) / 3600
            VStack(alignment: .leading, spacing: 0) {
                Head("Energy", live ? "\(Int(now))%" : "until \(Words.clock(b.t))", live ? c : sub, big: true)
                Text(asleep ? day.asleepSince.map { "Charging since \(Words.clock($0))" } ?? "Charging" : "\(Int(a.v.rounded()))% in the morning" + (h >= 1 && a.v > b.v ? String(format: ", %.1f less every hour", (a.v - b.v) / h) : "")).type(15, .regular, sub).row(20).padding(.top, 3)
                Curve(points: p, lo: 0, hi: 100, color: c, marks: [.init(dot: b)], last: live ? "now" : Words.clock(b.t), back: Look.dayBack, sub: sub, rule: rule,
                      say: "His energy from \(Words.clock(a.t)) to \(Words.clock(b.t)), \(Int(a.v.rounded())) to \(Int(b.v.rounded())) percent")
            }
        } else if let e = day.energy, m.state != .gone {   // the line is private, because it starts when he gets up
            let asleep = day.asleep == true
            VStack(alignment: .leading, spacing: 0) {
                Head("Energy", "\(Int(e))%", Look.energy(e, asleep: asleep), big: true)
                Text(Words.energy(e, asleep: asleep)).type(15, .regular, sub).row(20).padding(.top, 3)
            }
        }
    }

    @ViewBuilder private func week(_ day: Day) -> some View {
        if let w = day.week, w.count > 1 {
            let v = w.indices.map { i in i == w.count - 1 ? (m.state == .gone ? nil : day.strain?.score ?? w[i].strain) : w[i].strain }
            VStack(alignment: .leading, spacing: 0) {
                Head("Strain, last \(w.count) days")
                WeekBars(days: w.indices.map { i in .init(name: i == w.count - 1 ? "Today" : Words.weekday(day: w[i].day), value: v[i], text: v[i].map { String(format: "%.1f", $0) } ?? "–") },
                         top: max(12, v.compactMap { $0 }.max() ?? 0), dim: Color(0x54301A), hot: Look.orange, sub: sub)
            }
        }
    }
}
