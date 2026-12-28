import SwiftUI
import Observation
import UserNotifications
import WidgetKit

struct Samples: Decodable {
    struct One: Decodable, Identifiable { var id: String; var name: String; var now: Now; var day: Day }
    var pings: Pings
    var days: [One]
    var drink: Drink
    static let all: Samples? = {
        guard let u = Bundle.main.url(forResource: "samples", withExtension: "json"), let d = try? Data(contentsOf: u), var s = try? Door.decoder.decode(Samples.self, from: d) else { return nil }
        // the evening out gets its meter here: read 2 minutes ago, blown 18 minutes ago
        if let i = s.days.firstIndex(where: { $0.id == "evening" }) {
            s.drink.at = Date(timeIntervalSince1970: s.days[i].now.at - 120); s.drink.blewAt = Date(timeIntervalSince1970: s.days[i].now.at - 1080)
            s.days[i].day.drink = s.drink
        }
        return s
    }()
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    enum Stage: Equatable { case welcome, askPings, live, sample }
    enum Wire: Equatable { case loading, fine, offline, down }
    enum Tab: Int, CaseIterable { case now, sleep, day }

    var stage: Stage = .welcome
    var wire: Wire = .loading
    var tab: Tab = .now { didSet { if tab == .now, oldValue != .now { startNow() } } }
    var now: Now?
    var day: Day?
    var pings: Pings?
    var settingsOpen = false

    // sign in
    var code = ""
    var codeNote: String?
    var busy = false

    // the press. Times in seconds from her first touch
    struct Making {
        var from: Date, done: [[Double]] = [], down: Double? = nil
        var still: Double? = nil          // pictures only: time stands here
        func time(_ d: Date) -> Double { still ?? d.timeIntervalSince(from) }
    }
    var making: Making?
    var sent: (presses: [[Double]], until: Date)?
    var sending = false
    @ObservationIgnored private var staying = UIBackgroundTaskIdentifier.invalid
    var note: (text: String, until: Date)?
    var waves: [(at: Date, len: Double)] = []   // rings leaving the heart, one for every press
    var back: Date?                       // rings coming home
    var allowed: Bool?                    // notifications on this phone
    var sampleID = "good"

    @ObservationIgnored private var key: String? = KeyBox.read()
    @ObservationIgnored private var offset = 0.0
    @ObservationIgnored private var misses = 0
    @ObservationIgnored private var fastUntil = Date.distantPast
    @ObservationIgnored private var nowLoop: Task<Void, Never>?
    @ObservationIgnored private var dayLoop: Task<Void, Never>?
    @ObservationIgnored private var awake = false
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var sampleStart = Date()
    @ObservationIgnored private var sampleTaps: [Date] = []
    @ObservationIgnored private var pressTask: Task<Void, Never>?
    @ObservationIgnored private var queue: [[Double]]?

    private init() {
        if key != nil { stage = .live }
        #if DEBUG
        let d = UserDefaults.standard
        if d.bool(forKey: "fresh") { KeyBox.write(nil); key = nil; stage = .welcome; Signer.clockOff = d.double(forKey: "wrongclock") }
        if let s = d.string(forKey: "sample") { startSample(s) }
        if let t = d.string(forKey: "tab") { tab = t == "sleep" ? .sleep : t == "day" ? .day : .now }
        if d.bool(forKey: "settings") { settingsOpen = true }
        // pictures only: a finger that has been down for this long, after this many taps
        if let h = d.string(forKey: "held").flatMap(Double.init) {
            let taps = (0..<d.integer(forKey: "taps")).map { [Double($0) * 0.4, 0.1] }, a = Double(taps.count) * 0.4
            making = Making(from: Date(), done: taps, down: a, still: a + h)
        }
        if let l = d.string(forKey: "link"), let u = URL(string: l) { Task { open(u) } }   // launch argument, tests only: his link was tapped
        #endif
    }

    var isSample: Bool { stage == .sample }
    var samples: [Samples.One] { Samples.all?.days ?? [] }

