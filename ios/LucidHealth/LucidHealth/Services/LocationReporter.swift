import Foundation
import CoreLocation
import MapKit
import Security
import UIKit

/// Where Fabi is, saved on his own server (v266, report_location). iOS wakes the app for each report, nothing polls:
/// a circle around the flat gives "left" and "back" (lamps, TV and Sonos hang on those two), a move of about 500 m
/// or a stay somewhere gives the place.
@MainActor
final class LocationReporter: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = LocationReporter()
    static let radius: CLLocationDistance = 150
    /// Letters and digits only. iOS ends the app at launch over any other name, and strap and alarm go with it.
    private static let monitorName = "keledHome"
    private static let conditionId = "home"
    private static let mostPending = 500

    struct Point: Codable, Equatable {
        let kind: String
        let at: Date
        var lat: Double?
        var lon: Double?
        var acc: Double?
        var city: String?

        var location: CLLocation? {
            guard let lat, let lon else { return nil }
            return CLLocation(latitude: lat, longitude: lon)
        }
    }

    @Published private(set) var isOn = false
    @Published private(set) var authStatus: CLAuthorizationStatus = .notDetermined
    @Published private(set) var homeSetAt: Date?
    @Published private(set) var last: Point?
    @Published private(set) var pendingCount = 0
    @Published private(set) var problem: String?
    @Published private(set) var busy = false

    private let manager = CLLocationManager()
    private let fixManager = CLLocationManager()
    /// iOS allows one open monitor per name, a second one takes the app down. Everybody waits for the same one.
    private var monitor: Task<CLMonitor, Never>?
    private var session: CLServiceSession?
    private var moving = false
    private var listening = false
    private var flushing = false
    private var retryWaits: [Int] = []
    private var fixWaiter: CheckedContinuation<CLLocation?, Never>?
    private var named: (place: CLLocation, city: String)?
    private var lastNameTry = Date.distantPast

    /// Screenshot runs show made-up states and save nothing; "live" uses the simulator's own location.
    private static let demo: String? = LucidScreen.current == nil
        ? nil : ProcessInfo.processInfo.environment["LOCATION_DEMO"] ?? "on"
    private var silent: Bool { Self.demo != nil && Self.demo != "live" }

    private override init() {
        super.init()
        if silent { showDemo(); return }
        isOn = UserDefaults.standard.bool(forKey: Keys.isOn)
        homeSetAt = UserDefaults.standard.object(forKey: Keys.homeSetAt) as? Date
        last = Self.load(Keys.last, as: Point.self)
        pendingCount = pending.count
        manager.delegate = self
        fixManager.delegate = self
        authStatus = manager.authorizationStatus
        let nc = NotificationCenter.default
        for name in [UIApplication.didBecomeActiveNotification, UIApplication.protectedDataDidBecomeAvailableNotification, .lucidReconnectBLE] {
            nc.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in
                    LocationReporter.shared.start()
                    await LocationReporter.shared.flush()
                }
            }
        }
    }

    // MARK: On and off

    /// Called at every launch, including the background launch iOS does for a crossing or a move.
    func start() {
        guard !silent else { return }
        // Before the first unlock after a restart the saved switch reads as off; the unlock notification comes back here.
        if !isOn { isOn = UserDefaults.standard.bool(forKey: Keys.isOn) }
        guard isOn, authStatus == .authorizedAlways else { return }
        if session == nil { session = CLServiceSession(authorization: .always) }
        if !moving {
            moving = true
            manager.startMonitoringSignificantLocationChanges()
            manager.startMonitoringVisits()
        }
        if !listening, homeSetAt != nil {
            listening = true
            Task { await listen() }
        }
    }

    func turn(on: Bool) {
        guard !silent, on != isOn else { return }
        isOn = on
        UserDefaults.standard.set(on, forKey: Keys.isOn)
        problem = nil
        guard on else {
            manager.stopMonitoringSignificantLocationChanges()
            manager.stopMonitoringVisits()
            moving = false
            session?.invalidate()
            session = nil
            pending = []
            Task { await currentMonitor().remove(Self.conditionId) }
            return
        }
        if authStatus == .authorizedAlways { start() } else { requestAlways() }
        Task { await armCircle(assuming: .unknown) }
    }

    /// iOS asks for While Using first and for Always second, each once. After that only its Settings can change it.
    func requestAlways() {
        guard !silent else { return }
        switch authStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse where !UserDefaults.standard.bool(forKey: Keys.askedAlways):
            UserDefaults.standard.set(true, forKey: Keys.askedAlways)
            manager.requestAlwaysAuthorization()
        default:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }

    private func authChanged(_ status: CLAuthorizationStatus) {
        let before = authStatus
        authStatus = status
        if status == .authorizedAlways { problem = nil }
        if isOn, before == .notDetermined, status == .authorizedWhenInUse { requestAlways() }
        start()
    }

    // MARK: Circle around the flat

    private func listen() async {
        let m = await currentMonitor()
        do {
            for try await event in await m.events { handle(event) }
        } catch {
            problem = "Leaving can't be noticed right now: \(error.localizedDescription)"
        }
        listening = false
    }

    private func currentMonitor() async -> CLMonitor {
        let opening = monitor ?? Task { await CLMonitor(Self.monitorName) }
        monitor = opening
        return await opening.value
    }

    private func handle(_ event: CLMonitor.Event) {
        guard isOn, event.identifier == Self.conditionId else { return }
        if event.authorizationDenied || event.authorizationDeniedGlobally || event.authorizationRestricted {
            problem = "Location is off for Keled Health, so leaving can't be noticed"
            return
        }
        if event.insufficientlyInUse || event.serviceSessionRequired {
            problem = "Location needs Always, or leaving can't be noticed"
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
        var p = Point(kind: kind, at: event.date)
        if kind == "back" {
            if let c = centre { p = Self.point(kind, event.date, c, 20) }
        } else if let here = manager.location, here.horizontalAccuracy >= 0, abs(here.timestamp.timeIntervalSince(event.date)) < 120 {
            p = Self.point(kind, event.date, here.coordinate, here.horizontalAccuracy)
        }
        add(p)
    }

    private var centre: CLLocationCoordinate2D? {
        let parts = (Keychain.get(Keys.centre) ?? "").split(separator: ",").compactMap { Double($0) }
        return parts.count == 2 ? CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1]) : nil
    }

    private func armCircle(assuming state: CLMonitor.Event.State) async {
        guard isOn, homeSetAt != nil, let centre else { return }
        let m = await currentMonitor()
        await m.add(CLMonitor.CircularGeographicCondition(center: centre, radius: Self.radius), identifier: Self.conditionId, assuming: state)
    }

    /// Takes the best fix it can get in a few tries and makes that the centre of the circle.
    func setHomeHere() async {
        guard !silent, !busy else { return }
        busy = true
        defer { busy = false }
        problem = nil
        var best: CLLocation?
        for _ in 0..<3 {
            if let fix = await oneFix(), fix.horizontalAccuracy > 0, best == nil || fix.horizontalAccuracy < best!.horizontalAccuracy { best = fix }
            if let b = best, b.horizontalAccuracy <= 25 { break }
        }
        guard let fix = best else {
            problem = problem ?? "No location fix. Try again near a window."
            return
        }
        guard fix.horizontalAccuracy <= 80 else {
            problem = "Fix too rough (±\(Int(fix.horizontalAccuracy)) m). Try again near a window."
            return
        }
        guard Keychain.set("\(fix.coordinate.latitude),\(fix.coordinate.longitude)", for: Keys.centre) else {
            problem = "Home could not be saved on this phone. Try again."
            return
        }
        UserDefaults.standard.set("back", forKey: Keys.side)
        let now = Date()
        UserDefaults.standard.set(now, forKey: Keys.homeSetAt)
        homeSetAt = now
        await armCircle(assuming: .satisfied)
        start()
        add(Self.point("move", fix.timestamp, fix.coordinate, fix.horizontalAccuracy))
    }

    private func oneFix() async -> CLLocation? {
        guard authStatus == .authorizedAlways || authStatus == .authorizedWhenInUse else {
            problem = "Allow location first"
            return nil
        }
        fixWaiter?.resume(returning: nil)
        fixManager.desiredAccuracy = kCLLocationAccuracyBest
        return await withCheckedContinuation { c in
            fixWaiter = c
            fixManager.requestLocation()
        }
    }

    private func resolveFix(_ l: CLLocation?) {
        fixWaiter?.resume(returning: l)
        fixWaiter = nil
    }

    // MARK: Moves and stays

    private func moved(_ l: CLLocation) {
        guard isOn, l.horizontalAccuracy >= 0, l.timestamp.timeIntervalSinceNow > -86_400 else { return }
        if let last, let there = last.location {
            // Every start repeats the last known place.
            guard l.timestamp > last.at else { return }
            if l.distance(from: there) < 100, l.timestamp.timeIntervalSince(last.at) < 900 { return }
        }
        add(Self.point("move", l.timestamp, l.coordinate, l.horizontalAccuracy))
    }

    private static func point(_ kind: String, _ at: Date, _ c: CLLocationCoordinate2D, _ acc: Double) -> Point {
        Point(kind: kind, at: at, lat: (c.latitude * 1e5).rounded() / 1e5, lon: (c.longitude * 1e5).rounded() / 1e5, acc: acc.rounded())
    }

    // MARK: Delivery

    private func add(_ p: Point) {
        LucidScreen.trace("location \(p.kind) queued")
        pending = Array((pending + [p]).suffix(Self.mostPending))
        if last == nil || p.at >= last!.at { remember(p) }
        retryWaits = [20, 60, 180]
        Task { await flush() }
    }

    private func remember(_ p: Point) {
        last = p
        Self.save(p, Keys.last)
    }

    /// Sends everything the server does not have yet, oldest first. A point can arrive twice, the server keeps it once.
    func flush() async {
        guard !silent, !flushing, !pending.isEmpty else { return }
        flushing = true
        let assertion = BackgroundAssertion("location")
        defer {
            flushing = false
            assertion.end()
        }
        await nameNewest()
        while !pending.isEmpty {
            let batch = Array(pending.prefix(100))
            let code = await SupabaseClient.shared.saveLocations(batch)
            guard (200..<300).contains(code) else {
                problem = code == 0 ? "Server not reachable, will send it as soon as it is"
                    : code == 401 ? "Not signed in to your server, will try again" : "The server answered \(code), will try again"
                retryLater()
                return
            }
            // More can have been added while this was on its way, so only what was sent goes.
            let before = pendingCount
            pending.removeAll { batch.contains($0) }
            problem = nil
            guard pendingCount < before else { return }
        }
    }

    /// He leaves just as the phone drops the home Wi-Fi, so the first try can hit a dead link.
    private func retryLater() {
        guard !retryWaits.isEmpty else { return }
        let wait = retryWaits.removeFirst()
        Task {
            try? await Task.sleep(for: .seconds(wait))
            await flush()
        }
    }

    /// Asks Apple for the town, at most once a minute and only after about a kilometre. Without an answer the place goes without a name.
    private func nameNewest() async {
        guard let i = pending.lastIndex(where: { $0.lat != nil }), pending[i].city == nil, let here = pending[i].location else { return }
        let p = pending[i]
        var city: String?
        if let named, here.distance(from: named.place) < 1000 {
            city = named.city
        } else if Date().timeIntervalSince(lastNameTry) > 60, let request = MKReverseGeocodingRequest(location: here) {
            lastNameTry = Date()
            let timeout = Task {
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { request.cancel() }
            }
            city = try? await request.mapItems.first?.addressRepresentations?.cityName
            timeout.cancel()
            if let city { named = (here, city) }
        }
        guard let city, let now = pending.firstIndex(of: p) else { return }
        var list = pending
        list[now].city = city
        pending = list
        if last == p { remember(list[now]) }
    }

    private var pending: [Point] {
        get { Self.load(Keys.pending, as: [Point].self) ?? [] }
        set { Self.save(newValue, Keys.pending); pendingCount = newValue.count }
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        Task { @MainActor in self.authChanged(s) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last else { return }
        let id = ObjectIdentifier(manager)
        Task { @MainActor in
            if id == ObjectIdentifier(self.fixManager) { self.resolveFix(l) } else { self.moved(l) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let c = visit.coordinate, acc = visit.horizontalAccuracy
        let stillThere = visit.departureDate == .distantFuture
        let at = stillThere ? (visit.arrivalDate == .distantPast ? Date() : visit.arrivalDate) : visit.departureDate
        let id = ObjectIdentifier(manager)
        Task { @MainActor in
            // Visits go to every location manager of the app, one of them is enough.
            guard self.isOn, id == ObjectIdentifier(self.manager), acc >= 0 else { return }
            self.add(Self.point(stillThere ? "arrive" : "depart", at, c, acc))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let id = ObjectIdentifier(manager)
        Task { @MainActor in
            if id == ObjectIdentifier(self.fixManager) { self.resolveFix(nil) }
        }
    }

    // MARK: Screenshots

    private func showDemo() {
        let demo = Self.demo ?? "on"
        let at = Date(timeIntervalSinceNow: -23 * 60)
        isOn = demo != "off"
        authStatus = demo == "on" ? .authorizedAlways : demo == "asked" ? .authorizedWhenInUse : demo == "denied" ? .denied : .notDetermined
        guard demo == "on" || demo == "denied" else { return }
        homeSetAt = Date(timeIntervalSinceNow: -3 * 86_400)
        last = Point(kind: demo == "on" ? "move" : "left", at: at, lat: 52.5163, lon: 13.3777, acc: 65, city: "Berlin")
        if demo == "denied" {
            pendingCount = 2
            problem = "Server not reachable, will send it as soon as it is"
        }
    }

    /// CI only: turns itself on and takes the simulator's place as home, so a simulated walk must give "left" and "back".
    func runLiveDemo() async {
        guard Self.demo == "live" else { return }
        turn(on: true)
        for _ in 0..<20 where authStatus != .authorizedAlways { try? await Task.sleep(for: .seconds(0.5)) }
        await setHomeHere()
        let circles = await currentMonitor().identifiers.count
        LucidScreen.trace("location home \(homeSetAt == nil ? "not set: \(problem ?? "no reason")" : "set") auth=\(authStatus.rawValue) circles=\(circles)")
    }

    // MARK: Storage

    private enum Keys {
        static let isOn = "location.isOn"
        static let homeSetAt = "location.homeSetAt"
        static let side = "location.side"
        static let askedAlways = "location.askedAlways"
        static let last = "location.last"
        static let pending = "location.pending"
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
        private static let service = "com.fabi.lucidhealth.location"

        private static func query(_ account: String) -> [String: Any] {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        }

        static func set(_ value: String, for account: String) -> Bool {
            SecItemDelete(query(account) as CFDictionary)
            var add = query(account)
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }

        static func get(_ account: String) -> String? {
            var q = query(account)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
            return String(data: d, encoding: .utf8)
        }
    }
}

extension SupabaseClient {
    /// The server's HTTP code, 401 without a login, 0 when it could not be reached.
    func saveLocations(_ points: [LocationReporter.Point]) async -> Int {
        let rows = points.map { p -> [String: Any] in
            var row: [String: Any] = ["kind": p.kind, "at": Int(p.at.timeIntervalSince1970 * 1000)]
            if let lat = p.lat, let lon = p.lon { row["lat"] = lat; row["lon"] = lon }
            if let acc = p.acc { row["acc"] = acc }
            if let city = p.city { row["city"] = city }
            return row
        }
        do {
            try await ensureAuth()
            guard let token = accessToken, let url = URL(string: "\(baseURL)/rest/v1/rpc/report_location") else { return 401 }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(anonKey, forHTTPHeaderField: "apikey")
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["p_points": rows])
            let (_, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 { accessToken = nil }
            return code
        } catch {
            return 0
        }
    }
}
