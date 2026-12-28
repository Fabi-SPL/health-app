import SwiftUI

extension View {
    // one line of text in a fixed height, shrinking before it breaks
    func row(_ h: Double) -> some View { lineLimit(1).minimumScaleFactor(0.7).frame(height: h) }
}

struct NowView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    private let sub = Look.mute, rule = Color(0x3A242B)

    var body: some View {
        let t = room.tight, g = room.g
        Page(room: room, tab: .now) {
            VStack(spacing: 0) {
                TimelineView(.periodic(from: .now, by: 1)) { tl in head(tl.date) }
                Orb(size: room.orb).padding(.top, t ? 11 : 8 + g).padding(.bottom, t ? 9 : g)
                TimelineView(.periodic(from: .now, by: 0.5)) { tl in felt(m.felt(at: tl.date)) }.padding(.top, t ? 3 : g)
                strip.padding(.horizontal, 20).padding(.top, t ? 7 : g + 2)
                Text(m.state == .gone && m.now != nil ? Words.one(gone, m.day) : Words.one(m.now, m.day)).type(t ? 20 : 22, .bold).tracking(-0.3).row(t ? 25 : 28).padding(.top, t ? 9 : 4 + g).padding(.horizontal, 20)
                rings.padding(.top, t ? 9 : 14).padding(.horizontal, 20)
            }
            if m.now != nil, let day = m.day, day.state == "on" {
                VStack(alignment: .leading, spacing: 36) {
                    drunk(day)
                    pulse(day)
                    recovery(day)
                    tonight(day)
                }
                .padding(.top, t ? 15 : g + 12).padding(.horizontal, 20).id("mid")
            }
        }
    }

    private var gone: Now { var n = m.now!; n.state = .gone; return n }

    // ---------- top
    private func head(_ d: Date) -> some View {
        let t = room.tight
        return VStack(spacing: 0) {
            Group {
                if m.isSample {
                    Menu {
                        ForEach(m.samples) { s in Button { m.startSample(s.id) } label: { if s.id == m.sampleID { Label(s.name, systemImage: "checkmark") } else { Text(s.name) } } }
                    } label: {
                        HStack(spacing: 7) { Text("Fabi").type(t ? 34 : 40, .bold).tracking(-0.9); Image(systemName: "chevron.down").font(.system(size: 14, weight: .bold)).foregroundStyle(Look.soft) }
                    }.accessibilityIdentifier("days")
                } else { Text("Fabi").type(t ? 34 : 40, .bold).tracking(-0.9) }
            }.frame(height: t ? 38 : 46)
            HStack(spacing: 8) { Circle().fill(dot).frame(width: 10, height: 10); Text(m.line(at: d)).type(t ? 16 : 17, .medium, Look.soft) }.row(t ? 21 : 24).accessibilityElement(children: .combine).accessibilityIdentifier("line")
            clock(d).padding(.top, t ? 6 : room.g)
        }
        .padding(.top, room.top + (t ? 4 : room.g)).padding(.horizontal, 20)
    }
    private var dot: Color {
        switch m.state {
        case .awake: return Words.short(m.day?.night) || (m.day?.recovery?.score ?? 100) < 34 ? Look.yellow : Look.green
        case .asleep: return Color(0x8B7BFF)
        default: return Color(0x8D7F85)
        }
    }

    private func clock(_ d: Date) -> some View {
        let at = m.moment(d), c = Words.cal(Words.berlin).dateComponents([.hour, .minute, .second], from: at)
        return HStack(spacing: 12) {
            Face(h: c.hour ?? 0, min: c.minute ?? 0, sec: c.second ?? 0).frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 0) { Text("His time").type(16, .semibold).row(20); Text(m.isSample ? "Berlin, sample time" : Words.ahead(at)).type(14, .regular, Look.mute).row(18) }
            Spacer(minLength: 0)
            Text(Words.clock(at)).type(30, .bold).tracking(-0.7).fixedSize()
        }
        .padding(.leading, 10).padding(.trailing, 17).frame(height: room.tight ? 48 : 56).background(Look.card, in: .rect(cornerRadius: 18)).accessibilityElement(children: .combine).accessibilityIdentifier("clock")
    }

    private func felt(_ f: (text: String, back: Bool, idle: Bool)) -> some View {
        HStack(spacing: 7) {
            if f.back { HeartShape().fill(Look.pink).frame(width: 18, height: 18) }
            Text(f.text).type(17, .semibold)
        }
        .frame(height: 22).padding(.vertical, room.tight ? 5 : 8).padding(.horizontal, room.tight ? 16 : 18).background(Look.card, in: .capsule)
        .contentTransition(.opacity).animation(.easeOut(duration: 0.25), value: f.text)
        .accessibilityElement(children: .combine).accessibilityIdentifier("felt").accessibilityAddTraits(.updatesFrequently)
    }

    // Shows what her finger does while it does it, and what went out for a minute after
    private var strip: some View {
        TimelineView(.animation(minimumInterval: m.making == nil ? 0.5 : 1 / 30)) { tl in
            let list = m.strip(at: tl.date), words = list.map(Press.words) ?? "Hold it longer or tap it a few times"
            VStack(spacing: 7) {
                Group {
                    if let list { PressBars(list: list) } else {
                        HStack(spacing: 20) { mark(48); HStack(spacing: 6) { mark(10); mark(10); mark(10) } }
                    }
                }.frame(height: 12)
                Text(words).type(15, .medium, list == nil ? Look.soft : .white).row(18)
            }
            .padding(.horizontal, 18).frame(maxWidth: .infinity).frame(height: room.tight ? 50 : 60)
            .background(list == nil ? Look.card : Color(0x4A2029), in: .rect(cornerRadius: 18))
            .accessibilityElement(children: .ignore).accessibilityLabel(words).accessibilityIdentifier("strip")
        }
    }
    private func mark(_ w: Double) -> some View { Capsule().fill(Look.pink).frame(width: w, height: 10) }

    // ---------- three rings
    private var rings: some View {
        let day = m.day, asleep = m.state == .asleep, on = m.state == .awake || asleep, n = asleep ? day?.live : day?.night
        let none = day == nil ? "One moment" : "No signal"
        return HStack(alignment: .top, spacing: 0) {
            ring(.sleep, "Sleep", n?.asleepMin.map { $0 / Words.need(n) }, Look.purple, n?.asleepMin.map { Words.colon($0) }, day == nil ? none : n?.asleepMin == nil ? (asleep ? "Just fell asleep" : "Not in yet") : asleep ? "So far" : Words.sleep(n))
            ring(.day, "Energy", on ? day?.energy.map { $0 / 100 } : nil, Look.energy(day?.energy ?? 0, asleep: asleep), on ? day?.energy.map { "\(Int($0))" } : nil, on ? day?.energy.map { Words.energy($0, asleep: asleep) } ?? (day == nil ? none : "Not in yet") : none)
            ring(.day, "Strain", on ? day?.strain.map { $0.score / 21 } : nil, Look.orange, on ? day?.strain.map { String(format: "%.1f", $0.score) } : nil, on ? day?.strain.map { Words.strain($0.score, asleep: asleep) } ?? (day == nil ? none : "Not in yet") : none)
        }
    }
    private func ring(_ to: AppModel.Tab, _ name: String, _ share: Double?, _ c: Color, _ text: String?, _ word: String) -> some View {
        Button { m.tab = to } label: {
            VStack(spacing: 0) {
                Ring(share: text == nil ? nil : share, color: c, text: text ?? "–", size: room.ring, font: room.tight ? 20 : 23)
                Text(name).type(16, .semibold).row(20).padding(.top, room.tight ? 4 : 7)
                Text(word).type(14, .regular, Look.mute).row(18)
            }.frame(maxWidth: .infinity).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityElement(children: .ignore).accessibilityLabel("\(name), \(text ?? "no number"), \(word)").accessibilityIdentifier("ring-\(name)")
    }

    // ---------- drunk meter, only on an evening he said it himself
    @ViewBuilder private func drunk(_ day: Day) -> some View {
        if let x = day.drink, day.asleep != true, m.state != .asleep {
            TimelineView(.periodic(from: .now, by: 30)) { tl in
                let d = Words.drink(x, at: m.moment(tl.date))
                VStack(alignment: .leading, spacing: 0) {
                    Head("Drunk meter", d.trend, sub)
                    HStack(spacing: 18) {
                        Glass(full: d.full).frame(width: 74, height: 96)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.title).type(d.full == nil ? 19 : 27, .bold).tracking(-0.4).fixedSize(horizontal: false, vertical: true)
                            Text(d.line).type(16, .regular, Look.soft).fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 1) { ForEach(d.more, id: \.self) { Text($0).type(14, .regular, sub).row(18) } }.padding(.top, 5)
                        }
                        Spacer(minLength: 0)
                    }.padding(.init(top: 15, leading: 18, bottom: 15, trailing: 12)).background(Look.card, in: .rect(cornerRadius: 18)).padding(.top, 12)
                    Text("A rough guess from his pulse. It says nothing about driving.").type(14, .regular, sub).fixedSize(horizontal: false, vertical: true).padding(.top, 9)
                }.accessibilityElement(children: .combine).accessibilityIdentifier("drunk")
            }
        }
    }

    // ---------- pulse
    @ViewBuilder private func pulse(_ day: Day) -> some View {
        let night = day.asleep == true
        if let q = night ? day.live?.pulse : day.pulseDay, q.points.count > 1, let end = q.points.last, let first = q.points.first {
            let x = night ? q.low : q.high, live = m.state == .awake || m.state == .asleep
            VStack(alignment: .leading, spacing: 0) {
                Head(night ? "Pulse tonight" : "Pulse today", night ? "lowest \(Int(q.low.v))" : "average \(Int(q.avg))", sub)
                Curve(points: q.points, lo: night ? min(36, q.low.v - 10) : min(48, q.low.v - 6), hi: max(night ? 74 : 104, q.high.v + 12), color: Look.pink,
                      marks: [.init(dot: x, word: "\(Int(x.v))", below: night)] + (live && end.t - x.t > (end.t - first.t) * 0.06 ? [.init(dot: end)] : []),
                      last: live ? "now" : Words.clock(end.t), back: Look.nowBack, sub: sub, rule: rule,
                      say: "His pulse from \(Words.clock(first.t)) to \(Words.clock(end.t)), average \(Int(q.avg)), \(night ? "lowest" : "highest") \(Int(x.v))")
            }
        }
    }

    // ---------- recovery
    @ViewBuilder private func recovery(_ day: Day) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Head("Recovery")
            if let r = day.recovery {
                if let s = r.score { HStack(spacing: 18) {
                    Ring(share: s / 100, color: Look.recovery(s), text: "\(Int(s))", size: 92, font: 27)
                    VStack(alignment: .leading, spacing: 2) { Text(Words.recovery(s)).type(19, .bold, Look.recovery(s)); Text("High HRV and a low resting pulse mean he is rested.").type(15, .regular, sub).fixedSize(horizontal: false, vertical: true) }
                }.padding(.top, 14) }
                if let v = r.hrv { Fact(name: "HRV", value: v, text: "\(Int(v)) ms", range: r.usual?.hrv, show: { "\(Int($0.rounded()))" }, more: true, sub: sub) }
                if let v = r.rest { Fact(name: "Resting pulse", value: v, text: "\(Int(v)) bpm", range: r.usual?.rest, show: { "\(Int($0.rounded()))" }, more: false, sub: sub) }
                if let v = day.night?.asleepMin { Fact(name: "Sleep", value: v, text: Words.dur(v), range: r.usual?.sleepMin, show: { Words.dur($0) }, more: true, sub: sub) }
                if let v = r.breath { Fact(name: "Breathing", value: v, text: String(format: "%.1f /min", v), range: r.usual?.breath, show: { "\(Int($0.rounded()))" }, more: false, sub: sub) }
            } else {
                let night = day.asleep == true
                HStack(spacing: 18) {
                    Ring(share: nil, color: sub, text: "–", size: 92, font: 27)
                    VStack(alignment: .leading, spacing: 2) { Text(night ? "Counted in the morning" : "Not in yet").type(19, .bold); Text(night ? "From tonight's sleep, HRV and resting pulse." : "It comes a little after he gets up.").type(15, .regular, sub).fixedSize(horizontal: false, vertical: true) }
                }.padding(.top, 14)
            }
        }
    }

    // ---------- tonight
    @ViewBuilder private func tonight(_ day: Day) -> some View {
        if let t = day.tonight {
            let night = day.asleep == true
            VStack(alignment: .leading, spacing: 0) {
                Head(night ? "In the morning" : "Tonight")
                HStack(spacing: 9) {
                    if !night, let b = t.bedBy {
                        let away = TimeZone.current.secondsFromGMT(for: b) != Words.berlin.secondsFromGMT(for: b)
                        tile("In bed by", Words.clock(b), away && !m.isSample ? "that is \(Words.clock(b, .current)) for you" : t.sleepMin.map { "gets him \(Words.dur($0))" } ?? "his time")
                    }
                    let gone = m.state == .gone
                    tile("Smart alarm", gone ? "Off" : t.alarm == "armed" ? "Armed" : t.alarm == "later" ? "Tonight" : "Off",
                         gone ? "needs his band" : t.alarm == "armed" ? (night ? t.alarmAt.map { "around \(Words.clock($0))" } ?? "rings in light sleep" : "rings in light sleep") : t.alarm == "later" ? "set in the evening" : "no alarm set")
                }.padding(.top, 12)
            }
        }
    }
    private func tile(_ a: String, _ b: String, _ c: String) -> some View {
        VStack(alignment: .leading, spacing: 0) { Text(a).type(15, .medium, Look.soft).row(19); Text(b).type(27, .bold).tracking(-0.5).row(34); Text(c).type(14, .regular, sub).row(18) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.init(top: 13, leading: 15, bottom: 14, trailing: 10)).background(Look.card, in: .rect(cornerRadius: 18)).accessibilityElement(children: .combine)
    }
}