    // ---------- his clock and his heart, at a moment of this phone
    func moment(_ d: Date) -> Date {
        if isSample, let n = now { return Date(timeIntervalSince1970: n.at + d.timeIntervalSince(sampleStart)) }
        return d.addingTimeInterval(offset)
    }
    // What the drawing may claim. Without a connection nothing on screen counts as live.
    var state: HisState? { wire == .fine || now == nil ? now?.state : .gone }

    // His band loses the phone for a few minutes several times a day: the last pulse stays, faded and with its age.
    func faded(at d: Date) -> Double? { pulse(at: d) == nil && (state == .awake || state == .asleep) ? now?.last : nil }

    func pulse(at d: Date) -> Double? {
        guard let now, let s = state, s == .awake || s == .asleep, let p = now.pulse else { return nil }
        if isSample {
            if let t = sampleTaps.last, s == .awake, (0.3..<6.1).contains(d.timeIntervalSince(t)) { return nil }
            let x = d.timeIntervalSince(sampleStart)
            return p + (s == .asleep ? 0.8 : 2) * sin(x / 6) + 0.9 * sin(x / 2.6)
        }
        let t = moment(d).timeIntervalSince1970, beats = now.beats ?? []
        guard let last = beats.last else { return t - now.at < 12 ? p : nil }
        guard t - last.t < 12 else { return nil }
        return (beats.last { $0.t <= t - 3.6 } ?? beats.first)?.v
    }

    func heart(at d: Date) -> Heart? {
        guard isSample else { return now?.heart }
        guard let t = sampleTaps.last, let s = now?.state else { return nil }
        let e = d.timeIntervalSince(t), sent = moment(t), answer = sampleTaps.count % 2 == 1 ? 2.9 : 7.6
        guard s == .awake, e >= 1.2 else { return Heart(kind: "long", state: "waiting", sentAt: sent) }
        return Heart(kind: "long", state: e >= answer ? "tapped_back" : "delivered", sentAt: sent, deliveredAt: sent + 1.2, tappedBackAt: e >= answer ? sent + answer : nil)
    }

    func felt(at d: Date) -> (text: String, back: Bool, idle: Bool) {
        if let n = note, d < n.until { return (n.text, false, false) }
        if sending { return ("On its way", false, false) }
        guard let s = now?.state else { return (wire == .loading ? "One moment" : "Tap his heart", false, true) }
        let h = heart(at: d), said = Words.heart(h, state: s, pulseShown: pulse(at: d) != nil, at: moment(d))
        // whichever came last. A heart still on its way goes first
        if let x = now?.hello, let w = Words.hello(x, at: moment(d)), said == nil || (h?.state != "waiting" && x > h?.tappedBackAt ?? h?.deliveredAt ?? .distantPast) { return (w, true, false) }
        if let said { return (said.text, said.back, false) }
        return ("Tap his heart", false, true)
    }
    // a small heart stays on the big one until his band is back or he is up
    func waits(at d: Date) -> Bool { state != .awake && heart(at: d)?.state == "waiting" }

    func line(at d: Date) -> String {
        if wire == .offline { return "No connection" }
        if wire == .down { return "No answer right now" }
        return Words.line(now, day, at: moment(d), live: pulse(at: d) != nil)
    }

    // ---------- the press
    // The finger is down. The first touch starts the clock, everything until a short rest is one heart.
    func down() {
        guard now != nil else { return }
        var x = making ?? Making(from: Date())
        let a = x.done.isEmpty && x.down == nil ? 0 : x.time(Date())
        guard x.down == nil, x.done.count < Press.most, a < Press.whole - 0.05 else { return }
        x.down = a; making = x; note = nil
        Feel.begin()
        after(min(Press.longest, Press.whole - a)) { $0.lift(full: true); $0.finish(in: Press.quiet) }
    }
    func up() { lift(); finish(in: Press.quiet) }
    // The page scrolled, that was no press
    func drop() {
        guard var x = making, x.down != nil else { return }
        x.down = nil; making = x.done.isEmpty ? nil : x
        pressTask?.cancel(); Feel.end()
        finish(in: Press.quiet)
    }
    func once() { down(); up() }

