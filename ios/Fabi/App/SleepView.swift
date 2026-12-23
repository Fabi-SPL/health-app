import SwiftUI

// What Sleep and Day show while there is nothing to draw
struct Quiet: View {
    @Environment(AppModel.self) private var m
    let room: Room
    var kept = false
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: kept ? "lock.fill" : m.state == .paused ? "pause.fill" : m.wire == .loading || m.wire == .fine ? "hourglass" : "wifi.slash").font(.system(size: 32, weight: .semibold)).foregroundStyle(Color(0xCDBFC4)).opacity(0.7)
            Text(kept ? "Private" : m.state == .paused ? "On a break" : m.wire == .offline ? "No connection" : m.wire == .down ? "No answer right now" : "One moment").type(24, .bold).padding(.top, 14)
            Text(kept ? "He keeps this one to himself." : m.state == .paused ? "He paused this for now." : m.wire == .loading || m.wire == .fine ? "Getting his day." : "It comes back by itself.").type(17, .regular, Color(0xCDBFC4))
        }
        .multilineTextAlignment(.center).frame(maxWidth: .infinity).padding(.top, room.h * 0.24).accessibilityElement(children: .combine).accessibilityIdentifier("empty")
    }
}

struct SleepView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    private let sub = Color(0xA39BC4), rule = Color(0x2B2547)

    var body: some View {
        Page(room: room, tab: .sleep) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Sleep").type(34, .bold).tracking(-0.7).frame(height: 41).accessibilityIdentifier("title-sleep").accessibilityAddTraits(.isHeader)
                if let day = m.day, day.state == "on", m.state != .paused, m.off("sleep") { Quiet(room: room, kept: true) } else if let day = m.day, day.state == "on", m.state != .paused {
                    if day.asleep == true { night(day.live, live: true) } else { night(day.night, live: false) }
                    VStack(alignment: .leading, spacing: 36) {
                        overnight(day)
                        week(day)
                        beds(day)
                    }.padding(.top, 36).id("mid")
                } else { Quiet(room: room) }
            }.padding(.top, room.top + 12).padding(.horizontal, 20)
        }
    }

    @ViewBuilder private func night(_ n: Night?, live: Bool) -> some View {
        if let n, let min = n.asleepMin {
            let need = Words.need(n), h = Int(min) / 60, all = min + (n.awake ?? 0)
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        if h > 0 { big("\(h)"); small("h"); Color.clear.frame(width: 10, height: 1) }
                        big(h > 0 ? String(format: "%02d", Int(min) % 60) : "\(Int(min))"); small("m")
                    }.frame(height: 72)
                    Text(live ? "Asleep now" : Words.sleep(n)).type(19, .semibold, Look.purple).row(25)
                }.accessibilityElement(children: .ignore).accessibilityLabel("\(Words.dur(min)), \(live ? "asleep now" : Words.sleep(n))")
                Spacer(minLength: 8)
                if !live, let s = n.score { VStack(alignment: .trailing, spacing: 0) { Text("Score").type(15, .semibold, sub).row(19); Text("\(Int(s))").type(44, .bold, Look.purple).tracking(-1.3).row(48) }.padding(.top, 6).accessibilityElement(children: .combine) }
            }.padding(.top, 18)
            GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(Color(0x241F42)); Capsule().fill(Look.purple).frame(width: Swift.min(1, min / need) * g.size.width) } }.frame(height: 9).padding(.top, 26).accessibilityHidden(true)
            HStack {
                Text("\(Int((min / need * 100).rounded()))% of his \(need.truncatingRemainder(dividingBy: 60) == 0 ? "\(Int(need) / 60)h" : Words.dur(need)) need")
                Spacer()
                if all > 0, n.awake != nil { Text("\(Int((min / all * 100).rounded()))% of the time asleep") }
            }.type(14, .regular, sub).row(18).padding(.top, 8)
            if let p = n.parts, p.count > 1, !live || n.settled == true { stages(n, p, live, min) } else if !m.off("stages"), !(live && m.off("times")) {
                Text(live ? "Stages come later in the night." : "No stages for this night.").type(15, .regular, sub).padding(.top, 26)
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text(live ? m.off("times") ? "Asleep now" : "Just fell asleep" : "No sleep counted yet").type(24, .bold)
                Text(live ? m.off("times") ? "The hours come when he is up." : "Numbers come in a few minutes." : "It comes a little after he gets up.").type(17, .regular, sub)
            }.padding(.top, 26).accessibilityElement(children: .combine).accessibilityIdentifier("no-night")
        }
    }
    private func big(_ s: String) -> some View { Text(s).type(68, .bold).tracking(-2.4) }
    private func small(_ s: String) -> some View { Text(s).type(32, .semibold, Color(0xB7ADE6)) }

    @ViewBuilder private func stages(_ n: Night, _ p: [Part], _ live: Bool, _ min: Double) -> some View {
        Stages(parts: p).padding(.top, 26)
        HStack { Text(n.from.map { Words.clock($0) } ?? ""); Spacer(); Text(live ? "now" : n.to.map { Words.clock($0) } ?? "") }.type(14, .regular, sub).row(18).padding(.top, 8)
        let woke = p.filter { $0.kind == .awake }.count
        HStack(alignment: .top) {
            leg("Deep", n.deep, min, Color(0xA98CFF)); Spacer(minLength: 4)
            leg("Light", n.light, min, Color(0x8AA6FF)); Spacer(minLength: 4)
            leg("Dreaming", n.dreaming, min, Color(0x59C7FF)); Spacer(minLength: 4)
            leg("Awake", n.awake, nil, Color(0xFF9F7A), woke == 1 ? "1 time" : "\(woke) times")
        }.padding(.top, 22)
    }
    private func leg(_ name: String, _ v: Double?, _ of: Double?, _ c: Color, _ word: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(name).type(14, .semibold, c).row(18)
            Text(v.map { $0 > 0 ? Words.dur($0) : "–" } ?? "–").type(19, .bold).tracking(-0.3).row(25)
            Text(word ?? (of ?? 0 > 0 ? "\(Int(((v ?? 0) / of! * 100).rounded()))%" : "–")).type(14, .regular, sub).row(18)
        }.fixedSize(horizontal: true, vertical: false).accessibilityElement(children: .combine)
    }

    @ViewBuilder private func overnight(_ day: Day) -> some View {
        let live = day.asleep == true
        if let q = live ? day.live?.pulse : day.night?.pulse, q.points.count > 1, let a = q.points.first, let b = q.points.last {
            VStack(alignment: .leading, spacing: 0) {
                Head("Pulse overnight", "lowest \(Int(q.low.v))", sub)
                Curve(points: q.points, lo: min(34, q.low.v - 12), hi: max(78, q.high.v + 6), color: Look.pink, marks: [.init(dot: q.low, word: Words.clock(q.low.t), below: true)], last: live ? "now" : Words.clock(b.t),
                      back: Look.sleepBack, sub: sub, rule: rule, say: "His pulse from \(Words.clock(a.t)) to \(Words.clock(b.t)), lowest \(Int(q.low.v)) at \(Words.clock(q.low.t))")
            }
        }
    }

    // today's bar follows the running night once it is steady
    private func today(_ day: Day) -> Double? { day.asleep == true && day.live?.settled == true ? day.live?.asleepMin : nil }

    @ViewBuilder private func week(_ day: Day) -> some View {
        if let w = day.week, w.count > 1 {
            let v = w.indices.map { i in w[i].asleepMin ?? (i == w.count - 1 ? today(day) : nil) }
            VStack(alignment: .leading, spacing: 0) {
                Head("Last \(w.count) nights")
                WeekBars(days: w.indices.map { i in .init(name: i == w.count - 1 ? "Today" : Words.weekday(day: w[i].day), value: v[i], text: v[i].map { Words.dur($0) } ?? "–") },
                         top: max(540, v.compactMap { $0 }.max() ?? 0), dim: Color(0x372F66), hot: Look.purple, sub: sub)
            }
        }
    }

    // ---------- when he went to bed and got up, minutes from midnight of that day over there
    private struct Bed { var name: String, a: Double?, b: Double?, last: Bool }
    @ViewBuilder private func beds(_ day: Day) -> some View {
        if let w = day.week, w.count > 1, !m.off("times") {
            let list: [Bed] = w.indices.map { i in
                let last = i == w.count - 1, live = last && day.asleep == true
                let from = w[i].from ?? (live ? day.live?.from ?? day.asleepSince : nil), to = w[i].to ?? (live ? day.madeAt : nil)
                return Bed(name: last ? "Today" : Words.weekday(day: w[i].day), a: from.map { minute($0, w[i].day) }, b: to.map { minute($0, w[i].day) }, last: last)
            }
            let lo = (min(0, list.compactMap(\.a).min() ?? 0) / 180).rounded(.down) * 180, hi = (max(720, list.compactMap(\.b).max() ?? 720) / 180).rounded(.up) * 180
            let starts = list.dropLast().compactMap(\.a), step = (hi - lo) / 180 > 5 ? 360.0 : 180.0
            VStack(alignment: .leading, spacing: 0) {
                Head("Bed and wake", starts.isEmpty ? nil : "asleep around \(label(starts.reduce(0, +) / Double(starts.count)))", sub)
                VStack(spacing: 0) {
                    ForEach(list.indices, id: \.self) { i in
                        let x = list[i]
                        HStack(spacing: 0) {
                            Text(x.name).type(14, .regular, x.last ? .white : sub).lineLimit(1).fixedSize().frame(width: 52, alignment: .leading)
                            GeometryReader { g in
                                Capsule().fill(Color(0x1B1730))
                                if let a = x.a, let b = x.b, b > a { Capsule().fill(x.last ? Look.purple : Color(0x4A4088)).frame(width: max(13, (b - a) / (hi - lo) * g.size.width)).offset(x: (a - lo) / (hi - lo) * g.size.width) }
                            }.frame(height: 13)
                        }.frame(height: 30).accessibilityElement(children: .ignore).accessibilityLabel(x.a == nil ? "\(x.name), no sleep counted" : "\(x.name), \(label(x.a!)) to \(x.b.map(label) ?? "now")")
                    }
                    GeometryReader { g in
                        ForEach(Array(stride(from: lo, through: hi, by: step)), id: \.self) { t in
                            Text(label(t)).type(14, .regular, sub).fixedSize().position(x: min(max((t - lo) / (hi - lo) * g.size.width, 18), g.size.width - 18), y: 9)
                        }
                    }.frame(height: 18).padding(.top, 3).padding(.leading, 52).accessibilityHidden(true)
                }.padding(.top, 10)
            }
        }
    }
    private func minute(_ d: Date, _ day: String) -> Double {
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, let zero = Words.cal(Words.berlin).date(from: DateComponents(year: p[0], month: p[1], day: p[2])) else { return 0 }
        return d.timeIntervalSince(zero) / 60
    }
    private func label(_ m: Double) -> String { let x = (Int(m.rounded()) % 1440 + 1440) % 1440; return String(format: "%02d:%02d", x / 60, x % 60) }
}
