import SwiftUI

// MARK: - Live workout on the approved V3 board (minerva/jobs/lh3-full, "Live ride").
// Speed, distance and the route map have no source, so the tiles are what the server does measure.

struct LiveRideV3View: View {
    let session: SupabaseClient.WorkoutSession
    let onClosed: () -> Void

    @State private var live: SupabaseClient.WorkoutLive? = nil
    @State private var showFinish = false
    @State private var showDiscard = false
    @State private var summary: SupabaseClient.WorkoutSummary? = nil
    @State private var finishing = false
    @ObservedObject private var tracker = WorkoutTracker.shared
    @Environment(\.scenePhase) private var scenePhase

    private var outdoor: Bool { tracker.isOutdoor(session.id) }
    private var steady: Bool { session.typeKey.hasPrefix("cardio") || session.typeKey == "run" }

    var body: some View {
        ZStack {
            V3.bg.ignoresSafeArea()
            if let summary {
                finishedBody(summary)
            } else {
                liveBody
            }
        }
        .task(id: scenePhase) {
            // nothing on screen to update in the background, so no polling there
            guard scenePhase == .active else { return }
            while !Task.isCancelled && summary == nil {
                if let l = await SupabaseClient.shared.workoutLive(id: session.id) {
                    await MainActor.run { live = l }
                }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        .onAppear { tracker.resume(session: session) }
        .keepsScreenAwake(summary == nil)
        .sheet(isPresented: $showFinish) {
            LiveRideFinishSheet(session: session, busy: $finishing, gpsDistance: tracker.hasRoute) { km, load, rpe in
                Task {
                    await MainActor.run { finishing = true }
                    await tracker.stop(sessionId: session.id)
                    let s = await SupabaseClient.shared.workoutFinish(
                        id: session.id, distanceKm: km, load: load, rpe: rpe
                    )
                    var track: SupabaseClient.WorkoutTrackResult? = nil
                    if s != nil { track = await tracker.upload(sessionId: session.id) }
                    await MainActor.run {
                        finishing = false
                        showFinish = false
                        if var s {
                            if let d = track?.distanceKm, d > 0 {
                                s = SupabaseClient.WorkoutSummary(durationSec: s.durationSec, distanceKm: d, kcal: s.kcal,
                                                                  kcalSource: s.kcalSource, hrAvg: s.hrAvg, headline: s.headline)
                            }
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            summary = s
                        } else {
                            UINotificationFeedbackGenerator().notificationOccurred(.error)
                        }
                    }
                }
            }
            .presentationDetents([.medium])
            .presentationBackground(V3.sheet)
        }
        .confirmationDialog("Discard this workout?", isPresented: $showDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) { discard() }
            Button("Keep going", role: .cancel) {}
        }
    }

    // MARK: Live

    private var zoneIndex: Int {
        switch live?.zone ?? "" {
        case let z where z.hasPrefix("zone 5"): return 4
        case let z where z.hasPrefix("zone 4"): return 3
        case let z where z.hasPrefix("zone 3"): return 2
        case let z where z.hasPrefix("zone 2"): return 1
        default: return 0
        }
    }

    private var zoneColor: Color {
        switch zoneIndex {
        case 4: return V3.red
        case 3: return V3.amber
        case 2: return V3.strain
        case 1: return V3.energy
        default: return V3.t2
        }
    }

    private var zoneText: String {
        let z: String = live?.zone ?? "warm-up"
        guard let first = z.first else { return "Warm-up" }
        return first.uppercased() + z.dropFirst()
    }

    private var liveBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 0) {
                    topRow
                    if steady {
                        SteadyZonePanel(sessionId: session.id).padding(.top, 14)
                    }
                    clockBlock
                    heroBlock
                    statRow
                    zoneCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.hidden)
            footer
        }
    }

    private var topRow: some View {
        HStack(spacing: 8) {
            Text(session.emoji)
                .font(.system(size: 15))
                .frame(width: 26, height: 26)
                .background(V3.strain.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(session.label).font(V3Font.text(15, .semibold)).foregroundStyle(V3.t2).lineLimit(1)
            Spacer(minLength: 8)
            V3Pill(dot: V3.heart, text: "Live")
        }
        .padding(.horizontal, 4)
        .padding(.top, 14)
    }

    private var clockBlock: some View {
        VStack(spacing: 0) {
            Text("Elapsed").font(V3Font.text(13, .semibold)).foregroundStyle(V3.t2)
            // the system ticks this text itself; a 1 s TimelineView re-laid out the whole screen every second
            Text(timerInterval: session.startedAt...Date.distantFuture, countsDown: false)
                .font(V3Font.num(56))
                .tracking(-2.8)
                .foregroundStyle(V3.t1)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 14)
    }

    private var heroBlock: some View {
        LiveRideHeartRing(hr: live?.hrNow, zoneIndex: zoneIndex, zoneText: zoneText, zoneColor: zoneColor, hasLive: live != nil)
            .background(alignment: .center) { V3Glow(color: V3.strain) }
            .frame(maxWidth: .infinity)
            .padding(.top, 20)
            .padding(.bottom, 4)
    }

    private var statRow: some View {
        HStack(spacing: 10) {
            LiveRideStat(label: "Energy", value: live.map { "\($0.kcal)" }, unit: "kcal", color: V3.kcal)
            if outdoor {
                LiveRideStat(label: "Distance", value: tracker.pointCount >= 2 ? String(format: "%.2f", tracker.liveKm) : nil,
                             unit: tracker.locationDenied ? "no GPS" : "km", color: V3.t1)
            } else {
                LiveRideStat(label: "Average", value: live?.hrAvg.map { "\($0)" }, unit: "bpm", color: V3.t1)
            }
            LiveRideStat(label: "Peak", value: live?.hrPeak.map { "\($0)" }, unit: "bpm", color: V3.heart)
        }
        .padding(.top, 16)
    }

    private var zoneCard: some View {
        V3Card {
            V3CardHeader(title: "Heart rate zone", trailing: live == nil ? nil : zoneText)
            HStack(spacing: 4) {
                ForEach(0..<5, id: \.self) { i in
                    Capsule()
                        .fill(live != nil && i == zoneIndex ? zoneColor : V3.track)
                        .frame(height: live != nil && i == zoneIndex ? 8 : 5)
                }
            }
            .frame(height: 10)
            .animation(.easeOut(duration: 0.25), value: zoneIndex)
        }
        .padding(.top, 10)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            V3Button(title: "Discard", secondary: true) {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showDiscard = true
            }
            V3Button(title: "Finish", symbol: "stop.fill") {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                showFinish = true
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func discard() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        tracker.cancel()
        Task {
            await SupabaseClient.shared.workoutCancel(id: session.id)
            await MainActor.run { onClosed() }
        }
    }

    // MARK: Finished

    private func finishedBody(_ s: SupabaseClient.WorkoutSummary) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            VStack(spacing: 0) {
                Text(session.emoji).font(.system(size: 44))
                Text(s.headline)
                    .font(V3Font.text(22, .bold))
                    .tracking(-0.66)
                    .foregroundStyle(V3.t1)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 14)
                    .padding(.horizontal, 12)
                if s.kcalSource != "hr" {
                    Text("Estimated from resistance, strap was off")
                        .font(V3Font.text(13))
                        .foregroundStyle(V3.t2)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                }
            }
            HStack(spacing: 10) {
                LiveRideStat(label: "Time", value: Self.clock(TimeInterval(s.durationSec)), unit: "", color: V3.t1)
                LiveRideStat(label: "Energy", value: "\(s.kcal)", unit: "kcal", color: V3.kcal)
                if let d = s.distanceKm {
                    LiveRideStat(label: "Distance", value: String(format: "%.1f", d), unit: "km", color: V3.t1)
                } else {
                    LiveRideStat(label: "Average", value: s.hrAvg.map { "\($0)" }, unit: "bpm", color: V3.heart)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 24)
            Spacer(minLength: 0)
            V3Button(title: "Done") {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                onClosed()
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    private static func clock(_ secs: TimeInterval) -> String {
        let t: Int = max(0, Int(secs))
        let h: Int = t / 3600, m: Int = (t % 3600) / 60, s: Int = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

// MARK: - Screen stays on during a workout

private struct KeepScreenAwake: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { UIApplication.shared.isIdleTimerDisabled = active }
            .onChange(of: active) { _, now in UIApplication.shared.isIdleTimerDisabled = now }
            .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

extension View {
    /// The phone does not auto-lock while this view is up and `active` holds; released when it goes away.
    func keepsScreenAwake(_ active: Bool = true) -> some View { modifier(KeepScreenAwake(active: active)) }
}

// MARK: - Private pieces

private struct LiveRideHeartRing: View {
    let hr: Int?
    let zoneIndex: Int
    let zoneText: String
    let zoneColor: Color
    let hasLive: Bool

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                if let hr {
                    V3Ring(progress: Double(zoneIndex + 1) / 5.0, color: V3.heart, lineWidth: 15)
                    VStack(spacing: 4) {
                        Text("\(hr)").font(V3Font.num(58)).tracking(-2.6).foregroundStyle(V3.t1)
                        Text("bpm").font(V3Font.text(13)).foregroundStyle(V3.t2)
                    }
                } else {
                    V3Ring(progress: 0, color: V3.heart, lineWidth: 15, dashed: true)
                    Text(hasLive ? "No data" : "Syncing")
                        .font(V3Font.text(24, .semibold))
                        .foregroundStyle(V3.t3)
                }
            }
            .frame(width: 172, height: 172)
            Text("Heart rate").font(V3Font.text(15, .semibold)).foregroundStyle(V3.t1).padding(.top, 10)
            Text(hr == nil ? "Waiting for the strap" : zoneText)
                .font(V3Font.text(12, .semibold))
                .foregroundStyle(hr == nil ? V3.t2 : zoneColor)
                .padding(.top, 2)
        }
        .fixedSize()
    }
}

private struct LiveRideStat: View {
    let label: String
    let value: String?
    let unit: String
    let color: Color

    var body: some View {
        V3Card(padding: 12) {
            VStack(spacing: 6) {
                Text(label).font(V3Font.text(13, .semibold)).foregroundStyle(V3.t2).lineLimit(1)
                if let value {
                    Text(value)
                        .font(V3Font.num(26))
                        .tracking(-0.78)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                } else {
                    Text("No data").font(V3Font.text(15, .semibold)).foregroundStyle(V3.t3).lineLimit(1)
                }
                Text(unit.isEmpty ? " " : unit).font(V3Font.text(12)).foregroundStyle(V3.t2)
            }
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Finish sheet (distance / resistance / effort)

private struct LiveRideFinishSheet: View {
    let session: SupabaseClient.WorkoutSession
    @Binding var busy: Bool
    var gpsDistance: Bool = false
    let onSave: (Double?, Int?, Int?) -> Void

    @State private var kmText = ""
    @State private var load: Int? = nil
    @State private var rpe: Int? = nil
    @FocusState private var kmFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("How was it?")
                .font(V3Font.text(22, .bold))
                .tracking(-0.66)
                .foregroundStyle(V3.t1)
                .padding(.top, 22)

            if session.tracksDistance && !gpsDistance { distanceField }

            if session.tracksLoad {
                scale(title: "Resistance", value: $load, tint: V3.strain)
            }

            scale(title: "Effort (RPE)", value: $rpe, tint: V3.amber)

            Spacer(minLength: 0)

            V3Button(title: busy ? "Saving" : "Save") {
                let km: Double? = Double(kmText.replacingOccurrences(of: ",", with: "."))
                onSave(km, load, rpe)
            }
            .disabled(busy)
            .opacity(busy ? 0.5 : 1)
            .padding(.bottom, 16)
        }
        .padding(.horizontal, 20)
        .background(V3.sheet.ignoresSafeArea())
    }

    private var distanceField: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Distance").font(V3Font.text(13, .semibold)).foregroundStyle(V3.t2)
            HStack(spacing: 8) {
                TextField("0.0", text: $kmText)
                    .keyboardType(.decimalPad)
                    .focused($kmFocused)
                    .font(V3Font.num(17, .semibold))
                    .foregroundStyle(V3.t1)
                    .padding(.horizontal, 14)
                    .frame(width: 120, height: 44)
                    .background(V3.card2, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text("km").font(V3Font.text(14, .semibold)).foregroundStyle(V3.t2)
            }
        }
    }

    @ViewBuilder
    private func scale(title: String, value: Binding<Int?>, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(V3Font.text(13, .semibold)).foregroundStyle(V3.t2)
                Spacer(minLength: 8)
                if let v = value.wrappedValue {
                    Text("\(v)").font(V3Font.num(13, .semibold)).foregroundStyle(tint)
                }
            }
            HStack(spacing: 4) {
                ForEach(1...10, id: \.self) { n in
                    Button {
                        UISelectionFeedbackGenerator().selectionChanged()
                        value.wrappedValue = (value.wrappedValue == n) ? nil : n
                    } label: {
                        Text("\(n)")
                            .font(V3Font.num(12))
                            .foregroundStyle(value.wrappedValue == n ? V3.ink : V3.t2)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(value.wrappedValue == n ? tint : V3.card2)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - Steady zone: hold one heart-rate band for a cardio hour, with a soft strap nudge on drift.
// Runs on the strap's 1 Hz readings on the BLE queue, so the nudges keep coming while a video app is in front.

enum SteadySide { case warmup, below, inBand, above }

final class SteadyZoneCoach: ObservableObject {
    static let shared = SteadyZoneCoach()

    struct Snapshot: Equatable {
        var hr: Int? = nil
        var side: SteadySide = .warmup
        var inBandSec = 0
        var elapsedSec = 0
        var streakSec = 0
        var bestSec = 0
        var lastSampleAt: Date? = nil
    }

    static let width = 15
    static let deadBand = 3.0, dwellSec = 20.0, cooldownSec = 90.0, smoothSec = 10.0

    @Published private(set) var snap = Snapshot()
    @Published private(set) var low: Int
    @Published var buzz: Bool {
        didSet {
            UserDefaults.standard.set(buzz, forKey: "steady.buzz")
            let v = buzz
            q.async { self.buzzOn = v }
        }
    }
    var high: Int { low + Self.width }

    private let q = DispatchQueue(label: "lucid.steady")
    private var active = false
    private var sessionId: String? = nil
    private var window: [(Date, Double)] = []
    private var side: SteadySide = .warmup
    private var outSince: Date? = nil
    private var lastCue: Date? = nil
    private var lastTick: Date? = nil
    private var inBand = 0.0, elapsed = 0.0, streak = 0.0, best = 0.0
    private var bandLow = 120.0, bandHigh = 135.0, buzzOn = true

    private init() {
        let d = UserDefaults.standard
        let l = d.object(forKey: "steady.low") as? Int ?? 120
        low = l
        buzz = d.object(forKey: "steady.buzz") as? Bool ?? true
        bandLow = Double(l)
        bandHigh = Double(l + Self.width)
        buzzOn = buzz
    }

    /// Same session keeps its totals when the screen is reopened; a new one starts clean.
    func start(sessionId id: String) {
        q.async {
            if self.sessionId != id {
                self.sessionId = id
                self.window = []; self.side = .warmup; self.outSince = nil; self.lastCue = nil; self.lastTick = nil
                self.inBand = 0; self.elapsed = 0; self.streak = 0; self.best = 0
                self.publish(Snapshot())
            }
            self.lastTick = nil
            self.active = true
        }
    }

    func stop() { q.async { self.active = false } }

    #if DEBUG
    /// Simulator screenshot only: a mid-ride state, since there is no strap there.
    func demo() {
        q.async {
            self.active = false
            self.publish(Snapshot(hr: 128, side: .inBand, inBandSec: 1112, elapsedSec: 1440, streakSec: 312, bestSec: 548,
                                  lastSampleAt: .distantFuture))
        }
    }
    #endif

    func shift(_ delta: Int) {
        let l = min(max(low + delta, 90), 170)
        low = l
        UserDefaults.standard.set(l, forKey: "steady.low")
        q.async { self.bandLow = Double(l); self.bandHigh = Double(l + Self.width) }
    }

    /// Called on the BLE queue for every strap reading; a no-op unless a cardio screen is open.
    func feed(_ hr: Int, ble: BLEManager) {
        q.async { self.step(hr: Double(hr), now: Date(), ble: ble) }
    }

    private func step(hr: Double, now: Date, ble: BLEManager) {
        guard active, hr > 30 else { return }
        // after a strap gap the old readings and the out-of-band clock are stale: start the 20 s dwell over
        if let t = lastTick, now.timeIntervalSince(t) > Self.smoothSec { window = []; outSince = nil }
        let dt = lastTick.map { min(now.timeIntervalSince($0), 2) } ?? 0
        lastTick = now
        window.append((now, hr))
        window.removeAll { now.timeIntervalSince($0.0) > Self.smoothSec }
        let smooth = window.map { $0.1 }.reduce(0, +) / Double(window.count)

        // 3 bpm either side of the band changes nothing, so a wobble on the edge never flips the state
        let raw: SteadySide? = smooth < bandLow - Self.deadBand ? .below
            : smooth > bandHigh + Self.deadBand ? .above
            : (smooth >= bandLow && smooth <= bandHigh) ? .inBand : nil
        if side == .warmup {
            if raw == .inBand { side = .inBand }
        } else if let raw {
            side = raw
        }

        if side != .warmup { elapsed += dt }
        if side == .inBand {
            outSince = nil
            inBand += dt
            streak += dt
            best = max(best, streak)
        } else if side != .warmup {
            if outSince == nil { outSince = now }
            if let o = outSince, now.timeIntervalSince(o) >= Self.dwellSec {
                streak = 0
                if buzzOn, lastCue.map({ now.timeIntervalSince($0) >= Self.cooldownSec }) ?? true {
                    lastCue = now
                    ble.cuePulses(side == .below ? 1 : 2)
                }
            }
        }
        publish(Snapshot(hr: Int(smooth.rounded()), side: side, inBandSec: Int(inBand), elapsedSec: Int(elapsed),
                         streakSec: Int(streak), bestSec: Int(best), lastSampleAt: now))
    }

    private func publish(_ s: Snapshot) {
        // never relayout SwiftUI from the background (MetricKit build 250 kill)
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active { self.snap = s }
        }
    }
}

private struct SteadyZonePanel: View {
    let sessionId: String
    @ObservedObject var coach = SteadyZoneCoach.shared

    var body: some View {
        // ticks only so a dropped strap reads as "No strap signal" instead of a frozen number
        TimelineView(.periodic(from: .now, by: 5)) { ctx in
            let s = coach.snap
            let stale = s.lastSampleAt.map { ctx.date.timeIntervalSince($0) > 10 } ?? true
            let color = stale ? V3.t2 : tint(s.side)
            V3Card {
                VStack(spacing: 14) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Steady").font(V3Font.text(15, .semibold)).foregroundStyle(V3.t2)
                        Spacer()
                        Text("\(coach.low)–\(coach.high) bpm").font(V3Font.text(13, .semibold)).foregroundStyle(V3.t2)
                    }
                    HStack(alignment: .lastTextBaseline, spacing: 10) {
                        Text(s.hr.map { "\($0)" } ?? "--")
                            .font(V3Font.num(72))
                            .tracking(-2)
                            .foregroundStyle(color)
                        Text(stale ? "No strap signal" : label(s.side))
                            .font(V3Font.text(20, .semibold))
                            .foregroundStyle(color)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Spacer(minLength: 0)
                    }
                    gauge(hr: stale ? nil : s.hr, color: color)
                    HStack(spacing: 10) {
                        stat("In band", clock(s.inBandSec),
                             s.elapsedSec >= 60 ? "\(Int((Double(s.inBandSec) / Double(s.elapsedSec) * 100).rounded()))%" : nil)
                        stat("Streak", clock(s.streakSec), nil)
                        stat("Best", clock(s.bestSec), nil)
                    }
                    beads(filled: s.inBandSec / 300)
                    controls
                }
            }
            .animation(.easeOut(duration: 0.3), value: s.side)
        }
        .onAppear {
            coach.start(sessionId: sessionId)
            #if DEBUG
            if LucidScreen.current == .liveRide { coach.demo() }
            #endif
        }
        .onDisappear { coach.stop() }
        .lucidRendered(.liveRide)
    }

    private func tint(_ side: SteadySide) -> Color {
        switch side {
        case .inBand: return V3.green
        case .below: return V3.sleep
        case .above: return V3.amber
        case .warmup: return V3.t2
        }
    }

    private func label(_ side: SteadySide) -> String {
        switch side {
        case .inBand: return "Hold it"
        case .below: return "Push a little"
        case .above: return "Ease off"
        case .warmup: return "Warm up into the band"
        }
    }

    private func clock(_ sec: Int) -> String { String(format: "%d:%02d", sec / 60, sec % 60) }

    private func gauge(hr: Int?, color: Color) -> some View {
        let lo = Double(coach.low - 30), hi = Double(coach.high + 30)
        return GeometryReader { geo in
            let w = geo.size.width
            let x: (Double) -> CGFloat = { CGFloat((min(max($0, lo), hi) - lo) / (hi - lo)) * w }
            ZStack(alignment: .leading) {
                Capsule().fill(V3.track).frame(height: 10)
                Capsule().fill(V3.green.opacity(0.35))
                    .frame(width: x(Double(coach.high)) - x(Double(coach.low)), height: 10)
                    .offset(x: x(Double(coach.low)))
                if let hr {
                    Circle().fill(color).frame(width: 22, height: 22)
                        .offset(x: x(Double(hr)) - 11)
                        .animation(.easeOut(duration: 0.8), value: hr)
                }
            }
            .frame(height: 22)
        }
        .frame(height: 22)
    }

    private func stat(_ title: String, _ value: String, _ extra: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(V3Font.text(12, .semibold)).foregroundStyle(V3.t2)
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                Text(value).font(V3Font.num(20)).foregroundStyle(V3.t1)
                if let extra { Text(extra).font(V3Font.text(12, .semibold)).foregroundStyle(V3.t2) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // one bead per 5 minutes in the band, twelve for the hour
    private func beads(filled: Int) -> some View {
        HStack(spacing: 6) {
            ForEach(0..<12, id: \.self) { i in
                Circle()
                    .fill(i < filled ? V3.green : V3.track)
                    .frame(width: 12, height: 12)
            }
            Spacer(minLength: 0)
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Button { coach.shift(-5) } label: {
                Image(systemName: "minus").frame(width: 40, height: 34)
            }
            Button { coach.shift(5) } label: {
                Image(systemName: "plus").frame(width: 40, height: 34)
            }
            Spacer(minLength: 0)
            Toggle("Strap nudge", isOn: $coach.buzz)
                .font(V3Font.text(14, .semibold))
                .foregroundStyle(V3.t2)
                .fixedSize()
                .tint(V3.green)
        }
        .buttonStyle(.bordered)
        .tint(V3.t2)
    }
}
