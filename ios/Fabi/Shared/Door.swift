import Foundation
import Security

// What the server answers. The phone keeps no health data, it draws what comes in.

struct Dot: Codable, Equatable {
    var t: Double
    var v: Double
    init(t: Double, v: Double) { self.t = t; self.v = v }
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        t = try c.decode(Double.self)
        v = try c.decode(Double.self)
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(t)
        try c.encode(v)
    }
}

struct Part: Decodable, Equatable {
    enum Kind: String { case awake, rem, light, deep }
    var kind: Kind
    var mins: Double
    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        kind = Kind(rawValue: try c.decode(String.self)) ?? .light
        mins = try c.decode(Double.self)
    }
}

enum HisState: String, Decodable {
    case awake, asleep, gone = "no_signal"
    init(from decoder: Decoder) throws {
        self = HisState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .gone
    }
}

struct Heart: Decodable, Equatable {
    var kind: String
    var state: String          // waiting, delivered, tapped_back, missed
    var sentAt: Date
    var deliveredAt: Date?
    var tappedBackAt: Date?
}

struct Now: Decodable, Equatable {
    var at: Double
    var state: HisState
    var pulse: Double?
    var beats: [Dot]?
    var last: Double?          // while nothing live comes: the last pulse, seenAt says from when
    var seenAt: Date?
    var heart: Heart?
    var answer: String?        // only after a tap: waiting, too_soon
    var hello: Date?           // he double tapped with no heart of hers waiting
}

struct PulseLine: Decodable, Equatable { var points: [Dot]; var avg: Double; var high: Dot; var low: Dot }

struct Night: Decodable, Equatable {
    var from: Date?
    var to: Date?
    var asleepMin: Double?
    var deep: Double?
    var light: Double?
    var dreaming: Double?
    var awake: Double?
    var parts: [Part]?
    var score: Double?
    var needMin: Double?
    var pulse: PulseLine?
    var settled: Bool?         // only while he sleeps: stages are good enough to show
}

struct Usual: Decodable, Equatable { var hrv: [Double]?; var rest: [Double]?; var breath: [Double]?; var sleepMin: [Double]? }
struct Recovery: Decodable, Equatable { var score: Double?; var hrv: Double?; var rest: Double?; var breath: Double?; var usual: Usual? }
struct Tonight: Decodable, Equatable { var bedBy: Date?; var sleepMin: Double?; var alarm: String?; var alarmAt: Date? }
struct Strain: Decodable, Equatable { var score: Double; var physical: Double?; var stress: Double?; var autonomic: Double? }
struct WeekDay: Decodable, Equatable { var day: String; var asleepMin: Double?; var from: Date?; var to: Date?; var strain: Double? }

// Only on an evening he has said it himself. The words come from the server, the app only places them.
struct Drink: Decodable, Equatable {
    var look: String?          // levels, number
    var stage: Int?
    var score: Double?
    var label: String?
    var words: String?
    var trend: String?         // rising, steady, falling
    var at: Date?
    var blew: Double?          // per mille from his breath tester
    var blewAt: Date?
}

struct Day: Decodable, Equatable {
    var state: String          // on
    var hisTz: String?
    var madeAt: Date?
    var asleep: Bool?
    var asleepSince: Date?
    var energy: Double?
    var night: Night?
    var live: Night?
    var recovery: Recovery?
    var pulseDay: PulseLine?
    var tonight: Tonight?
    var energyDay: [Dot]?
    var strain: Strain?
    var week: [WeekDay]?
    var drink: Drink?
}

struct Pings: Decodable, Equatable {
    var asleep: Bool
    var back: Bool
    var hello: Bool?           // nil: the server does not send this one
    var rough: Bool
    var roughUnderMin: Int
    var roughAt: String?       // HH:mm on her clock, nil: when he gets up
    var tz: String
    var often: [String: Double]?   // nights a month under 360, 390, 420 minutes
}

enum DoorError: Error, Equatable { case signedOut, wrongCode, slowDown, bad, offline, down }

struct Door {
    static let built = "BUILD_DOOR_URL"
    static var address: String {
        #if DEBUG
        if let a = UserDefaults.standard.string(forKey: "door"), !a.isEmpty { return a }   // launch argument, tests only
        #endif
        return built
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        d.dateDecodingStrategy = .custom { decoder in
            let c = try decoder.singleValueContainer(), s = try c.decode(String.self)
            guard let date = parse(s) else { throw DecodingError.dataCorruptedError(in: c, debugDescription: "no date") }
            return date
        }
        return d
    }()

    // The database writes up to six digits behind the second, which the system parser does not take.
    static func parse(_ s: String) -> Date? {
        var text = s, extra = 0.0
        if let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            extra = Double("0" + text[dot..<end]) ?? 0
            text.removeSubrange(dot..<end)
        }
        return ISO8601DateFormatter().date(from: text)?.addingTimeInterval(extra)
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 14
        c.timeoutIntervalForResource = 25
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()

    private struct Clock: Decodable { var error: String; var at: Double }

