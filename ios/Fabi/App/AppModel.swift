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

    // the tap
    var kind: Buzz = Buzz(rawValue: UserDefaults.standard.string(forKey: "kind") ?? "") ?? .long { didSet { UserDefaults.standard.set(kind.rawValue, forKey: "kind") } }
    var sending = false
    var note: (text: String, until: Date)?
    var out: (at: Date, kind: Buzz)?      // rings leaving the heart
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

    private init() {
        if key != nil { stage = .live }
        #if DEBUG
        let d = UserDefaults.standard
        if d.bool(forKey: "fresh") { KeyBox.write(nil); key = nil; stage = .welcome; Signer.clockOff = d.double(forKey: "wrongclock") }
        if let s = d.string(forKey: "sample") { startSample(s) }
        if let t = d.string(forKey: "tab") { tab = t == "sleep" ? .sleep : t == "day" ? .day : .now }
        if d.bool(forKey: "settings") { settingsOpen = true }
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
        guard s == .awake, e >= 1.2 else { return Heart(kind: kind.rawValue, state: "waiting", sentAt: sent) }
        return Heart(kind: kind.rawValue, state: e >= answer ? "tapped_back" : "delivered", sentAt: sent, deliveredAt: sent + 1.2, tappedBackAt: e >= answer ? sent + answer : nil)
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

    // ---------- the tap
    func tap() {
        guard !sending, now != nil else { return }
        note = nil
        Feel.play(kind)
        if state == .awake { out = (Date(), kind) }
        if isSample {
            sampleTaps.append(Date())
            let n = sampleTaps.count, wait = n % 2 == 1 ? 2.9 : 7.6
            if now?.state == .awake { Task { try? await Task.sleep(for: .seconds(wait)); if self.sampleTaps.count == n, self.isSample { self.cameBack() } } }
            return
        }
        guard let key else { return }
        sending = true
        Task {
            defer { sending = false }
            do {
                let n = try await Door.touch(key, kind)
                absorb(n)
                if n.answer == "too_soon" { say("Give it a moment") }
                fastUntil = Date() + 60
                startNow()
            } catch {
                out = nil
                if !failed(error, count: false) { say(error as? DoorError == .slowDown ? "Give it a moment" : "That did not go out. Try again.") }
            }
        }
    }
    private func say(_ s: String) { note = (s, Date() + 4); Feel.no() }
    private func cameBack() { back = Date(); Feel.play(.double) }

    // ---------- talking to the door
    func wake() {
        awake = true
        guard key != nil, stage == .live || stage == .askPings else { return }
        startNow(); startDay()
        Task { await loadPings(); await look() }
    }
    func rest() {
        awake = false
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
        sampleStart = Date(); sampleTaps = []; out = nil; back = nil; note = nil
    }
    func endSample() { stage = .welcome; now = nil; day = nil; pings = nil; settingsOpen = false; wire = .loading; tab = .now; codeNote = nil }
}

// Her phone plays the same pattern his wrist gets
enum Feel {
    @MainActor static func play(_ k: Buzz) {
        let hit = UIImpactFeedbackGenerator(style: .heavy)
        let at: [Double] = k == .long ? [0, 0.12, 0.24, 0.36] : k == .double ? [0, 0.34] : [0, 0.2, 0.95, 1.15]
        for t in at { DispatchQueue.main.asyncAfter(deadline: .now() + t) { hit.impactOccurred() } }
    }
    @MainActor static func no() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}