    private func lift(full: Bool = false) {
        guard var x = making, let a = x.down else { return }
        let len = min(max(0.04, x.time(Date()) - a), Press.longest, Press.whole - a)
        x.done.append([a, len]); x.down = nil; making = x
        pressTask?.cancel(); Feel.end(full: full)
        if state == .awake { waves = waves.filter { Date().timeIntervalSince($0.at) < 2.2 }; waves.append((at: Date(), len: len)) }
    }
    private func finish(in wait: Double = 0) {
        guard let x = making, x.down == nil else { return }
        let left = Press.whole - (x.done.last.map { $0[0] + $0[1] } ?? 0)
        guard wait > 0, x.done.count < Press.most, left > 0.05 else { making = nil; if !x.done.isEmpty { send(x.done) }; return }
        after(wait) { $0.finish() }
    }
    private func after(_ s: Double, _ go: @escaping @MainActor (AppModel) -> Void) {
        pressTask?.cancel()
        pressTask = Task { [weak self] in try? await Task.sleep(for: .seconds(s)); if !Task.isCancelled, let self { go(self) } }
    }

    // seconds this finger has been down, and how much of what it may have
    func held(at d: Date) -> (sec: Double, share: Double)? {
        guard let x = making, let a = x.down else { return nil }
        let s = max(0, x.time(d) - a)
        return (s, min(1, s / min(Press.longest, Press.whole - a)))
    }
    // what the strip draws: the presses so far, then for a minute the ones that went out
    func strip(at d: Date) -> [[Double]]? {
        if let x = making { return x.done + (x.down.map { [[$0, max(0.04, min(x.time(d) - $0, Press.longest, Press.whole - $0))]] } ?? []) }
        return sent.flatMap { d < $0.until ? $0.presses : nil }
    }

    private func send(_ p: [[Double]]) {
        sent = (p, Date() + 60)
        if isSample {
            sampleTaps.append(Date())
            let n = sampleTaps.count, wait = n % 2 == 1 ? 2.9 : 7.6
            if now?.state == .awake { Task { try? await Task.sleep(for: .seconds(wait)); if self.sampleTaps.count == n, self.isSample { self.cameBack() } } }
            return
        }
        guard key != nil else { return }
        queue = p
        guard !sending else { return }
        sending = true
        stay()
        Task {
            defer { sending = false; leave() }
            while let next = queue { queue = nil; await carry(next) }
        }
    }
    // She presses and puts the phone away: iOS would stop the app before the heart is out, so it asks for the time
    private func stay() { staying = UIApplication.shared.beginBackgroundTask(withName: "heart") { [weak self] in self?.leave() } }
    private func leave() {
        guard staying != .invalid else { return }
        UIApplication.shared.endBackgroundTask(staying); staying = .invalid
    }
    // One heart in 10 seconds: a quick second one waits its turn here instead of getting lost
    private func carry(_ p: [[Double]]) async {
        guard let key else { return }
        let pressed = Date()
        do {
            for again in [false, true] {
                let n = try await Door.touch(key, p)
                absorb(n)
                fastUntil = Date() + 60
                guard n.answer == "too_soon" else { startNow(); return }
                if queue != nil { return }
                let left = 10.5 - (n.at - (n.heart?.sentAt.timeIntervalSince1970 ?? 0))
                guard !again, left > 0 else { sent = nil; say("Give it a moment"); startNow(); return }
                try await Task.sleep(for: .seconds(left))
                guard Date().timeIntervalSince(pressed) < 60 else { sent = nil; return }   // the app slept: no heart hours later
            }
        } catch {
            sent = nil
            if !failed(error, count: false) { say(error as? DoorError == .slowDown ? "Give it a moment" : "That did not go out. Try again.") }
        }
    }
    private func say(_ s: String) { note = (s, Date() + 4); Feel.no() }
    private func cameBack() { back = Date(); Feel.back() }