struct Head: View {
    let title: String, value: String?, sub: Color, big: Bool
    init(_ t: String, _ v: String? = nil, _ sub: Color = Look.mute, big: Bool = false) { title = t; value = v; self.sub = sub; self.big = big }
    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).type(20, .bold).tracking(-0.2).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if let value { Text(value).type(big ? 20 : 17, big ? .bold : .semibold, sub) }
        }.row(25)
    }
}

// A glass that is as full as he is. Empty and dashed: no reading
struct Glass: View {
    let full: Double?
    var body: some View {
        Canvas { c, s in
            let k = min(s.width / 74, s.height / 96), line = Color(0xF3DFD6)
            func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x * k, y: y * k) }
            // the mug: a little wider at the top, round at the foot
            var cup = Path()
            cup.move(to: p(5, 5)); cup.addLine(to: p(9, 84))
            cup.addQuadCurve(to: p(16, 91), control: p(9.4, 91)); cup.addLine(to: p(44, 91)); cup.addQuadCurve(to: p(51, 84), control: p(50.6, 91))
            cup.addLine(to: p(55, 5)); cup.closeSubpath()
            var ear = Path()
            ear.move(to: p(54, 24)); ear.addCurve(to: p(52, 66), control1: p(76, 22), control2: p(75, 66))
            let ink = StrokeStyle(lineWidth: 4 * k, lineCap: .round, lineJoin: .round, dash: full == nil ? [1, 8 * k] : [])
            c.stroke(ear, with: .color(line.opacity(full == nil ? 0.5 : 1)), style: ink)
            if let full {
                // never quite empty, he is drinking, and never over the rim
                let top = 89 - 74 * max(0.05, min(1, full))
                c.drawLayer { l in
                    l.clip(to: cup)
                    l.fill(Path(CGRect(x: 0, y: top * k, width: 60 * k, height: (96 - top) * k)), with: .color(Look.yellow))
                    if full > 0.08 { l.fill(Path(CGRect(x: 0, y: (top - 1) * k, width: 60 * k, height: 8 * k)), with: .color(Color(0xFFF6E6))) }
                    for (x, y) in [(20.0, 80.0), (38, 72), (26, 60), (41, 50), (19, 42), (33, 32)] where y > top + 14 { l.fill(Path(ellipseIn: CGRect(x: (x - 1.8) * k, y: (y - 1.8) * k, width: 3.6 * k, height: 3.6 * k)), with: .color(.white.opacity(0.55))) }
                }
            }
            c.stroke(cup, with: .color(line.opacity(full == nil ? 0.5 : 1)), style: ink)
        }.accessibilityHidden(true)
    }
}