    static func call<T: Decodable>(_ method: String, _ path: String, key: String? = nil, body: [String: Any]? = nil, again: Bool = true) async throws -> T {
        guard let url = URL(string: address + "/v1/" + path) else { throw DoorError.down }
        var r = URLRequest(url: url)
        r.httpMethod = method
        if let key { r.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        for (name, value) in try Signer.headers(method, url.path, login: key ?? "", body: r.httpBody ?? Data()) { r.setValue(value, forHTTPHeaderField: name) }
        let data: Data, answer: URLResponse
        do { (data, answer) = try await session.data(for: r) } catch let e as URLError {
            if e.code == .cancelled { throw CancellationError() }
            throw [.notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff].contains(e.code) ? DoorError.offline : DoorError.down
        }
        switch (answer as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200:
            do { return try decoder.decode(T.self, from: data) } catch { throw DoorError.down }
        case 401:
            // her phone's clock is off: take the door's time and ask once more
            if let c = try? JSONDecoder().decode(Clock.self, from: data), c.error == "clock" {
                guard again else { throw DoorError.down }
                Signer.clockOff = c.at / 1000 - Date().timeIntervalSince1970
                return try await call(method, path, key: key, body: body, again: false)
            }
            throw String(decoding: data, as: UTF8.self).contains("\"code\"") ? DoorError.wrongCode : DoorError.signedOut
        case 429: throw DoorError.slowDown
        case 400, 413: throw DoorError.bad
        default: throw DoorError.down
        }
    }

    struct Key: Decodable { var key: String }
    struct Fine: Decodable { var ok: Bool }
    static func signIn(_ code: String) async throws -> String {
        guard Signer.make() else { throw DoorError.down }
        // the answer can get lost on the way: the server gives the same phone its login again for ten minutes
        do { return (try await call("POST", "sign-in", body: ["code": code]) as Key).key } catch DoorError.down {
            try await Task.sleep(for: .seconds(1.5))
            return (try await call("POST", "sign-in", body: ["code": code]) as Key).key
        }
    }
    static func now(_ key: String) async throws -> Now { try await call("GET", "now", key: key) }
    static func day(_ key: String) async throws -> Day { try await call("GET", "day", key: key) }
    static func pings(_ key: String, change: [String: Any]? = nil) async throws -> Pings { try await call(change == nil ? "GET" : "POST", "settings", key: key, body: change) }
    static func touch(_ key: String, _ presses: [[Double]]) async throws -> Now { try await call("POST", "touch", key: key, body: ["kind": Press.kind(presses.count), "presses": Press.list(presses)]) }
    static func device(_ key: String, token: String, env: String) async throws { let _: Fine = try await call("POST", "device", key: key, body: ["token": token, "env": env, "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""]) }
    static func signOut(_ key: String) async throws { let _: Fine = try await call("POST", "sign-out", key: key) }
}

// How she pressed the heart: [start, length] of every press, in seconds from the first touch.
enum Press {
    static let most = 6, longest = 5.0, whole = 6.0
    static let quiet = 0.9            // this long without a finger and it goes out
    static let short = 0.4            // up to here it counts as a tap

    // For the server, in milliseconds. It refuses a list that overlaps, starts late or runs over 6 seconds.
    static func list(_ presses: [[Double]]) -> [[Int]] {
        let end = Int(whole * 1000)
        var free = 0, out: [[Int]] = []
        for (i, x) in presses.prefix(most).enumerated() {
            let a = i == 0 ? 0 : max(free, Int((x[0] * 1000).rounded()))
            guard a < end else { break }
            let l = min(max(40, Int((x[1] * 1000).rounded())), Int(longest * 1000), end - a)
            out.append([a, l]); free = a + l
        }
        return out
    }
    // An older version of his app knows only these three
    static func kind(_ n: Int) -> String { n <= 1 ? "long" : n == 2 ? "double" : "beat" }

    static func words(_ presses: [[Double]]) -> String {
        let holds = presses.filter { $0[1] > short }, taps = presses.count - holds.count
        let t = taps == 1 ? "1 tap" : "\(taps) taps"
        if holds.isEmpty { return t }
        if presses.count == 1 { return String(format: "%.1f s", holds[0][1]) }
        let h = holds.count == 1 ? "1 hold" : "\(holds.count) holds"
        return taps == 0 ? h : h + " and " + t
    }
}

// The key of this phone. App, widget and ping extension share it through the first keychain group all three carry.
enum KeyBox {
    private static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "fabi.door", kSecAttrAccount as String: "key"]

    static func read() -> String? {
        var q = base, out: CFTypeRef?
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data { return String(data: d, encoding: .utf8) }
        #if targetEnvironment(simulator)
        return UserDefaults.standard.string(forKey: "simkey")
        #else
        return nil
        #endif
    }

    static func write(_ key: String?) {
        SecItemDelete(base as CFDictionary)
        #if targetEnvironment(simulator)
        UserDefaults.standard.set(key, forKey: "simkey")
        #endif
        guard let key else { return }
        var q = base
        q[kSecValueData as String] = Data(key.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
}