    // ---------- talking to the door
    func wake() {
        awake = true
        guard key != nil, stage == .live || stage == .askPings else { return }
        startNow(); startDay()
        Task { await loadPings(); await look() }
    }
    func rest() {
        awake = false
        if making != nil { lift(); finish() }
        nowLoop?.cancel(); dayLoop?.cancel()
        if stage == .live { WidgetCenter.shared.reloadAllTimelines() }
    }

    private func startNow() {
        guard awake, key != nil, !isSample else { return }
        nowLoop?.cancel()
        nowLoop = Task { [weak self] in
            while !Task.isCancelled, let self {
                let slow = await self.pollNow()
                let wait = slow ? 6 : Date() < self.fastUntil ? 1.5 : self.tab == .now ? 3 : 10
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }
    private func pollNow() async -> Bool {
        guard let key else { return true }
        do { absorb(try await Door.now(key)); return false } catch { return failed(error, count: true) || error as? DoorError == .slowDown }
    }
    private func absorb(_ n: Now) {
        if let old = now, n.at < old.at { return }
        let before = now?.state
        offset = n.at - Date().timeIntervalSince1970
        misses = 0; wire = .fine
        if let h = n.heart, h.state == "tapped_back", let b = h.tappedBackAt, n.at - b.timeIntervalSince1970 < 120, UserDefaults.standard.double(forKey: "seenBack") != b.timeIntervalSince1970 {
            UserDefaults.standard.set(b.timeIntervalSince1970, forKey: "seenBack")
            cameBack()
        }
        if let x = n.hello, n.at - x.timeIntervalSince1970 < 120, UserDefaults.standard.double(forKey: "seenHello") != x.timeIntervalSince1970 {
            UserDefaults.standard.set(x.timeIntervalSince1970, forKey: "seenHello")
            cameBack()
        }
        now = n
        if let before, before != n.state { startDay() }
    }
    // true: this ends the session or was only a cancel, nothing more to say
    @discardableResult private func failed(_ e: Error, count: Bool) -> Bool {
        if e is CancellationError || Task.isCancelled { return true }
        switch e as? DoorError {
        case .signedOut: leave(note: "This phone was signed out. Ask him for a new link."); return true
        case .slowDown: return false
        default:
            guard count else { return false }
            misses += 1
            if misses >= 3 || now == nil || e as? DoorError == .offline { wire = e as? DoorError == .offline ? .offline : .down }
            return false
        }
    }

    private func startDay() {
        guard awake, key != nil, !isSample else { return }
        dayLoop?.cancel()
        dayLoop = Task { [weak self] in
            while !Task.isCancelled, let self, let key = self.key {
                var wait = 120.0
                do { self.day = try await Door.day(key) } catch { if self.failed(error, count: false) { return }; wait = 10 }
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    private func loadPings() async {
        guard let key else { return }
        do {
            let p = try await Door.pings(key), here = TimeZone.current.identifier
            pings = p.tz == here ? p : try await Door.pings(key, change: ["tz": here])
        } catch { failed(error, count: false) }
    }
    // shows the change at once, takes it back when it did not arrive
    func change(_ c: [String: Any], _ draw: (inout Pings) -> Void) {
        guard var p = pings else { return }
        let old = p
        draw(&p); pings = p
        guard !isSample, let key else { return }
        Task {
            do { pings = try await Door.pings(key, change: c); settingsNote = nil } catch { if !failed(error, count: false) { pings = old; settingsNote = "That was not saved. Try again." } }
        }
    }
    var settingsNote: String?

    // ---------- in and out
    func signIn() {
        let c = Words.code(code)
        guard !busy else { return }
        guard c.count == 10 else { codeNote = "The code has 10 letters and numbers."; return }
        busy = true; codeNote = nil
        Task {
            defer { busy = false }
            do {
                let k = try await Door.signIn(c)
                KeyBox.write(k); key = k
                code = ""; now = nil; day = nil; pings = nil; wire = .loading; tab = .now; misses = 0
                await look()
                stage = allowed == nil ? .askPings : .live
                wake()
                WidgetCenter.shared.reloadAllTimelines()
            } catch {
                switch error as? DoorError {
                case .wrongCode, .bad: code = ""; codeNote = "This link is used up or too old. Ask him for a new one."
                case .slowDown: codeNote = "Too many tries. Wait a few minutes."
                case .offline: codeNote = "No connection."
                default: codeNote = "No answer right now. Try again in a minute."
                }
            }
        }
    }
    func open(_ url: URL) {
        guard url.scheme == "fabinow" else { return }
        if url.host == "code", stage == .welcome || stage == .sample {
            stage = .welcome; code = Words.code(url.lastPathComponent); signIn()
        }
        if url.host == "sleep" { tab = .sleep }
    }
    func signOut() {
        let k = key
        leave(note: nil)
        if let k { Task { try? await Door.signOut(k) } }
    }
    private func leave(note n: String?) {
        nowLoop?.cancel(); dayLoop?.cancel()
        KeyBox.write(nil); key = nil
        now = nil; day = nil; pings = nil; settingsOpen = false; codeNote = n; stage = .welcome; wire = .loading
        pressTask?.cancel(); making = nil; sent = nil; queue = nil; waves = []
        UIApplication.shared.unregisterForRemoteNotifications()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        WidgetCenter.shared.reloadAllTimelines()
    }

    // ---------- pings on this phone
    func look() async {
        let s = await UNUserNotificationCenter.current().notificationSettings()
        allowed = s.authorizationStatus == .notDetermined ? nil : s.authorizationStatus != .denied
        if allowed == true, key != nil { UIApplication.shared.registerForRemoteNotifications() }
    }
    func askPings() {
        Task {
            _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            await look()
            if stage == .askPings { stage = .live }
        }
    }
    func got(token t: Data) {
        let hex = t.map { String(format: "%02x", $0) }.joined()
        guard let key else { return }
        #if DEBUG
        let env = "sandbox"
        #else
        let env = "production"
        #endif
        Task { for wait in [0.0, 5, 30] { try? await Task.sleep(for: .seconds(wait)); if (try? await Door.device(key, token: hex, env: env)) != nil { return } } }
    }
    func opened(ping k: String?) { if stage == .live { tab = k == "a" || k == "r" ? .sleep : .now; settingsOpen = false } }

    // ---------- sample days
    func startSample(_ id: String = "good") {
        guard let s = samples.first(where: { $0.id == id }) ?? samples.first else { return }
        nowLoop?.cancel(); dayLoop?.cancel()
        stage = .sample; sampleID = s.id; now = s.now; day = s.day; pings = pings ?? Samples.all?.pings; wire = .fine
        sampleStart = Date(); sampleTaps = []; waves = []; sent = nil; back = nil; note = nil
    }
    func endSample() { stage = .welcome; now = nil; day = nil; pings = nil; settingsOpen = false; wire = .loading; tab = .now; codeNote = nil }
}

// Her phone hums for as long as her finger is down
@MainActor enum Feel {
    private static var hum: Timer?
    static func begin() {
        hum?.invalidate()
        let first = UIImpactFeedbackGenerator(style: .heavy), more = UIImpactFeedbackGenerator(style: .soft)
        first.impactOccurred(); more.prepare()
        hum = Timer.scheduledTimer(withTimeInterval: 0.09, repeats: true) { _ in MainActor.assumeIsolated { more.impactOccurred(intensity: 0.8) } }
    }
    static func end(full: Bool = false) {
        hum?.invalidate(); hum = nil
        if full { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    }
    static func back() {
        let hit = UIImpactFeedbackGenerator(style: .heavy)
        for t in [0, 0.34] { DispatchQueue.main.asyncAfter(deadline: .now() + t) { hit.impactOccurred() } }
    }
    static func no() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}