// One value against the range it usually sits in
struct Fact: View {
    let name: String, value: Double, text: String, range: [Double]?, show: (Double) -> String, more: Bool, sub: Color
    var body: some View {
        let side = Words.usual(value, range), fine = side == "As usual" || side == (more ? "Above usual" : "Below usual")
        VStack(spacing: 0) {
            HStack { Text(name).type(17, .semibold); Spacer(); Text(text).type(17, .bold) }.row(22)
            if let r = range, r.count == 2, let side {
                HStack { Text("usually \(show(r[0])) to \(show(r[1]))").type(14, .regular, sub); Spacer(); Text(side).type(14, .semibold, fine ? Color(0x6FDCA0) : Look.yellow) }.row(19)
                GeometryReader { g in
                    let w = g.size.width, x = max(0.03, min(0.97, 0.38 + (r[1] > r[0] ? (value - r[0]) / (r[1] - r[0]) : 0.5) * 0.24))
                    ZStack(alignment: .leading) {
                        Capsule().fill(Look.card)
                        Capsule().fill(Color(0x5E3440)).frame(width: w * 0.24).offset(x: w * 0.38)
                        Circle().fill(.white).frame(width: 14, height: 14).background { Circle().fill(Look.nowBack).padding(-3.5) }.position(x: w * x, y: 3)
                    }
                }.frame(height: 6).padding(.top, 9)
            }
        }.padding(.top, 20).accessibilityElement(children: .ignore).accessibilityLabel("\(name), \(text)\(side.map { ", " + $0.lowercased() } ?? "")")
    }
}

