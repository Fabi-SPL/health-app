import Foundation

// Every sentence and rounding in one place, so app, widget and pings say the same thing and tests can read it.
enum Words {
    static let berlin = TimeZone(identifier: "Europe/Berlin")!

    static func cal(_ tz: TimeZone) -> Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = tz; return c }

    // 24 hours, always two digits, in the given place
    static func clock(_ d: Date, _ tz: TimeZone = berlin) -> String {
        let c = cal(tz).dateComponents([.hour, .minute], from: d)
        return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
    static func clock(_ epoch: Double, _ tz: TimeZone = berlin) -> String { clock(Date(timeIntervalSince1970: epoch), tz) }

    static func weekday(_ d: Date, _ tz: TimeZone = berlin) -> String {
        ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"][cal(tz).component(.weekday, from: d) - 1]
    }
    // "2026-12-23" is a day, not a moment: read it at noon so no time zone moves it
    static func weekday(day: String) -> String {
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, let d = cal(berlin).date(from: DateComponents(year: p[0], month: p[1], day: p[2], hour: 12)) else { return "" }
        return weekday(d)
    }

    static func dur(_ min: Double) -> String {
        let m = Int(min.rounded())
        return m >= 60 ? String(format: "%dh %02dm", m / 60, m % 60) : "\(m)m"
    }
    static func colon(_ min: Double) -> String { let m = Int(min.rounded()); return String(format: "%d:%02d", m / 60, m % 60) }

    // How far his clock is from hers, right now: both change their clocks on different days
    static func ahead(_ now: Date, his: TimeZone = berlin, hers: TimeZone = .current) -> String {
        let s = his.secondsFromGMT(for: now) - hers.secondsFromGMT(for: now)
        if s == 0 { return "Berlin, same as yours" }
        let h = abs(s) / 3600, q = (abs(s) % 3600) / 900, part = ["", "¼", "½", "¾"][q]
        return "Berlin, \(h == 0 ? part : "\(h)\(part)") h \(s > 0 ? "ahead" : "behind")"
    }

    // since a moment, his time. Further back than today it names the day.
    static func since(_ d: Date, now: Date, tz: TimeZone = berlin) -> String {
        now.timeIntervalSince(d) > 20 * 3600 ? "\(weekday(d, tz)) \(clock(d, tz))" : clock(d, tz)
    }

    static func need(_ n: Night?) -> Double { let v = n?.needMin ?? 480; return v > 0 ? v : 480 }
    static func short(_ n: Night?) -> Bool { guard let n, let a = n.asleepMin else { return false }; return a / need(n) < 0.7 }
    static func sleep(_ n: Night?) -> String {
        guard let n, let a = n.asleepMin else { return "Not in yet" }
        let r = a / need(n)
        return r < 0.7 ? "Short night" : r < 0.85 ? "Okay night" : "Slept well"
    }
    static func energy(_ v: Double, asleep: Bool) -> String { asleep ? "Charging" : v >= 65 ? "Plenty" : v >= 40 ? "Okay" : "Low" }
    static func strain(_ v: Double, asleep: Bool) -> String { asleep ? "New day" : v >= 18 ? "Hard day" : v >= 14 ? "Solid day" : v >= 10 ? "Moderate" : "Light day" }
    static func recovery(_ v: Double) -> String { v >= 67 ? "Ready to push" : v >= 34 ? "Take it easy" : "Rest today" }

    static func one(_ now: Now?, _ day: Day?) -> String {
        guard let now else { return "Getting his day." }
        switch now.state {
        case .gone: return "Nothing live right now."
        case .asleep: return "Let him sleep."
        case .awake:
            guard let day, day.state == "on" else { return "Getting his day." }
            if let x = day.drink, let s = drunk(x, at: Date(timeIntervalSince1970: now.at)) { return s }
            if short(day.night) || (day.recovery?.score ?? 100) < 34 { return "Go easy on him today." }
            guard let e = day.energy else { return "He's up." }
            return e >= 60 ? "Good day for plans." : e >= 40 ? "Still has some left." : "Running low by now."
        }
    }

    static func line(_ now: Now?, _ day: Day?, at t: Date, live: Bool = true) -> String {
        guard let now else { return "One moment" }
        // a band that lost the phone for a few minutes is nothing to worry about: say how old the last pulse is
        if !live, now.state != .gone, let d = now.seenAt, t.timeIntervalSince(d) >= 60 { return "\(now.state == .asleep ? "Asleep" : "Awake"), last pulse \(Int(t.timeIntervalSince(d) / 60)) min ago" }
        switch now.state {
        case .gone: return now.seenAt.map { "Last seen \(since($0, now: t)) his time" } ?? "No signal"
        case .asleep:
            guard let s = day?.asleepSince ?? day?.live?.from else { return "Asleep" }
            return "Asleep since \(clock(s)) his time"
        case .awake:
            guard let up = day?.night?.to, day?.asleep != true, t > up, t.timeIntervalSince(up) < 22 * 3600 else { return "Awake" }
            return "Up since \(clock(up)) his time"
        }
    }

    // What became of her last heart. nil: nothing to say, the idle line stays.
    static func heart(_ h: Heart?, state: HisState, pulseShown: Bool, at t: Date) -> (text: String, back: Bool)? {
        guard let h else { return nil }
        switch h.state {
        case "tapped_back":
            guard let b = h.tappedBackAt, t.timeIntervalSince(b) < 1800 else { return nil }
            return ("He tapped back", true)
        case "delivered":
            guard let d = h.deliveredAt else { return nil }
            let s = t.timeIntervalSince(d)
            if s < 8 { return ("His wrist buzzed", false) }
            if s < 180, !pulseShown, state == .awake { return ("His pulse is coming back", false) }
            return s < 1800 ? ("No tap back yet", false) : nil
        case "waiting":
            if state == .asleep { return ("He gets it when he's up", false) }
            if state == .gone { return ("He gets it when he's back", false) }
            return t.timeIntervalSince(h.sentAt) < 45 ? ("On its way", false) : ("Waiting for his band", false)
        default: return nil
        }
    }

    // Two taps of his out of nowhere. After two hours the idle line is back.
    static func hello(_ d: Date?, at t: Date) -> String? {
        guard let d else { return nil }
        let min = Int(t.timeIntervalSince(d) / 60)
        return min >= 120 ? nil : min >= 60 ? "He thought of you 1 h ago" : min >= 1 ? "He thought of you \(min) min ago" : "He thought of you just now"
    }

    // The drunk meter. A reading older than 20 minutes is no reading, only its time is left.
    struct Drunk: Equatable { var title: String; var line: String; var more: [String]; var trend: String?; var full: Double? }
    private static func fresh(_ x: Drink, at t: Date) -> Double? { x.at.flatMap { t.timeIntervalSince($0) <= 1200 ? x.score.map { min(100, max(0, $0)) } : nil } }
    static func drink(_ x: Drink, at t: Date, us: Bool = Locale.current.measurementSystem == .us) -> Drunk {
        // the tester says per mille, her country counts in percent
        let blew = x.blew.flatMap { v in x.blewAt.map { "Blew \(us ? String(format: "%.2f%%", v / 10) : String(format: "%.1f ‰", v)) at \(clock($0))" } }
        guard let v = fresh(x, at: t) else { return Drunk(title: "No reading right now", line: x.at.map { "Last one at \(clock($0)) his time" } ?? "It comes back by itself", more: [blew].compactMap { $0 }, trend: nil, full: nil) }
        let number = x.look == "number"
        return Drunk(title: number ? "\(Int(v.rounded())) of 100" : x.label ?? "\(Int(v.rounded())) of 100", line: number ? "The higher, the more drunk." : x.words ?? "The higher, the more drunk.",
                     more: ["Read at \(clock(x.at!)) his time"] + [blew].compactMap { $0 }, trend: ["rising": "going up", "steady": "steady", "falling": "going down"][x.trend ?? ""], full: v / 100)
    }
    private static func drunk(_ x: Drink, at t: Date) -> String? {
        guard let v = fresh(x, at: t) else { return nil }
        if x.look == "number" || x.label == nil { return "Drunk meter at \(Int(v.rounded()))." }
        return x.stage == 0 ? "Drinks tonight." : "\(x.label!) tonight."
    }

    static func usual(_ v: Double, _ r: [Double]?) -> String? {
        guard let r, r.count == 2 else { return nil }
        return v < r[0].rounded() ? "Below usual" : v > r[1].rounded() ? "Above usual" : "As usual"
    }

    static func often(_ n: Double?) -> String? {
        guard let n else { return nil }
        if n <= 0 { return "Lately that never happened." }
        if n < 1 { return "Lately that was less than one night a month." }
        let k = Int(n.rounded())
        return "Lately that was about \(k) night\(k == 1 ? "" : "s") a month."
    }
    static func hours(_ min: Int) -> String { min == 390 ? "6½ hours" : "\(min / 60) hours" }

    // Pings. The server only sends which one it is, the words are made here on her phone.
    static func ping(_ kind: String, _ day: Day?) -> (title: String, body: String) {
        switch kind {
        case "a": return ("Fabi is asleep", day?.asleepSince.map { "Since \(clock($0)) his time" } ?? "Sweet dreams to him")
        case "r":
            if let m = day?.night?.asleepMin { return ("Fabi slept \(dur(m))", "Go easy on him today") }
            return ("Fabi had a rough night", "Go easy on him today")
        case "b": return ("Fabi tapped back", "Two taps on his band")
        case "h": return ("Fabi thought of you", "Two taps on his band")
        default: return ("Fabi", "Open to see how he is")
        }
    }

    static func widget(_ now: Now, _ day: Day?, at t: Date) -> (title: String, lines: [String]) {
        switch now.state {
        case .gone: return ("No signal", [now.seenAt.map { "Last seen \(since($0, now: t))" } ?? "Nothing live", "his time"])
        case .asleep: return ("Asleep", [(day?.asleepSince ?? day?.live?.from).map { "Since \(clock($0))" } ?? "Let him sleep", "his time"])
        case .awake:
            let n = day?.night, e = day?.energy
            let title = short(n) || (day?.recovery?.score ?? 100) < 34 ? "Tired today" : (e ?? 100) < 40 ? "Running low" : "Good day"
            var l: [String] = []
            if let a = n?.asleepMin { l.append("Slept \(dur(a))") }
            if let r = day?.recovery?.score { l.append("Recovery \(Int(r))") }
            if l.isEmpty { l.append("He's up") }
            return (title, l)
        }
    }

    // The code as she types it: 10 letters and digits, shown in two halves
    static func code(_ s: String) -> String { String(s.uppercased().unicodeScalars.filter { ("A"..."Z").contains(Character($0)) || ("0"..."9").contains(Character($0)) }.map(Character.init).prefix(10)) }
}
