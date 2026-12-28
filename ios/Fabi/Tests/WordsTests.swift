import CryptoKit
import SwiftUI
import XCTest
@testable import Fabi

final class WordsTests: XCTestCase {
    private func at(_ s: String) -> Date { Door.parse(s)! }
    private let honolulu = TimeZone(identifier: "Pacific/Honolulu")!, delhi = TimeZone(identifier: "Asia/Kolkata")!, york = TimeZone(identifier: "America/New_York")!

    // The door checks this in partner/sign.mjs. Here: the headers carry a real signature over exactly that text, and no two calls look the same.
    func testEveryCallIsSigned() throws {
        XCTAssertTrue(Signer.make())
        func raw(_ s: String?) -> Data? { s.map { $0.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") }.flatMap { Data(base64Encoded: $0 + String(repeating: "=", count: (4 - $0.count % 4) % 4)) } }
        let body = Data(#"{"kind":"long"}"#.utf8), h = try Signer.headers("POST", "/v1/touch", login: "abc", body: body), more = try Signer.headers("POST", "/v1/touch", login: "abc", body: body)
        let pub = try P256.Signing.PublicKey(x963Representation: XCTUnwrap(raw(h["x-pub"]))), sig = try P256.Signing.ECDSASignature(derRepresentation: XCTUnwrap(raw(h["x-sig"])))
        func text(_ path: String) throws -> Data { Data(Signer.text("POST", path, time: try XCTUnwrap(h["x-time"]), once: try XCTUnwrap(h["x-once"]), login: "abc", body: body).utf8) }
        XCTAssertTrue(pub.isValidSignature(sig, for: try text("/v1/touch")))
        XCTAssertFalse(pub.isValidSignature(sig, for: try text("/v1/now")))
        XCTAssertEqual(h["x-pub"], more["x-pub"]); XCTAssertNotEqual(h["x-once"], more["x-once"])
        XCTAssertEqual(Signer.text("GET", "/v1/now", time: "1", once: "2", login: "", body: Data()), "fabi1\nGET\n/v1/now\n1\n2\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }
    func testDatesAsTheDatabaseWritesThem() {
        XCTAssertEqual(at("2026-01-10T08:00:00.123456+00:00").timeIntervalSince(at("2026-01-10T08:00:00Z")), 0.123456, accuracy: 0.0001)
        XCTAssertEqual(at("2026-01-10T09:00:00+01:00"), at("2026-01-10T08:00:00+00:00"))
        XCTAssertNil(Door.parse("today"))
    }
    func testClockIsHisNotHers() {
        XCTAssertEqual(Words.clock(at("2026-01-10T08:05:00Z")), "09:05")
        XCTAssertEqual(Words.clock(at("2026-07-10T08:05:00Z")), "10:05")
        XCTAssertEqual(Words.clock(at("2026-01-10T23:30:00Z")), "00:30")
    }
    func testHoursBetweenThem() {
        let d = at("2026-01-10T08:00:00Z")
        XCTAssertEqual(Words.ahead(d, hers: york), "Berlin, 6 h ahead")
        XCTAssertEqual(Words.ahead(d, hers: delhi), "Berlin, 4½ h behind")
        XCTAssertEqual(Words.ahead(d, hers: honolulu), "Berlin, 11 h ahead")
        XCTAssertEqual(Words.ahead(d, hers: Words.berlin), "Berlin, same as yours")
        XCTAssertEqual(Words.ahead(at("2026-03-15T12:00:00Z"), hers: york), "Berlin, 5 h ahead")   // two weeks where only one of them has changed the clock
    }
    func testLengths() {
        XCTAssertEqual(Words.dur(449), "7h 29m"); XCTAssertEqual(Words.dur(59.6), "1h 00m"); XCTAssertEqual(Words.dur(7), "7m"); XCTAssertEqual(Words.colon(605), "10:05")
    }
    func testWeekdayDoesNotSlip() { XCTAssertEqual(Words.weekday(day: "2026-01-10"), "Sat"); XCTAssertEqual(Words.weekday(day: "junk"), "") }
    func testUsual() { XCTAssertEqual(Words.usual(46, [38.6, 50.2]), "As usual"); XCTAssertEqual(Words.usual(38, [38.6, 50.2]), "Below usual"); XCTAssertEqual(Words.usual(51, [38.6, 50.2]), "Above usual"); XCTAssertNil(Words.usual(5, nil)) }
    func testOften() { XCTAssertEqual(Words.often(0), "Lately that never happened."); XCTAssertEqual(Words.often(0.4), "Lately that was less than one night a month."); XCTAssertEqual(Words.often(1.2), "Lately that was about 1 night a month."); XCTAssertEqual(Words.often(5.4), "Lately that was about 5 nights a month."); XCTAssertNil(Words.often(nil)) }
    func testCode() { XCTAssertEqual(Words.code(" ab1c-2de 3f4g5 "), "AB1C2DE3F4"); XCTAssertEqual(Words.code("äöü"), "") }

    func testHeartStory() {
        let s = at("2026-01-10T12:00:00Z")
        func h(_ state: String, _ d: Double? = nil, _ b: Double? = nil) -> Heart { Heart(kind: "long", state: state, sentAt: s, deliveredAt: d.map { s + $0 }, tappedBackAt: b.map { s + $0 }) }
        func t(_ x: Heart?, _ st: HisState, _ after: Double, pulse: Bool = true) -> String? { Words.heart(x, state: st, pulseShown: pulse, at: s + after)?.text }
        XCTAssertNil(t(nil, .awake, 0))
        XCTAssertEqual(t(h("waiting"), .awake, 2), "On its way")
        XCTAssertEqual(t(h("waiting"), .awake, 60), "Waiting for his band")
        XCTAssertEqual(t(h("waiting"), .asleep, 60), "He gets it when he's up")
        XCTAssertEqual(t(h("waiting"), .gone, 60), "He gets it when he's back")
        XCTAssertEqual(t(h("delivered", 3), .awake, 6), "His wrist buzzed")
        XCTAssertEqual(t(h("delivered", 3), .awake, 30, pulse: false), "His pulse is coming back")
        XCTAssertEqual(t(h("delivered", 3), .awake, 30), "No tap back yet")
        XCTAssertNil(t(h("delivered", 3), .awake, 1900))
        XCTAssertEqual(t(h("tapped_back", 3, 700), .awake, 705), "He tapped back")
        XCTAssertNil(t(h("tapped_back", 3, 700), .awake, 700 + 1801))
        XCTAssertNil(t(h("missed"), .awake, 50000))
    }

    // What goes to the server is what she did, inside its limits: starts at 0, no overlap, 40 ms at least, 5 s for one, 6 s for all, 6 presses
    func testPresses() {
        XCTAssertEqual(Press.list([[0, 3.012]]), [[0, 3012]])
        XCTAssertEqual(Press.list([[0.3, 0.1], [0.6, 0.001], [1.1, 0.9]]), [[0, 100], [600, 40], [1100, 900]])
        XCTAssertEqual(Press.list([[0, 9]]), [[0, 5000]])
        XCTAssertEqual(Press.list([[0, 4], [4.5, 4]]), [[0, 4000], [4500, 1500]])
        XCTAssertEqual(Press.list([[0, 1], [0.5, 1]]), [[0, 1000], [1000, 1000]], "never one on top of the other")
        XCTAssertEqual(Press.list((0..<9).map { [Double($0) * 0.3, 0.1] }).count, 6)
        XCTAssertEqual(Press.list([[0, 5], [6.2, 1]]), [[0, 5000]], "nothing after the end")
        for _ in 0..<500 {
            var t = 0.0; let p = (0..<Int.random(in: 1...8)).map { _ -> [Double] in let l = Double.random(in: 0.001...6); defer { t += l + Double.random(in: 0...0.9) }; return [t, l] }
            let o = Press.list(p); var free = 0
            XCTAssertEqual(o.first?.first, 0); XCTAssertLessThanOrEqual(o.count, 6)
            for x in o { XCTAssertGreaterThanOrEqual(x[0], free); XCTAssertGreaterThan(x[1], 0); XCTAssertLessThanOrEqual(x[1], 5000); free = x[0] + x[1] }
            XCTAssertLessThanOrEqual(free, 6000)
        }
        XCTAssertEqual([1, 2, 3, 6].map(Press.kind), ["long", "double", "beat", "beat"])
        XCTAssertEqual(Press.words([[0, 0.1]]), "1 tap"); XCTAssertEqual(Press.words([[0, 0.1], [0.5, 0.1], [1, 0.2]]), "3 taps")
        XCTAssertEqual(Press.words([[0, 3.04]]), "3.0 s"); XCTAssertEqual(Press.words([[0, 0.1], [0.5, 2]]), "1 hold and 1 tap"); XCTAssertEqual(Press.words([[0, 1], [2, 1]]), "2 holds")
    }

    func testSamples() throws {
        let s = try XCTUnwrap(Samples.all)
        XCTAssertEqual(s.days.map(\.id), ["good", "short", "night", "off", "evening"])
        XCTAssertEqual(s.pings.roughUnderMin, 390)
        for d in s.days {
            let n = try XCTUnwrap(d.day.night ?? d.day.live)
            XCTAssertEqual(try XCTUnwrap(n.deep) + n.light! + n.dreaming!, try XCTUnwrap(n.asleepMin), accuracy: 0.5, d.id)
            XCTAssertEqual(n.parts!.reduce(0) { $0 + $1.mins }, n.asleepMin! + n.awake!, accuracy: 0.5, d.id)
            let x = try XCTUnwrap(d.day.strain)
            XCTAssertEqual(x.physical! + x.stress! + x.autonomic!, x.score, accuracy: 0.11, d.id)
            XCTAssertEqual(d.day.week?.count, 7)
        }
        let good = s.days[0], short = s.days[1], night = s.days[2]
        XCTAssertEqual(Words.sleep(good.day.night), "Slept well"); XCTAssertEqual(Words.sleep(short.day.night), "Short night")
        XCTAssertEqual(Words.one(good.now, good.day), "Good day for plans."); XCTAssertEqual(Words.one(short.now, short.day), "Go easy on him today."); XCTAssertEqual(Words.one(night.now, night.day), "Let him sleep.")
        XCTAssertEqual(Words.ping("r", short.day).title, "Fabi slept 5h 12m"); XCTAssertEqual(Words.ping("a", night.day).body, "Since 00:41 his time"); XCTAssertEqual(Words.ping("b", nil).title, "Fabi tapped back")
    }

    // Two taps of his out of nowhere
    func testHello() throws {
        let s = at("2026-01-10T12:00:00Z")
        XCTAssertNil(Words.hello(nil, at: s))
        XCTAssertEqual(Words.hello(s, at: s + 20), "He thought of you just now"); XCTAssertEqual(Words.hello(s, at: s + 725), "He thought of you 12 min ago")
        XCTAssertEqual(Words.hello(s, at: s + 4000), "He thought of you 1 h ago"); XCTAssertNil(Words.hello(s, at: s + 7201))
        XCTAssertEqual(Words.ping("h", nil).title, "Fabi thought of you")
        let n = try Door.decoder.decode(Now.self, from: Data(#"{"at":1.5,"state":"awake","hello":"2026-01-10T12:00:00.123456+00:00"}"#.utf8))
        XCTAssertEqual(try XCTUnwrap(n.hello).timeIntervalSince(s), 0.123, accuracy: 0.01)
    }

    // The meter: his word, a reading that is still fresh, and no word that would let anybody drive
    func testDrunkMeter() throws {
        let e = try XCTUnwrap(Samples.all?.days.last), x = try XCTUnwrap(e.day.drink), t = Date(timeIntervalSince1970: e.now.at)
        let d = Words.drink(x, at: t, us: false)
        XCTAssertEqual(d, Words.Drunk(title: "Tipsy", line: "Talks more than usual.", more: ["Read at 21:28 his time", "Blew 0.5 ‰ at 21:12"], trend: "going up", full: 0.52))
        XCTAssertEqual(Words.drink(x, at: t, us: true).more.last, "Blew 0.05% at 21:12")
        XCTAssertEqual(Words.one(e.now, e.day), "Tipsy tonight.")
        var n = x; n.look = "number"
        XCTAssertEqual(Words.drink(n, at: t, us: false).title, "52 of 100")
        var day = e.day; day.drink = n; XCTAssertEqual(Words.one(e.now, day), "Drunk meter at 52.")
        // 21 minutes later the reading is gone, only its time is left
        let old = Words.drink(x, at: t + 1260, us: false)
        XCTAssertEqual(old.title, "No reading right now"); XCTAssertEqual(old.line, "Last one at 21:28 his time"); XCTAssertNil(old.full); XCTAssertNil(old.trend)
        var late = e.now; late.at += 1260; XCTAssertNotEqual(Words.one(late, e.day), "Tipsy tonight.")
        // what the server sends when it has no number, and an evening without any drinks
        let bare = try Door.decoder.decode(Drink.self, from: Data(#"{"look":"levels","at":"2026-01-10T20:10:00+00:00"}"#.utf8))
        XCTAssertEqual(Words.drink(bare, at: at("2026-01-10T20:12:00Z"), us: false).title, "No reading right now")
        var none = x; none.stage = 0; none.score = 4; none.label = "Hardly any"; day.drink = none
        XCTAssertEqual(Words.one(e.now, day), "Drinks tonight.")
        for d in Samples.all!.days.dropLast() { XCTAssertNil(d.day.drink, d.id) }
    }
    @MainActor func testGlassPictures() throws {
        let r = ImageRenderer(content: HStack(spacing: 18) { ForEach([nil, 0, 0.12, 0.3, 0.52, 0.78, 1] as [Double?], id: \.self) { Glass(full: $0).frame(width: 74, height: 96) } }.padding(20).background(Look.card)); r.scale = 2
        let png = try XCTUnwrap(r.uiImage?.pngData())
        try? FileManager.default.createDirectory(atPath: "/tmp/shots", withIntermediateDirectories: true)
        try? png.write(to: URL(fileURLWithPath: "/tmp/shots/glass.png"))
        XCTAssertGreaterThan(png.count, 5000)
    }

    // The server may leave out anything it has no number for
    func testAlmostEmptyDay() throws {
        let j = #"{"state":"on","his_tz":"Europe/Berlin","made_at":"2026-01-10T08:00:00.5+00:00","asleep":false,"asleep_since":null,"energy":null,"night":null,"live":null,"recovery":null,"pulse_day":null,"tonight":null,"energy_day":null,"strain":null,"week":[],"new_field":[1]}"#
        let d = try Door.decoder.decode(Day.self, from: Data(j.utf8))
        XCTAssertEqual(Words.sleep(d.night), "Not in yet"); XCTAssertNil(d.strain)
        let n = try Door.decoder.decode(Now.self, from: Data(#"{"at":1.5,"state":"something new","pulse":null}"#.utf8))
        XCTAssertEqual(n.state, .gone)
        XCTAssertEqual(Words.widget(n, d, at: Date()).title, "No signal")
    }

    // His band loses the phone for a few minutes: she sees the last pulse and its age, no alarm
    func testDropout() {
        let s = at("2026-01-10T12:00:00Z")
        func n(_ st: HisState, _ ago: Double) -> Now { Now(at: s.timeIntervalSince1970, state: st, last: 80, seenAt: s - ago) }
        XCTAssertEqual(Words.line(n(.awake, 370), nil, at: s, live: false), "Awake, last pulse 6 min ago")
        XCTAssertEqual(Words.line(n(.asleep, 370), nil, at: s, live: false), "Asleep, last pulse 6 min ago")
        XCTAssertEqual(Words.line(n(.awake, 30), nil, at: s, live: false), "Awake")
        XCTAssertEqual(Words.line(n(.gone, 2400), nil, at: s, live: false), "Last seen 12:20 his time")
        XCTAssertEqual(Words.widget(n(.awake, 370), nil, at: s).lines, ["He's up"])
    }

    // No dashes, no hurried words in anything she reads
    func testTone() {
        let s = Samples.all!.days
        for d in s { for t in [Words.one(d.now, d.day), Words.line(d.now, d.day, at: Date(timeIntervalSince1970: d.now.at))] + Words.widget(d.now, d.day, at: Date(timeIntervalSince1970: d.now.at)).lines { XCTAssertFalse(t.contains("—") || t.contains("--") || t.contains("nil") || t.isEmpty, t) } }
    }

    // the widget in both sizes, drawn to pictures and looked at beside the prototype
    @MainActor func testWidgetPictures() throws {
        let all: [(String, [String], Color)] = [("Good day", ["Slept 7h 29m", "Recovery 72"], Look.heart), ("Asleep", ["Since 00:41", "his time"], Look.orb(.asleep)), ("No signal", ["Last seen Tue 23:59", "his time"], Look.orb(.gone))]
        let sheet = VStack(spacing: 14) {
            ForEach(all.indices, id: \.self) { i in
                HStack(spacing: 14) {
                    ForEach([148.0, 321, 170, 364], id: \.self) { w in
                        WidgetFace(title: all[i].0, lines: all[i].1, color: all[i].2, wide: w > 200).padding(16).frame(width: w, height: w == 148 || w == 321 ? 148 : 170).background(Color(0x1B0D12), in: .rect(cornerRadius: 24))
                    }
                }
            }
        }.padding(20).background(Color(0x55688F)).environment(\.colorScheme, .dark)
        let r = ImageRenderer(content: sheet); r.scale = 2
        let png = try XCTUnwrap(r.uiImage?.pngData())
        try? FileManager.default.createDirectory(atPath: "/tmp/shots", withIntermediateDirectories: true)
        try? png.write(to: URL(fileURLWithPath: "/tmp/shots/widget.png"))
        XCTAssertGreaterThan(png.count, 20000)
    }
}