// The small watch face, light by day and dark by night over there
struct Face: View {
    let h: Int, min: Int, sec: Int
    var body: some View {
        let light = h >= 7 && h < 19, ink = light ? Color(0x2A0E16) : Color(0xFFE3E8)
        Canvas { c, s in
            let k = s.width / 40
            func hand(_ a: Double, _ from: Double, _ to: Double, _ w: Double, _ col: Color, _ o: Double = 1) {
                let r = (a - 90) * .pi / 180
                var p = Path(); p.move(to: CGPoint(x: (20 + cos(r) * from) * k, y: (20 + sin(r) * from) * k)); p.addLine(to: CGPoint(x: (20 + cos(r) * to) * k, y: (20 + sin(r) * to) * k))
                c.stroke(p, with: .color(col.opacity(o)), style: StrokeStyle(lineWidth: w * k, lineCap: .round))
            }
            c.fill(Path(ellipseIn: CGRect(origin: .zero, size: s)), with: .color(light ? Color(0xFFF3F5) : Color(0x4A2A33)))
            for i in 0..<4 { hand(Double(i) * 90, 12.5, 16, 1.7, ink, 0.55) }
            hand(Double(h % 12) * 30 + Double(min) / 2, 0, 8, 3.2, ink)
            hand(Double(min) * 6, 0, 12.5, 2.2, ink)
            hand(Double(sec) * 6, -3.5, 14, 1.1, Look.heart)
            c.fill(Path(ellipseIn: CGRect(x: 18.1 * k, y: 18.1 * k, width: 3.8 * k, height: 3.8 * k)), with: .color(Look.heart))
        }.accessibilityHidden(true)
    }
}
