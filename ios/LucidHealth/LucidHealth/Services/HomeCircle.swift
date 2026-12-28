import Foundation
import CoreLocation
import Security
import UIKit

/// Home circle: tells keled-home on Fabi's PC only "left" or "back" when the phone crosses a
/// circle around the flat. Nothing runs while he is home: iOS wakes the app only on a crossing.
/// The centre is taken on this phone, kept in its Keychain and never sent anywhere.
@MainActor
final class HomeCircle: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = HomeCircle()
    static let radius: CLLocationDistance = 150
    private static let monitorName = "keled-home"
    private static let conditionId = "home"

    struct Report: Codable, Equatable {
        let kind: String
        let at: Date
        var delivered: Bool
    }

    /// The setup string the home page copies: keled-home|<https base url>|<phone key>.
    struct Link {
        let raw: String
        let base: URL
        let key: String

        init?(_ s: String) {
            let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0] == "keled-home",
                  let url = URL(string: parts[1]), url.scheme == "https", url.host != nil,
                  parts[2].count >= 16, parts[2].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return nil }
            raw = parts.joined(separator: "|")
            base = url
            key = parts[2]
        }
    }

    @Published private(set) var authStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var homeSetAt: Date?
    @Published private(set) var linkHost: String?
    @Published private(set) var lastReport: Report?
    @Published private(set) var pendingCount = 0
    @Published private(set) var problem: String?
    @Published private(set) var busy = false

    private let manager = CLLocationManager()
    private var monitor: CLMonitor?
    private var session: CLServiceSession?
    private var listening = false
    private var flushing = false
    private var retryWaits: [Int] = []
    private var fixWaiter: CheckedContinuation<CLLocation?, Never>?

    private override init() {
        super.init()
        manager.delegate = self
        authStatus = manager.authorizationStatus
        homeSetAt = UserDefaults.standard.object(forKey: Keys.homeSetAt) as? Date
        linkHost = Keychain.get(Keys.link).flatMap(Link.init)?.base.host
        lastReport = Self.load(Keys.last, as: Report.self)
        pendingCount = pending.count
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in await HomeCircle.shared.flush() }
        }
        nc.addObserver(forName: .lucidReconnectBLE, object: nil, queue: .main) { _ in
            Task { @MainActor in await HomeCircle.shared.flush() }
        }
    }

    // MARK: Lifecycle

    /// Called at every launch, including the background relaunch iOS does for a crossing.
    func start() {
        guard !listening, homeSetAt != nil else { return }
        listening = true
        if session == nil { session = CLServiceSession(authorization: .always) }
        Task { await listen() }
    }

    private func listen() async {
        let m = await currentMonitor()
        do {
            for try await event in await m.events { handle(event) }
        } catch {
            problem = "Home circle stopped: \(error.localizedDescription)"
        }
        listening = false
    }

    private func currentMonitor() async -> CLMonitor {
        if let monitor { return monitor }
        let m = await CLMonitor(Self.monitorName)
        monitor = m
        return m
    }

    private func handle(_ event: CLMonitor.Event) {
        guard event.identifier == Self.conditionId else { return }
        if event.authorizationDenied || event.authorizationDeniedGlobally || event.authorizationRestricted {
            problem = "Location is off for Keled Health, so leaving cannot be noticed"
            return
        }
        if event.insufficientlyInUse || event.serviceSessionRequired {
            problem = "Location needs Always for the home circle"
            return
        }
        let kind: String
        switch event.state {
        case .satisfied: kind = "back"
        case .unsatisfied: kind = "left"
        default: return
        }
        // Same side as the last crossing: nothing was crossed, never send it twice.
        guard UserDefaults.standard.string(forKey: Keys.side) != kind else { return }
        UserDefaults.standard.set(kind, forKey: Keys.side)
        enqueue(Report(kind: kind, at: event.date, delivered: false))
        retryWaits = [20, 60, 180]
        Task { await flush() }
    }

    // MARK: Setup

    func link(from text: String) {
        guard let l = Link(text) else {
            problem = "That is not the phone setup. Copy it on the home page, under Your phone."
            return
        }
        Keychain.set(l.raw, for: Keys.link)
        linkHost = l.base.host
        problem = nil
        Task { await flush() }
    }

    func requestAlways() {
        if authStatus == .denied || authStatus == .restricted {
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            return
        }
        // iOS asks for the step from While Using to Always once; after that only its Settings can change it.
        if authStatus == .authorizedWhenInUse {
            if UserDefaults.standard.bool(forKey: Keys.askedAlways) {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                return
            }
            UserDefaults.standard.set(true, forKey: Keys.askedAlways)
        }
        manager.requestAlwaysAuthorization()
    }

    /// Takes the best fix it can get in a few tries and makes that the centre of the circle.
    func setHomeHere() async {
        busy = true
        defer { busy = false }
        problem = nil
        var best: CLLocation?
        for _ in 0..<3 {
            if let fix = await oneFix(), fix.horizontalAccuracy > 0, best == nil || fix.horizontalAccuracy < best!.horizontalAccuracy { best = fix }
            if let b = best, b.horizontalAccuracy <= 25 { break }
        }
        guard let fix = best else { problem = "No location fix. Try again near a window."; return }
        guard fix.horizontalAccuracy <= 80 else { problem = "Fix too rough (±\(Int(fix.horizontalAccuracy)) m). Try again near a window."; return }
        Keychain.set("\(fix.coordinate.latitude),\(fix.coordinate.longitude)", for: Keys.centre)
        let m = await currentMonitor()
        await m.add(CLMonitor.CircularGeographicCondition(center: fix.coordinate, radius: Self.radius), identifier: Self.conditionId, assuming: .satisfied)
        UserDefaults.standard.set("back", forKey: Keys.side)
        let now = Date()
        UserDefaults.standard.set(now, forKey: Keys.homeSetAt)
        homeSetAt = now
        start()
    }

    func forget() async {
        let m = await currentMonitor()
        await m.remove(Self.conditionId)
        for k in [Keys.homeSetAt, Keys.side, Keys.last, Keys.pending] { UserDefaults.standard.removeObject(forKey: k) }
        Keychain.delete(Keys.centre)
        homeSetAt = nil
        lastReport = nil
        pendingCount = 0
        problem = nil
    }

    private func oneFix() async -> CLLocation? {
        guard authStatus == .authorizedAlways || authStatus == .authorizedWhenInUse else {
            problem = "Allow location first"
            return nil
        }
        fixWaiter?.resume(returning: nil)
        manager.desiredAccuracy = kCLLocationAccuracyBest
        return await withCheckedContinuation { c in
            fixWaiter = c
            manager.requestLocation()
        }
    }

    // MARK: Delivery

    /// Sends everything not yet delivered, oldest first. A report the PC already has a newer one
    /// for (409) or finds malformed (400) is dropped; anything else waits for the next try.
    func flush() async {
        guard !flushing, !pending.isEmpty else { return }
        guard let link = Keychain.get(Keys.link).flatMap(Link.init) else {
            problem = "Paste the phone setup from the home page"
            return
        }
        flushing = true
        let assertion = BackgroundAssertion("home-circle")
        defer {
            flushing = false
            assertion.end()
        }
        var queue = pending
        while let r = queue.first {
            let code = await post(r, link)
            switch code {
            case 200, 400, 409:
                queue.removeFirst()
                var done = r
                done.delivered = code == 200
                remember(done)
                problem = nil
            case 403:
                problem = "The PC refused the key. Copy the phone setup again."
                pending = queue
                return
            default:
                problem = code == 0 ? "PC not reachable, will send it as soon as it is" : "The PC answered \(code), will try again"
                pending = queue
                retryLater()
                return
            }
        }
        pending = queue
    }

    /// He leaves just as the phone drops the home Wi-Fi, so the first try can hit a dead link. Without this the
    /// report waits until the app is opened or iOS grants a background refresh, and the PC drops it after 6 h.
    private func retryLater() {
        guard !retryWaits.isEmpty else { return }
        let wait = retryWaits.removeFirst()
        Task {
            try? await Task.sleep(for: .seconds(wait))
            await flush()
        }
    }

    private func post(_ r: Report, _ link: Link) async -> Int {
        var req = URLRequest(url: link.base.appendingPathComponent("api/phone"), timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("1", forHTTPHeaderField: "x-keled-home")
        req.setValue(link.key, forHTTPHeaderField: "x-keled-phone")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["event": r.kind, "at": Int(r.at.timeIntervalSince1970 * 1000)])
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode ?? 0
        } catch {
            return 0
        }
    }

    private func enqueue(_ r: Report) {
        var q = pending
        q.append(r)
        pending = Array(q.suffix(20))
        remember(r)
    }

    private func remember(_ r: Report) {
        lastReport = r
        Self.save(r, Keys.last)
    }

    private var pending: [Report] {
        get { Self.load(Keys.pending, as: [Report].self) ?? [] }
        set { Self.save(newValue, Keys.pending); pendingCount = newValue.count }
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        Task { @MainActor in self.authStatus = s }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let l = locations.last
        Task { @MainActor in self.resolveFix(l) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.resolveFix(nil) }
    }

    private func resolveFix(_ l: CLLocation?) {
        fixWaiter?.resume(returning: l)
        fixWaiter = nil
    }

    // MARK: Storage

    private enum Keys {
        static let homeSetAt = "homeCircle.setAt"
        static let side = "homeCircle.side"
        static let askedAlways = "homeCircle.askedAlways"
        static let last = "homeCircle.last"
        static let pending = "homeCircle.pending"
        static let link = "link"
        static let centre = "centre"
    }

    private static func load<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    private static func save<T: Encodable>(_ value: T, _ key: String) {
        if let d = try? JSONEncoder().encode(value) { UserDefaults.standard.set(d, forKey: key) }
    }

    /// This device only, readable after the first unlock so a crossing on a locked phone still sends.
    private enum Keychain {
        private static let service = "com.fabi.lucidhealth.home-circle"

        private static func query(_ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }

        static func set(_ value: String, for account: String) {
            SecItemDelete(query(account) as CFDictionary)
            var add = query(account)
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }

        static func get(_ account: String) -> String? {
            var q = query(account)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }

        static func delete(_ account: String) {
            SecItemDelete(query(account) as CFDictionary)
        }
    }
}
