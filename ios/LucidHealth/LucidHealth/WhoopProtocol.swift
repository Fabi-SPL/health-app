import Foundation

// MARK: - Whoop BLE UUIDs
enum WhoopUUID {
    static let service       = "61080001-8D6D-82B8-614A-1C8CB0F8DCC6"
    static let cmdToStrap    = "61080002-8D6D-82B8-614A-1C8CB0F8DCC6"
    static let cmdFromStrap  = "61080003-8D6D-82B8-614A-1C8CB0F8DCC6"
    static let events        = "61080004-8D6D-82B8-614A-1C8CB0F8DCC6"
    static let data          = "61080005-8D6D-82B8-614A-1C8CB0F8DCC6"
    /// Firmware fault/crash log stream (currently unsubscribed prior to v66).
    static let memfault      = "61080007-8D6D-82B8-614A-1C8CB0F8DCC6"
}

// MARK: - Packet Types
enum PacketType: UInt8 {
    case command           = 35
    case commandResponse   = 36
    case realtimeData      = 40
    case realtimeRawData   = 43   // Raw optical (PPG) frames — type-43
    case historicalData    = 47
    case event             = 48
    case metadata          = 49
    case consoleLogs       = 50   // Firmware debug/console output
    case imuRealtime       = 51   // Live IMU (accel + gyro @ 52 Hz)
    case imuHistorical     = 52   // Historical IMU buffer
}

// MARK: - Commands
enum WhoopCommand: UInt8 {
    case toggleRealtimeHR         = 3
    case reportVersionInfo        = 7    // Returns firmware version string
    case setClock                 = 10   // SET_CLOCK (separate from GET at 11)
    case getClock                 = 11
    case abortHistoricalTransmits = 20   // stop an in-progress offload WITHOUT trimming (RE doc, safe)
    case sendHistoricalData       = 22
    case historyAck               = 23
    case eraseHistory             = 25   // 0x19 ERASE_HISTORY — wipes the strap's internal flash buffer (DESTRUCTIVE)
    case getBatteryLevel          = 26
    case getDataRange             = 34   // read-only: the strap's history read/write pointers, capacity, oldest/newest unix
    case getHelloHarvard          = 35
    case startRawData             = 81   // Activate raw optical (PPG) stream → type-43
    case stopRawData              = 82
    case runHapticsPattern        = 79
    case getAllHapticsPattern     = 80
    case getBodyLocationAndStatus = 84   // Strap orientation + status
    case toggleIMUHistorical      = 105
    case toggleIMU                = 106  // Live IMU — enable → type-51 @ 52 Hz
    case enableOpticalData        = 107
    case toggleOpticalMode        = 108
    case stopHaptics              = 122
    case selectWrist              = 123  // 0=left / 1=right
    case getExtendedBatteryInfo   = 98   // Voltage + cycles + SoH from MAX77818
}

// MARK: - Event Types
enum WhoopEvent: UInt8 {
    case battery            = 3
    case chargingOn         = 7
    case chargingOff        = 8
    case wristOn            = 9
    case wristOff           = 10
    case doubleTap          = 14
    case temperatureLevel   = 17
    case strapCondition     = 29   // Boot-time strap condition report
    case realtimeHROn       = 33
    case realtimeHROff      = 34
    case afeReset           = 36   // Optical analog front-end reset
    case ch1Saturation      = 40   // LED photodiode channel 1 saturated
    case ch2Saturation      = 41
    case accelSaturation    = 42   // IMU range exceeded
    case rawDataOn          = 46   // Confirms CMD 81 accepted
    case rawDataOff         = 47
    case hapticsFired       = 60   // Strap confirms haptic pattern fired
    case extendedBattery    = 63   // Richer battery telemetry
    case hapticsTerminated  = 100  // Strap confirms haptic sequence ended
}

enum StrapHapticReason: String, CaseIterable {
    case smartAlarm        = "smart_alarm"
    case napWake           = "nap_wake"
    case partnerTouch      = "partner_touch"
    case imAwake           = "im_awake"
    case doubleTap         = "double_tap"
    case preAlarmMicroPing = "pre_alarm_micro_ping"
    case workoutCoach      = "workout_coach"
    case lowBattery        = "low_battery"
    case strainLimit       = "strain_limit"
    case reconnect         = "reconnect"
    case debugTest         = "debug_test"
    case tapConfirm        = "tap_confirm"
    case presetTest        = "preset_test"
    case heartTest         = "heart_test"

    var isHeart: Bool { self == .partnerTouch || self == .heartTest }
}

/// When the strap serves history and when live pulse runs. The strap does one or the other, so the pulse
/// goes first and history takes turns behind it.
enum HistoryTurn {
    /// Night staging and the smart alarm read the backfill, so there the gap still downloads right at the connect.
    static func downloadsFirst(sleeping: Bool, appActive: Bool, outsideAlarmWindow: Bool) -> Bool {
        if !outsideAlarmWindow { return true }
        return sleeping && !appActive
    }

    /// Live pulse between two chunks: asleep the staging needs the longer stretch.
    static func liveSeconds(sleeping: Bool) -> TimeInterval { sleeping ? 300 : 12 }

    /// The commands sent after a stream start (firmware, battery, raw capture off) run for 3.4 s. One of them
    /// landing after the history request leaves the strap silent.
    static func waitBeforeStop(sinceLiveStart: TimeInterval) -> TimeInterval { max(0, 5 - sinceLiveStart) }

    /// 58,406 batches in 30 days: 99.9 % came within 8.3 s of the one before, the first one within 23.3 s.
    static func stallSeconds(batches: Int) -> TimeInterval { batches > 0 ? 20 : 40 }

    /// A stalled download that already moved the strap's read pointer has a rest worth asking for again.
    static func keepsBacklogAfterStall(batches: Int) -> Bool { batches > 1 }
}

/// The strap stores one 93-byte record every second: pulse, beats, motion, skin contact, temperature and light
/// sensors. The app kept pulse and beats for minutes without live data; the ack then erased the rest for good.
enum StrapRecordFile {
    static let recordSize = 93
    static let recordsPerRequest = 3000
    /// About a week of seconds.
    static let maxBytes = 60_000_000

    static func isRecord(version: UInt8, count: Int) -> Bool { version == 24 && count == recordSize }

    /// False when the file is full. A record cut in half by an app kill is removed first, so all later ones stay readable.
    static func append(_ chunk: Data, to url: URL, cap: Int = StrapRecordFile.maxBytes) throws -> Bool {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
        guard size + chunk.count <= cap else { return false }
        guard size > 0 else {
            try chunk.write(to: url, options: .atomic)
            return true
        }
        let h = try FileHandle(forWritingTo: url)
        defer { try? h.close() }
        try h.truncate(atOffset: UInt64(size - size % recordSize))
        try h.seekToEnd()
        try h.write(contentsOf: chunk)
        return true
    }

    static func requests(_ file: Data) -> [Data] {
        let whole = Data(file.prefix(file.count - file.count % recordSize))
        let step = recordSize * recordsPerRequest
        return stride(from: 0, to: whole.count, by: step).map { whole.subdata(in: $0..<min($0 + step, whole.count)) }
    }
}

enum StrapHapticGate {
    static func decide(
        reason: StrapHapticReason,
        allowNapWake: Bool = true,
        allowPartnerTouch: Bool = false,
        allowTapConfirm: Bool = false,
        allowPresetTest: Bool = false,
        allowHeartTest: Bool = false
    ) -> Bool {
        switch reason {
        case .smartAlarm: return true
        case .napWake:    return allowNapWake
        case .partnerTouch: return allowPartnerTouch
        case .tapConfirm: return allowTapConfirm
        case .presetTest: return allowPresetTest
        case .heartTest:  return allowHeartTest
        default:          return false
        }
    }

    /// Without a loop count the strap runs 15 loops. The wake alarm and the nap wake live off that, so they always
    /// get the one-byte command, whatever a caller passes. The short buzzes must name their loops.
    static func packet(reason: StrapHapticReason, patternId: UInt8, loops: UInt8?) -> Data? {
        switch reason {
        case .tapConfirm, .partnerTouch, .presetTest, .heartTest:
            guard let loops, loops > 0 else { return nil }
            return WhoopProtocol.loopHapticsPacket(patternId: patternId, loops: loops)
        default:
            return WhoopProtocol.runHapticsPacket(patternId: patternId)
        }
    }
}

enum PartnerTouchKind: String, CaseIterable, Equatable {
    case long   = "long"
    case double = "double"
    case beat   = "beat"

    /// One loop of pattern 0 takes about 0.76 s (688 full 15-loop runs on this strap, 11.1 to 12.1 s).
    static let loopSlotSec: Double = 0.8
    static let maxLateSec: TimeInterval = 1.5

    /// The strap counts the loops itself, so no stop command has to arrive in time: a stop sent on a timer came late
    /// whenever the phone slept, and every kind ran 11 s.
    var bursts: [(start: Double, loops: UInt8)] {
        switch self {
        case .long:   return [(0.0, 2)]
        case .double: return [(0.0, 1), (1.3, 1)]
        case .beat:   return [(0.0, 2), (2.1, 2)]
        }
    }

    /// A second half that comes late reads as a second heart, so it is dropped.
    static func stillFits(plannedAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(plannedAt) <= maxLateSec
    }

}

/// How she pressed her heart, as buzzes the strap can play. One loop of pattern 0 runs 0.76 s and can't be made
/// shorter, so a hold becomes a row of loops, and quick taps move apart until each one can be felt.
struct HeartRhythm: Equatable {
    struct Burst: Equatable {
        let start: Double
        let loops: UInt8
    }

    static let loopSec: Double = 0.756
    static let gapSec: Double = 0.5
    static let maxPresses = 6
    static let maxLoops = 7

    let bursts: [Burst]
    private let slotSec: Double

    /// An older version of her app sends only the kind.
    init(kind: PartnerTouchKind) {
        bursts = kind.bursts.map { Burst(start: $0.start, loops: $0.loops) }
        slotSec = PartnerTouchKind.loopSlotSec
    }

    /// [start, length] of every press in milliseconds. nil when the list makes no sense, then the kind plays.
    /// loopMs: the server may correct the length of one loop once the strap has shown it, without a new build.
    init?(presses: Any?, loopMs: Any? = nil) {
        let known = (loopMs as? NSNumber).map { $0.doubleValue / 1000 }.flatMap { (0.3...1.0).contains($0) ? $0 : nil }
        let loop: Double = known ?? Self.loopSec
        let slot: Double = max(PartnerTouchKind.loopSlotSec, loop + 0.04)
        guard let list = presses as? [[NSNumber]], (1...Self.maxPresses).contains(list.count),
              list.allSatisfy({ $0.count == 2 }) else { return nil }
        let zero = list[0][0].doubleValue
        var out: [Burst] = []
        var free: Double = 0
        for press in list {
            let at: Double = (press[0].doubleValue - zero) / 1000
            let sec: Double = press[1].doubleValue / 1000
            guard at >= 0, at <= 10, sec > 0, sec <= 10 else { return nil }
            let loops = min(Self.maxLoops, max(1, Int((sec / loop).rounded())))
            let start = max(at, free)
            out.append(Burst(start: start, loops: UInt8(loops)))
            free = start + Double(loops) * slot + Self.gapSec
        }
        bursts = out
        slotSec = slot
    }

    /// The motor may run until here. A tap of his in this time is his answer.
    var quietSec: TimeInterval {
        guard let last = bursts.last else { return 2 }
        return last.start + Double(last.loops) * slotSec + 0.75
    }

    var label: String { bursts.map { String($0.loops) }.joined(separator: "+") }

    /// The buzz is stopped by hand only when the strap ignored the loop count.
    static func netSec(loops: UInt8) -> TimeInterval { max(3, Double(loops) * 1.1 + 1.4) }
}

/// Plays the buzzes of one heart in turn. The next one waits until the strap says the last one ran out: a buzz that
/// starts while the motor still turns never happened on this strap, so nobody knows what it would do.
struct HeartPlayer {
    struct Next: Equatable {
        let at: Date
        let loops: UInt8
        let quietUntil: Date
    }

    static let longestSec: TimeInterval = 20

    let rhythm: HeartRhythm
    let reason: StrapHapticReason
    let began: Date
    private(set) var played = 1

    init(rhythm: HeartRhythm, reason: StrapHapticReason, began: Date) {
        self.rhythm = rhythm
        self.reason = reason
        self.began = began
    }

    var isOver: Bool { played >= rhythm.bursts.count }

    /// A buzz has ended. nil: nothing follows, because that was the last one or because his tap or a stop ended it.
    mutating func ended(stopped: Bool, now: Date) -> Next? {
        guard !stopped, !isOver else { return nil }
        let burst = rhythm.bursts[played]
        let planned = began.addingTimeInterval(burst.start)
        let at = max(planned, now.addingTimeInterval(HeartRhythm.gapSec))
        guard at.timeIntervalSince(began) <= Self.longestSec else { return nil }
        played += 1
        return Next(at: at, loops: burst.loops, quietUntil: began.addingTimeInterval(at.timeIntervalSince(planned) + rhythm.quietSec))
    }
}

/// What he can feel from the card. Nothing is sent to anyone.
enum HeartTest: String, CaseIterable {
    case tap, hold, three

    var presses: [[Int]] {
        switch self {
        case .tap:   return [[0, 90]]
        case .hold:  return [[0, 3000]]
        case .three: return [[0, 90], [320, 90], [650, 90]]
        }
    }
}

enum PartnerTouchBlockReason: String, Equatable {
    case allowed               = "allowed"
    case notStreaming          = "not_streaming"
    case strapOffWrist         = "strap_off_wrist"
    case missingOrStalePulse   = "missing_or_stale_pulse"
    case historySyncing        = "history_syncing"
    case alarmRinging          = "alarm_ringing"
    case napActive             = "nap_active"
    case workoutActive         = "workout_active"
    case missingServerDecision = "missing_server_decision"
    case staleServerDecision   = "stale_server_decision"
    case duplicateTouch        = "duplicate_touch"
}

enum PartnerTouchGate {
    static let maxPulseAgeSec: TimeInterval = 15.0
    static let maxDecisionAgeSec: TimeInterval = 5.0

    static func evaluateLocalPreconditions(
        isStreaming: Bool,
        hasWritableStrap: Bool,
        isWorn: Bool,
        heartRate: Int,
        lastPulseAt: Date?,
        isDownloadingHistory: Bool,
        isAlarmRinging: Bool,
        isNapActive: Bool,
        isWorkoutActive: Bool,
        now: Date = Date()
    ) -> PartnerTouchBlockReason {
        guard isStreaming, hasWritableStrap else { return .notStreaming }
        guard isWorn else { return .strapOffWrist }
        guard heartRate >= 30, heartRate <= 220,
              let pulseAt = lastPulseAt,
              now.timeIntervalSince(pulseAt) >= -1.0,
              now.timeIntervalSince(pulseAt) <= maxPulseAgeSec else {
            return .missingOrStalePulse
        }
        if isDownloadingHistory { return .historySyncing }
        if isAlarmRinging { return .alarmRinging }
        if isNapActive { return .napActive }
        if isWorkoutActive { return .workoutActive }
        return .allowed
    }

    static func evaluateDelivery(
        touchId: String?,
        requestedAt: Date?,
        alreadyDeliveredIds: Set<String>,
        isStreaming: Bool,
        hasWritableStrap: Bool,
        isWorn: Bool,
        heartRate: Int,
        lastPulseAt: Date?,
        isDownloadingHistory: Bool,
        isAlarmRinging: Bool,
        isNapActive: Bool,
        isWorkoutActive: Bool,
        now: Date = Date()
    ) -> PartnerTouchBlockReason {
        let local = evaluateLocalPreconditions(
            isStreaming: isStreaming,
            hasWritableStrap: hasWritableStrap,
            isWorn: isWorn,
            heartRate: heartRate,
            lastPulseAt: lastPulseAt,
            isDownloadingHistory: isDownloadingHistory,
            isAlarmRinging: isAlarmRinging,
            isNapActive: isNapActive,
            isWorkoutActive: isWorkoutActive,
            now: now
        )
        if local != .allowed { return local }
        guard let id = touchId, !id.isEmpty, let decisionAt = requestedAt else {
            return .missingServerDecision
        }
        let decisionAge = now.timeIntervalSince(decisionAt)
        guard decisionAge >= -1.0, decisionAge <= maxDecisionAgeSec else {
            return .staleServerDecision
        }
        if alreadyDeliveredIds.contains(id) {
            return .duplicateTouch
        }
        return .allowed
    }
}

/// Asleep, awake or not known, read from the live pulse on the phone. Same rule as partner_app.sleep_now on the server:
/// the strap only sends beats while the wrist is still, and the live sleep label is wrong in a third of his sleep.
struct WristSleepRead: Codable, Equatable {
    enum State: String { case asleep, awake, unknown }

    struct Minute: Codable, Equatable {
        let m: Int
        var n = 0
        var sum = 0
        var squares = 0
        var beats = 0

        var spread: Double {
            guard n > 0 else { return 0 }
            let mean = Double(sum) / Double(n)
            return max(0, Double(squares) / Double(n) - mean * mean).squareRoot()
        }
        var beatShare: Double { n > 0 ? Double(beats) / Double(n) : 0 }
        var still: Bool { n > 0 && beatShare >= 0.65 && spread <= 3.6 }
        var moving: Bool { spread > 0 && beatShare < 0.4 }
        var seen: Bool { n >= 20 }
    }

    static let keepMinutes = 70
    private(set) var minutes: [Minute] = []

    /// True when a new minute began: the moment to save.
    @discardableResult
    mutating func add(hr: Int, hasBeats: Bool, at now: Date) -> Bool {
        guard hr >= 30, hr <= 220 else { return false }
        let m = Int(now.timeIntervalSince1970 / 60)
        if let last = minutes.last, last.m > m { minutes.removeAll { $0.m >= m } }
        let isNew = minutes.last?.m != m
        if isNew {
            minutes.append(Minute(m: m))
            minutes.removeAll { $0.m <= m - Self.keepMinutes }
        }
        let i = minutes.count - 1
        minutes[i].n += 1
        minutes[i].sum += hr
        minutes[i].squares += hr * hr
        minutes[i].beats += hasBeats ? 1 : 0
        return isNew
    }

    func state(at now: Date, timeZone: TimeZone = .current) -> State {
        let m = Int(now.timeIntervalSince1970 / 60)
        var ago: [Int: Minute] = [:]
        for x in minutes where x.m < m && x.m >= m - Self.keepMinutes { ago[m - 1 - x.m] = x }
        func count(_ range: Range<Int>, _ test: (Minute) -> Bool) -> Int {
            range.reduce(0) { $0 + (ago[$1].map(test) == true ? 1 : 0) }
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let hour = cal.component(.hour, from: now)
        let night = hour >= 21 || hour < 12
        let still10 = count(0..<10) { $0.still }
        let seen30 = count(0..<30) { $0.seen }
        if night {
            let quietest = (0..<20).map { j in count(j..<(j + 10)) { $0.still } }.max() ?? 0
            if count(0..<10, { $0.moving }) < 8 && quietest >= 6 { return .asleep }
        } else if count(0..<30, { $0.still }) >= 25 {
            return .asleep
        }
        if count(0..<10, { $0.seen }) < 8 { return .unknown }
        if !night && seen30 < 25 && still10 >= 8 { return .unknown }
        return .awake
    }
}

/// One short buzz right after a double tap: the tap was registered and saved. Nothing about who saw it.
enum TapTick {
    static let presets: ClosedRange<UInt8> = 0...6
    /// Until he picks one himself. One loop of preset 0 is 0.76 s, one of preset 1 is 8.4 s, one of preset 2 is 1.03 s, 3 to 6 never ran.
    /// When the strap plays his pick too long, preset 0 takes over.
    static let firstPreset: UInt8 = 0
    static let safePreset: UInt8 = 0
    static let loops: UInt8 = 1
    static let minGapSec: TimeInterval = 3
    /// His own third tap lands here. Her hearts wait this long too.
    static let afterEndSec: TimeInterval = 1.5
    /// Counted from the send, in case the strap's end event never comes.
    static let quietSec: TimeInterval = 2.6
    /// The strap took more loops than asked for. The longest a tap is ever ignored.
    static let quietIfLongSec: TimeInterval = 5
    static let tooLongSec: Double = 2.5
    /// One end event can be wrong. Two long ones in a row are the strap.
    static let longInARow = 2
    /// The strap hands old taps over again after a dropout. Those never buzz.
    static let maxTapAgeSec: TimeInterval = 8

    /// nil means buzz now.
    static func heldReason(
        preset: UInt8?,
        tapAge: TimeInterval,
        gate: PartnerTouchBlockReason,
        sleep: WristSleepRead.State,
        sinceLastTick: TimeInterval?
    ) -> String? {
        guard let preset, presets.contains(preset) else { return "off" }
        guard abs(tapAge) <= maxTapAgeSec else { return "late_tap" }
        guard gate == .allowed else { return gate.rawValue }
        if sleep == .asleep { return "asleep" }
        if let since = sinceLastTick, since >= 0, since < minGapSec { return "too_soon" }
        return nil
    }
}

/// Counts long buzzes after a double tap. A normal one or another preset starts over.
struct LongTickRun {
    private var preset: UInt8?
    private(set) var count = 0

    /// true when the preset has to go.
    mutating func ended(preset: UInt8, seconds: Double) -> Bool {
        guard seconds > TapTick.tooLongSec else { reset(); return false }
        count = self.preset == preset ? count + 1 : 1
        self.preset = preset
        guard count >= TapTick.longInARow else { return false }
        reset()
        return true
    }

    private mutating func reset() {
        preset = nil
        count = 0
    }
}

/// The strap answers every buzz with its pattern, its loop count and its own start and end time.
struct LoopBuzzWatch {
    struct Length: Equatable {
        let reason: StrapHapticReason
        let patternId: UInt8
        let loops: UInt8
        let seconds: Double
        let stopped: Bool
    }

    private struct Sent { let id: Int; let reason: StrapHapticReason; let patternId: UInt8; let loops: UInt8; let at: Date }
    private var sent: Sent?
    private var lastId = 0
    private var firedAt: Double?
    /// Start of the last buzz, strap time. Outlives the buzz.
    private(set) var lastStartAt: Double?

    static let maxClockGapSec: Double = 10

    static func parse(_ data: Data) -> (at: Double, tail: [UInt8])? {
        let b = [UInt8](data)
        guard b.count >= 11, let at = strapTime(data) else { return nil }
        return (at, Array(b[9...]))
    }

    /// When it happened, on the strap's own clock. Every strap event starts with it.
    static func strapTime(_ data: Data) -> Double? {
        let b = [UInt8](data)
        guard b.count >= 7 else { return nil }
        let unix = UInt32(b[1]) | UInt32(b[2]) << 8 | UInt32(b[3]) << 16 | UInt32(b[4]) << 24
        let part = UInt16(b[5]) | UInt16(b[6]) << 8
        return Double(unix) + Double(part) / 32768
    }

    /// The strap repeats old events after a dropout, so a row carries the time of the buzz. nil when the strap clock is off.
    static func rowTime(_ data: Data, now: Date) -> Date? {
        guard let at = strapTime(data) else { return nil }
        let age = now.timeIntervalSince1970 - at
        return age > -60 && age < 7 * 86400 ? Date(timeIntervalSince1970: at) : nil
    }

    /// What the haptic_fired row says about one of our short buzzes. nil for an alarm buzz and for a repeated old event.
    func rowData(_ data: Data, tapAt: Double?) -> [String: Any]? {
        guard let sent, let e = Self.parse(data), e.tail.count >= 2, e.tail[0] == sent.patternId,
              abs(e.at - sent.at.timeIntervalSince1970) <= Self.maxClockGapSec else { return nil }
        let tick = sent.reason == .tapConfirm
        var d: [String: Any] = ["reason": tick ? "tap_tick" : sent.reason.rawValue, "preset": Int(sent.patternId),
                                "loops_asked": Int(sent.loops), "loops": Int(e.tail[1])]
        if tick, let tapAt, e.at >= tapAt { d["ms_after_tap"] = Int(((e.at - tapAt) * 1000).rounded()) }
        return d
    }

    @discardableResult
    mutating func noteSent(reason: StrapHapticReason, patternId: UInt8, loops: UInt8, at: Date) -> Int {
        lastId += 1
        sent = Sent(id: lastId, reason: reason, patternId: patternId, loops: loops, at: at)
        firedAt = nil
        return lastId
    }

    mutating func reset() { sent = nil; firedAt = nil }

    func waitsForEnd(of id: Int) -> Bool { sent?.id == id }

    /// The loop count the strap took, when it is more than asked for.
    mutating func fired(_ data: Data) -> (reason: StrapHapticReason, loops: UInt8)? {
        guard let sent, let e = Self.parse(data), e.tail.count >= 2, e.tail[0] == sent.patternId,
              abs(e.at - sent.at.timeIntervalSince1970) <= Self.maxClockGapSec else { return nil }
        firedAt = e.at
        lastStartAt = e.at
        return e.tail[1] > sent.loops ? (sent.reason, e.tail[1]) : nil
    }

    mutating func ended(_ data: Data) -> Length? {
        guard let s = sent, let from = firedAt, let e = Self.parse(data), e.tail.count >= 2,
              e.at >= from, e.at - from < 60 else { return nil }
        reset()
        return Length(reason: s.reason, patternId: s.patternId, loops: s.loops, seconds: e.at - from, stopped: e.tail[1] != 0)
    }
}

enum DoubleTapAction: Equatable {
    case dropHistoryReplay
    case silenceRingingAlarm
    case dropIgnoredTap(reason: String)
    case emitRawOnly(strapUnix: UInt32)
}

enum DoubleTapRouter {
    static let postAlarmBounceSec: TimeInterval = 10.0

    static func route(
        isDownloadingHistory: Bool,
        isAlarmRinging: Bool,
        lastAlarmSilenceAt: Date? = nil,
        tickQuietUntil: Date? = nil,
        lastTapUnix: UInt32? = nil,
        rawData: Data,
        now: Date = Date()
    ) -> DoubleTapAction {
        // A download repeats taps from hours ago. One from this moment is real: it stops an alarm and it reaches her.
        if isDownloadingHistory && !isFresh(rawData, now: now) { return .dropHistoryReplay }
        if isAlarmRinging { return .silenceRingingAlarm }
        let strapUnix = WhoopProtocol.parseDoubleTapTimestamp(rawData, fallback: now)
        if strapUnix == lastTapUnix { return .dropIgnoredTap(reason: "same_tap") }
        if let silencedAt = lastAlarmSilenceAt,
           now.timeIntervalSince(silencedAt) >= 0,
           now.timeIntervalSince(silencedAt) < postAlarmBounceSec {
            return .dropIgnoredTap(reason: "post_alarm_bounce")
        }
        // Only the tick holds taps back. A tap while her heart still buzzes is his answer, and the strap ends the buzz itself.
        if let quietUntil = tickQuietUntil, now < quietUntil {
            return .dropIgnoredTap(reason: "tick_motor_active")
        }
        return .emitRawOnly(strapUnix: strapUnix)
    }

    /// Strict: without a readable strap time a tap is never called fresh.
    static func isFresh(_ rawData: Data, now: Date) -> Bool {
        guard let at = LoopBuzzWatch.strapTime(rawData) else { return false }
        return abs(now.timeIntervalSince1970 - at) <= TapTick.maxTapAgeSec
    }
}

struct PendingDoubleTap: Codable, Equatable {
    let userId: String
    let strapUnix: UInt32
    let hr: Int
    let isWorn: Bool
    let rawHex: String
    let capturedAtUnix: TimeInterval
    var attempts: Int
}

enum DoubleTapSendDisposition: Equatable {
    case delivered
    case reauthAndRetry
    case retryLater
    case dropPermanentFailure
}

enum DoubleTapDiskLoadResult: Equatable {
    case empty
    case loaded(DoubleTapOutbox, pruned: Int)
    case quarantinedCorrupt
    case deferredLocked
}

struct DoubleTapOutbox: Codable, Equatable {
    static let maxAgeSec: TimeInterval = 3600
    static let maxFutureSkewSec: TimeInterval = 120
    static let maxPending: Int = 64
    static let maxDeliveredHistory: Int = 64
    static let maxFileBytes: Int = 256 * 1024
    static let maxRawBytes: Int = 128

    private(set) var pending: [PendingDoubleTap] = []
    private(set) var deliveredStrapUnix: [UInt32] = []

    static func retryDelaySeconds(attempt: Int) -> Double {
        min(120.0, 5.0 * pow(2.0, Double(min(max(attempt - 1, 0), 5))))
    }

    static func loadFromDisk(
        url: URL,
        corruptURL: URL,
        activeUserId: String?,
        now: Date = Date()
    ) -> DoubleTapDiskLoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return .empty }

        if let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue,
           size > maxFileBytes {
            quarantineFile(at: url, to: corruptURL)
            return .quarantinedCorrupt
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let err as NSError {
            if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                return .deferredLocked
            }
            quarantineFile(at: url, to: corruptURL)
            return .quarantinedCorrupt
        }

        if data.isEmpty {
            try? fm.removeItem(at: url)
            return .empty
        }

        guard var decoded = try? JSONDecoder().decode(DoubleTapOutbox.self, from: data) else {
            quarantineFile(at: url, to: corruptURL)
            return .quarantinedCorrupt
        }
        let pruned = decoded.sanitizeAndPrune(now: now, activeUserId: activeUserId)
        return .loaded(decoded, pruned: pruned)
    }

    private static func quarantineFile(at url: URL, to corruptURL: URL) {
        let fm = FileManager.default
        try? fm.removeItem(at: corruptURL)
        if (try? fm.moveItem(at: url, to: corruptURL)) == nil {
            try? fm.removeItem(at: url)
        }
    }

    static func isExpired(_ item: PendingDoubleTap, now: Date) -> Bool {
        let nowUnix = now.timeIntervalSince1970
        let strapAge = nowUnix - Double(item.strapUnix)
        return strapAge > maxAgeSec
            || strapAge < -maxFutureSkewSec
            || (nowUnix - item.capturedAtUnix) > maxAgeSec
    }

    static func classifyHTTPStatus(_ statusCode: Int) -> DoubleTapSendDisposition {
        if (200..<300).contains(statusCode) || statusCode == 409 { return .delivered }
        if statusCode == 401 || statusCode == 403 { return .reauthAndRetry }
        if statusCode == 0 || statusCode == 408 || statusCode == 429 || statusCode >= 500 { return .retryLater }
        return .dropPermanentFailure
    }

    @discardableResult
    mutating func pruneExpired(now: Date = Date(), activeUserId: String? = nil) -> Int {
        let before = pending.count
        pending.removeAll { item in
            if Self.isExpired(item, now: now) { return true }
            if let uid = activeUserId, !uid.isEmpty, !item.userId.isEmpty, item.userId != uid { return true }
            return false
        }
        pending.sort {
            if $0.strapUnix != $1.strapUnix { return $0.strapUnix < $1.strapUnix }
            return $0.capturedAtUnix < $1.capturedAtUnix
        }
        return before - pending.count
    }

    @discardableResult
    mutating func sanitizeAndPrune(now: Date = Date(), activeUserId: String? = nil) -> Int {
        var mutations = pruneExpired(now: now, activeUserId: activeUserId)
        let maxHexChars = Self.maxRawBytes * 2
        for idx in pending.indices where pending[idx].rawHex.count > maxHexChars {
            let p = pending[idx]
            pending[idx] = PendingDoubleTap(
                userId: p.userId,
                strapUnix: p.strapUnix,
                hr: p.hr,
                isWorn: p.isWorn,
                rawHex: String(p.rawHex.prefix(maxHexChars)),
                capturedAtUnix: p.capturedAtUnix,
                attempts: p.attempts
            )
            mutations += 1
        }
        if pending.count > Self.maxPending {
            let drop = pending.count - Self.maxPending
            pending.removeFirst(drop)
            mutations += drop
        }
        if deliveredStrapUnix.count > Self.maxDeliveredHistory {
            let drop = deliveredStrapUnix.count - Self.maxDeliveredHistory
            deliveredStrapUnix.removeFirst(drop)
            mutations += drop
        }
        return mutations
    }

    @discardableResult
    mutating func enqueue(
        userId: String = "",
        strapUnix: UInt32,
        hr: Int,
        isWorn: Bool,
        rawBytes: Data?,
        now: Date = Date()
    ) -> Bool {
        pruneExpired(now: now, activeUserId: userId.isEmpty ? nil : userId)
        let cappedBytes = (rawBytes ?? Data()).prefix(Self.maxRawBytes)
        let hex = cappedBytes.map { String(format: "%02x", $0) }.joined()
        let candidate = PendingDoubleTap(
            userId: userId,
            strapUnix: strapUnix,
            hr: hr,
            isWorn: isWorn,
            rawHex: hex,
            capturedAtUnix: now.timeIntervalSince1970,
            attempts: 0
        )
        guard !Self.isExpired(candidate, now: now) else { return false }
        guard !deliveredStrapUnix.contains(strapUnix),
              !pending.contains(where: { $0.strapUnix == strapUnix }) else {
            return false
        }
        pending.append(candidate)
        pending.sort {
            if $0.strapUnix != $1.strapUnix { return $0.strapUnix < $1.strapUnix }
            return $0.capturedAtUnix < $1.capturedAtUnix
        }
        if pending.count > Self.maxPending {
            pending.removeFirst(pending.count - Self.maxPending)
        }
        return true
    }

    mutating func peekOldest(now: Date = Date(), activeUserId: String? = nil) -> PendingDoubleTap? {
        pruneExpired(now: now, activeUserId: activeUserId)
        return pending.first
    }

    @discardableResult
    mutating func recordAttemptStarted(strapUnix: UInt32) -> PendingDoubleTap? {
        guard let idx = pending.firstIndex(where: { $0.strapUnix == strapUnix }) else { return nil }
        pending[idx].attempts += 1
        return pending[idx]
    }

    mutating func markDelivered(strapUnix: UInt32, now: Date = Date()) {
        pending.removeAll { $0.strapUnix == strapUnix }
        if !deliveredStrapUnix.contains(strapUnix) {
            deliveredStrapUnix.append(strapUnix)
            if deliveredStrapUnix.count > Self.maxDeliveredHistory {
                deliveredStrapUnix.removeFirst(deliveredStrapUnix.count - Self.maxDeliveredHistory)
            }
        }
        pruneExpired(now: now)
    }

    mutating func dropEntry(strapUnix: UInt32) {
        pending.removeAll { $0.strapUnix == strapUnix }
    }

    mutating func clearAll() {
        pending.removeAll()
        deliveredStrapUnix.removeAll()
    }

    mutating func mergeFromDisk(_ disk: DoubleTapOutbox, now: Date = Date(), activeUserId: String? = nil) {
        for u in disk.deliveredStrapUnix where !deliveredStrapUnix.contains(u) {
            deliveredStrapUnix.append(u)
        }
        pending.removeAll { deliveredStrapUnix.contains($0.strapUnix) }
        for item in disk.pending {
            guard !Self.isExpired(item, now: now),
                  !deliveredStrapUnix.contains(item.strapUnix),
                  !pending.contains(where: { $0.strapUnix == item.strapUnix }) else { continue }
            pending.append(item)
        }
        _ = sanitizeAndPrune(now: now, activeUserId: activeUserId)
    }
}

enum ImAwakeSuppressionGate {
    static let suppressionWindowSec: TimeInterval = 6 * 3600

    static func shouldSuppressSmartWake(now: Date, lastImAwakeAt: Date?, lastSmartWakeArmedAt: Date?) -> Bool {
        guard let tapAt = lastImAwakeAt else { return false }
        if let armedAt = lastSmartWakeArmedAt, armedAt > tapAt { return false }
        let elapsed = now.timeIntervalSince(tapAt)
        return elapsed >= 0 && elapsed < suppressionWindowSec
    }
}

// MARK: - Temperature Parsing

extension WhoopProtocol {
    /// Parse skin temperature from Event 17 payload
    /// Sensor: MAX6631MTT — 12-bit signed register, +/-1°C accuracy
    ///
    /// MAX6631 register format (2 bytes, big-endian, transmitted little-endian over BLE):
    ///   Byte 1 (MSB) = integer part of Celsius
    ///   Byte 0 (LSB) = fractional part (bit 7 = 0.5°C, bit 6 = 0.25°C, etc.)
    ///   Decode: Int16(LE) / 256.0 = Celsius
    ///   Example: 33°C → register 0x2100 → LE bytes [00, 21] → 8448 / 256.0 = 33.0°C
    ///
    /// Tries two byte offsets: some firmware variants prepend a 1-byte status field.
    static func parseTemperature(_ data: Data) -> Double? {
        guard data.count >= 2 else { return nil }

        // Try at byte offset 0 (no status prefix) and offset 1 (1-byte status prefix)
        for offset in [0, 1] {
            guard data.count >= offset + 2 else { continue }
            let raw = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
            let rawSigned = Int16(bitPattern: raw)

            // Primary: MAX6631MTT correct decode — int16 LE / 256.0
            let tempC = Double(rawSigned) / 256.0
            if tempC >= 25.0 && tempC <= 42.0 { return tempC }

            // Fallback A: fixed-point × 100 (some wearable sensors)
            let tempC2 = Double(rawSigned) / 100.0
            if tempC2 >= 25.0 && tempC2 <= 42.0 { return tempC2 }

            // Fallback B: × 10
            let tempC3 = Double(rawSigned) / 10.0
            if tempC3 >= 25.0 && tempC3 <= 42.0 { return tempC3 }
        }

        return nil  // All strategies failed — raw bytes are logged separately for analysis
    }
}

// MARK: - Parsed Packet
struct WhoopPacket {
    let type: UInt8
    let seq: UInt8
    let cmd: UInt8
    let data: Data
}

// MARK: - HR Reading
struct HRReading: Codable {
    let timestamp: UInt32
    let heartRate: UInt8
    let rrIntervals: [UInt16]  // in milliseconds
    var distributedDate: Date?  // Set by gap sync for sub-second timestamp precision
}

// MARK: - Protocol Implementation
struct WhoopProtocol {

    // CRC8 lookup table — exact copy from whoomp. MUST use this, not bitwise.
    static let crc8Table: [UInt8] = [
        0x00, 0x07, 0x0E, 0x09, 0x1C, 0x1B, 0x12, 0x15, 0x38, 0x3F, 0x36, 0x31, 0x24, 0x23, 0x2A, 0x2D,
        0x70, 0x77, 0x7E, 0x79, 0x6C, 0x6B, 0x62, 0x65, 0x48, 0x4F, 0x46, 0x41, 0x54, 0x53, 0x5A, 0x5D,
        0xE0, 0xE7, 0xEE, 0xE9, 0xFC, 0xFB, 0xF2, 0xF5, 0xD8, 0xDF, 0xD6, 0xD1, 0xC4, 0xC3, 0xCA, 0xCD,
        0x90, 0x97, 0x9E, 0x99, 0x8C, 0x8B, 0x82, 0x85, 0xA8, 0xAF, 0xA6, 0xA1, 0xB4, 0xB3, 0xBA, 0xBD,
        0xC7, 0xC0, 0xC9, 0xCE, 0xDB, 0xDC, 0xD5, 0xD2, 0xFF, 0xF8, 0xF1, 0xF6, 0xE3, 0xE4, 0xED, 0xEA,
        0xB7, 0xB0, 0xB9, 0xBE, 0xAB, 0xAC, 0xA5, 0xA2, 0x8F, 0x88, 0x81, 0x86, 0x93, 0x94, 0x9D, 0x9A,
        0x27, 0x20, 0x29, 0x2E, 0x3B, 0x3C, 0x35, 0x32, 0x1F, 0x18, 0x11, 0x16, 0x03, 0x04, 0x0D, 0x0A,
        0x57, 0x50, 0x59, 0x5E, 0x4B, 0x4C, 0x45, 0x42, 0x6F, 0x68, 0x61, 0x66, 0x73, 0x74, 0x7D, 0x7A,
        0x89, 0x8E, 0x87, 0x80, 0x95, 0x92, 0x9B, 0x9C, 0xB1, 0xB6, 0xBF, 0xB8, 0xAD, 0xAA, 0xA3, 0xA4,
        0xF9, 0xFE, 0xF7, 0xF0, 0xE5, 0xE2, 0xEB, 0xEC, 0xC1, 0xC6, 0xCF, 0xC8, 0xDD, 0xDA, 0xD3, 0xD4,
        0x69, 0x6E, 0x67, 0x60, 0x75, 0x72, 0x7B, 0x7C, 0x51, 0x56, 0x5F, 0x58, 0x4D, 0x4A, 0x43, 0x44,
        0x19, 0x1E, 0x17, 0x10, 0x05, 0x02, 0x0B, 0x0C, 0x21, 0x26, 0x2F, 0x28, 0x3D, 0x3A, 0x33, 0x34,
        0x4E, 0x49, 0x40, 0x47, 0x52, 0x55, 0x5C, 0x5B, 0x76, 0x71, 0x78, 0x7F, 0x6A, 0x6D, 0x64, 0x63,
        0x3E, 0x39, 0x30, 0x37, 0x22, 0x25, 0x2C, 0x2B, 0x06, 0x01, 0x08, 0x0F, 0x1A, 0x1D, 0x14, 0x13,
        0xAE, 0xA9, 0xA0, 0xA7, 0xB2, 0xB5, 0xBC, 0xBB, 0x96, 0x91, 0x98, 0x9F, 0x8A, 0x8D, 0x84, 0x83,
        0xDE, 0xD9, 0xD0, 0xD7, 0xC2, 0xC5, 0xCC, 0xCB, 0xE6, 0xE1, 0xE8, 0xEF, 0xFA, 0xFD, 0xF4, 0xF3
    ]

    /// CRC8 using the whoomp lookup table
    static func crc8(_ data: Data) -> UInt8 {
        var crc: UInt8 = 0
        for byte in data {
            crc = crc8Table[Int(crc ^ byte)]
        }
        return crc
    }

    /// CRC32 (standard zlib, available via Darwin) — returns as UInt32
    static func crc32(_ data: Data) -> UInt32 {
        // Swift's standard library on Apple platforms includes zlib via Darwin
        var crc: UInt32 = 0
        crc = data.withUnsafeBytes { ptr -> UInt32 in
            let bytes = ptr.bindMemory(to: UInt8.self)
            var result: UInt32 = 0xFFFFFFFF
            for i in 0..<data.count {
                let index = Int((result ^ UInt32(bytes[i])) & 0xFF)
                result = Self.crc32Table[index] ^ (result >> 8)
            }
            return result ^ 0xFFFFFFFF
        }
        return crc
    }

    // Standard CRC32 lookup table (same as zlib)
    private static let crc32Table: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        for i in 0..<256 {
            var crc = UInt32(i)
            for _ in 0..<8 {
                if crc & 1 != 0 {
                    crc = 0xEDB88320 ^ (crc >> 1)
                } else {
                    crc = crc >> 1
                }
            }
            table[i] = crc
        }
        return table
    }()

    /// Build a framed Whoop BLE packet
    ///
    /// Payload: [type(1), seq=10(1), cmd(1)] + data
    /// Frame: SOF(0xAA) + length(2 LE) + crc8(1) + payload + crc32(4 LE)
    /// Length = payload.count + 4 (for the CRC32 trailer)
    static func buildPacket(type: PacketType, cmd: WhoopCommand, data: Data = Data()) -> Data {
        // Build payload: [type, seq=10, cmd] + data
        var payload = Data([type.rawValue, 10, cmd.rawValue])
        payload.append(data)

        // Length = payload + 4 bytes for CRC32 trailer
        let length = UInt16(payload.count + 4)
        var lengthBytes = Data(count: 2)
        lengthBytes[0] = UInt8(length & 0xFF)
        lengthBytes[1] = UInt8(length >> 8)

        // CRC8 over the length bytes only
        let crc8Val = crc8(lengthBytes)

        // CRC32 over payload, stored as little-endian
        let crc32Val = crc32(payload)
        var crc32Bytes = Data(count: 4)
        crc32Bytes[0] = UInt8(crc32Val & 0xFF)
        crc32Bytes[1] = UInt8((crc32Val >> 8) & 0xFF)
        crc32Bytes[2] = UInt8((crc32Val >> 16) & 0xFF)
        crc32Bytes[3] = UInt8((crc32Val >> 24) & 0xFF)

        // Assemble: SOF + length + crc8 + payload + crc32
        var packet = Data([0xAA])
        packet.append(lengthBytes)
        packet.append(crc8Val)
        packet.append(payload)
        packet.append(crc32Bytes)

        return packet
    }

    /// Parse a framed Whoop BLE packet
    static func parsePacket(_ raw: Data) -> WhoopPacket? {
        guard raw.count >= 7, raw[0] == 0xAA else { return nil }

        let length = UInt16(raw[1]) | (UInt16(raw[2]) << 8)
        let payloadEnd = 4 + Int(length) - 4  // subtract CRC32 from length

        guard payloadEnd >= 7, raw.count >= payloadEnd else { return nil }

        let payload = raw[4..<payloadEnd]
        guard payload.count >= 3 else { return nil }

        return WhoopPacket(
            type: payload[payload.startIndex],
            seq: payload[payload.startIndex + 1],
            cmd: payload[payload.startIndex + 2],
            data: payload.count > 3 ? Data(payload[(payload.startIndex + 3)...]) : Data()
        )
    }

    /// Parse realtime HR data (type=40 on DATA characteristic)
    ///
    /// Reconstruct: [cmd] + data[0:7] → unpack as <LHBB (unix, subsec, heart, rrnum)
    /// RR intervals follow at data[7:] as uint16 LE pairs
    static func parseHRData(cmd: UInt8, data: Data) -> HRReading? {
        guard data.count >= 7 else { return nil }

        // Reconstruct 8-byte header: cmd byte + first 7 data bytes
        var recon = Data([cmd])
        recon.append(data[data.startIndex..<(data.startIndex + 7)])

        // Unpack: uint32 LE (unix), uint16 LE (subsec), uint8 (heart), uint8 (rrnum)
        let unix = UInt32(recon[0]) | (UInt32(recon[1]) << 8) | (UInt32(recon[2]) << 16) | (UInt32(recon[3]) << 24)
        // subsec at [4:6] — not needed for storage
        let heart = recon[6]
        let rrnum = recon[7]

        // Extract RR intervals
        var rrIntervals: [UInt16] = []
        if rrnum > 0 {
            let maxRR = min(Int(rrnum), 4)
            for i in 0..<maxRR {
                let offset = data.startIndex + 7 + i * 2
                guard offset + 1 < data.endIndex else { break }
                let rr = UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
                if rr > 0 {
                    rrIntervals.append(rr)
                }
            }
        }

        return HRReading(
            timestamp: unix,
            heartRate: heart,
            rrIntervals: rrIntervals
        )
    }

    /// Parse battery response: data[2:4] as uint16 LE / 10.0
    static func parseBattery(_ data: Data) -> Double? {
        guard data.count >= 4 else { return nil }
        let raw = UInt16(data[data.startIndex + 2]) | (UInt16(data[data.startIndex + 3]) << 8)
        return Double(raw) / 10.0
    }

    /// Parse clock response: data[2:6] as uint32 LE unix timestamp
    static func parseClock(_ data: Data) -> Date? {
        guard data.count >= 6 else { return nil }
        let offset = data.startIndex + 2
        let unix = UInt32(data[offset]) | (UInt32(data[offset+1]) << 8) | (UInt32(data[offset+2]) << 16) | (UInt32(data[offset+3]) << 24)
        return Date(timeIntervalSince1970: TimeInterval(unix))
    }

    /// Build command packets for common operations
    static func batteryPacket() -> Data {
        buildPacket(type: .command, cmd: .getBatteryLevel, data: Data([0x00]))
    }

    static func clockPacket() -> Data {
        buildPacket(type: .command, cmd: .getClock, data: Data([0x00]))
    }

    static func startHRPacket() -> Data {
        buildPacket(type: .command, cmd: .toggleRealtimeHR, data: Data([0x01]))
    }

    static func stopHRPacket() -> Data {
        buildPacket(type: .command, cmd: .toggleRealtimeHR, data: Data([0x00]))
    }

    static func helloHarvardPacket() -> Data {
        buildPacket(type: .command, cmd: .getHelloHarvard, data: Data([0x00]))
    }

    /// Set the strap's clock to the current real time
    /// SET_CLOCK (10). v118: this used to go out as GET_CLOCK (11), so the strap's clock was never set.
    /// Firmware 41.17.x latches only the 9-byte form [unix u32 LE][5 zero]; newer firmware only the
    /// 8-byte form [unix u32 LE][subsec u32 LE]. Send both with the same time (ryanbr/noop #120).
    static func setClockPackets(now: Date = Date()) -> [Data] {
        let t = UInt32(now.timeIntervalSince1970)
        let secs: [UInt8] = [UInt8(t & 0xFF), UInt8((t >> 8) & 0xFF), UInt8((t >> 16) & 0xFF), UInt8((t >> 24) & 0xFF)]
        return [
            buildPacket(type: .command, cmd: .setClock, data: Data(secs + [0, 0, 0, 0])),
            buildPacket(type: .command, cmd: .setClock, data: Data(secs + [0, 0, 0, 0, 0]))
        ]
    }

    // MARK: - Haptics

    /// List all available haptic patterns on the strap
    static func listHapticsPacket() -> Data {
        buildPacket(type: .command, cmd: .getAllHapticsPattern, data: Data([0x00]))
    }

    /// Run a specific haptic pattern by ID
    static func runHapticsPacket(patternId: UInt8) -> Data {
        buildPacket(type: .command, cmd: .runHapticsPattern, data: Data([patternId]))
    }

    /// The same command with its loop count: [pattern, loops, 0, 0, 0].
    static func loopHapticsPacket(patternId: UInt8, loops: UInt8) -> Data {
        buildPacket(type: .command, cmd: .runHapticsPattern, data: Data([patternId, loops, 0, 0, 0]))
    }

    /// Reply to CMD 80, e.g. 0a 01 07 00 20: two header bytes, then how many presets the strap has.
    static func parseHapticPresetCount(_ data: Data) -> Int? {
        let b = [UInt8](data)
        guard b.count >= 3, b[1] == 1, b[2] >= 1, b[2] <= 32 else { return nil }
        return Int(b[2])
    }

    /// Stop any currently playing haptic pattern
    static func stopHapticsPacket() -> Data {
        buildPacket(type: .command, cmd: .stopHaptics, data: Data([0x00]))
    }

    static func stopHapticsBurstPackets() -> [Data] {
        [stopHapticsPacket(), stopHapticsPacket(), stopHapticsPacket()]
    }

    static func parseDoubleTapTimestamp(_ data: Data, fallback: Date = Date()) -> UInt32 {
        if data.count >= 5 {
            let s = data.startIndex
            let unix = UInt32(data[s + 1]) | (UInt32(data[s + 2]) << 8) | (UInt32(data[s + 3]) << 16) | (UInt32(data[s + 4]) << 24)
            if unix >= 1_600_000_000 && unix <= 2_500_000_000 { return unix }
        }
        return UInt32(max(0, fallback.timeIntervalSince1970))
    }

    // MARK: - LED / Optical Experiments

    /// Toggle optical mode (may control LEDs for SpO2/visual feedback)
    static func toggleOpticalPacket(mode: UInt8) -> Data {
        buildPacket(type: .command, cmd: .toggleOpticalMode, data: Data([mode]))
    }

    /// Toggle IMU streaming (accelerometer + gyro).
    /// Hardware-verified (ryanbr/noop PR #1709, issue #2234): cmd 106 takes a
    /// TWO-byte payload [revision, option], not one byte. byte0=revision selector,
    /// byte1=on/off. Sending a single byte made the firmware read it as `revision`
    /// and reject with "unsupported revision:N" / "unsupported option:N" — which is
    /// exactly what our console logs showed for five months. Must be preceded by
    /// cmd 81 START_RAW_DATA with a u32 duration (see startRawDataPacket).
    static func toggleIMUPacket(enable: Bool) -> Data {
        buildPacket(type: .command, cmd: .toggleIMU, data: Data([0x01, enable ? 0x01 : 0x00]))
    }

    // MARK: - History Download Protocol

    /// Request the strap to send its stored history buffer
    static func requestHistoryPacket() -> Data {
        buildPacket(type: .command, cmd: .sendHistoricalData, data: Data([0x00]))
    }

    /// Erase the strap's internal history buffer (0x19 ERASE_HISTORY).
    /// Reference frame (bWanShiTong RE): aa1000..23..19 fe×8 00 ..crc32 — payload is
    /// 8 bytes of 0xFE padding + 1 zero byte. DESTRUCTIVE + irreversible. Only used to
    /// clear a stuck/dead backlog the strap keeps re-serving (off-wrist garbage that
    /// blocks the drain from ever reaching "now"). Live streaming is unaffected.
    static func eraseHistoryPacket() -> Data {
        buildPacket(type: .command, cmd: .eraseHistory,
                    data: Data([0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0xfe, 0x00]))
    }

    /// ABORT_HISTORICAL_TRANSMITS (CMD 20). Ends an offload WITHOUT trimming the
    /// strap's flash. The RE doc's read-only recipe is: capture, never ack, abort.
    /// This is what a zero-record batch gets instead of an ack.
    /// GET_DATA_RANGE (34). Read-only; the answer lands in whoop_events as unknown_cmd_response_34.
    static func getDataRangePacket() -> Data {
        buildPacket(type: .command, cmd: .getDataRange, data: Data([0x00]))
    }

    static func abortHistoricalTransmitsPacket() -> Data {
        buildPacket(type: .command, cmd: .abortHistoricalTransmits, data: Data([0x00]))
    }

    /// Acknowledge a history batch and request the next one
    /// - Parameter trim: The trim value from the META_HISTORY_END metadata ([10:14])
    /// - Parameter wrap: the word after it ([14:18]). v116: echoed as received, like the official app's
    ///   captured ACK and noop ("must be retained"); it was always sent as zero before.
    static func historyAckPacket(trim: UInt32, wrap: UInt32 = 0) -> Data {
        var ackData = Data([0x01])
        for v in [trim, wrap] {
            ackData.append(UInt8(v & 0xFF))
            ackData.append(UInt8((v >> 8) & 0xFF))
            ackData.append(UInt8((v >> 16) & 0xFF))
            ackData.append(UInt8((v >> 24) & 0xFF))
        }
        return buildPacket(type: .command, cmd: .historyAck, data: ackData)
    }

    /// Parse a historical data record (type 47)
    /// Returns HRReading with timestamp, HR, and up to 4 RR intervals
    ///
    /// Python ref: struct.unpack("<LHLB", pdata[4:15])
    /// Layout: [4 skip] [unix uint32=4B] [subsec uint16=2B] [unk uint32=4B] [hr uint8=1B]
    /// Then:   pdata[15] = rrnum, pdata[16:24] = rr1-4 as uint16 LE
    static func parseHistoricalRecord(data: Data) -> HRReading? {
        guard data.count >= 24 else { return nil }

        let s = data.startIndex
        // pdata[4:8] = unix timestamp (uint32 LE)
        let unix = UInt32(data[s+4]) | (UInt32(data[s+5]) << 8) |
                   (UInt32(data[s+6]) << 16) | (UInt32(data[s+7]) << 24)
        // pdata[8:10] = subsec (uint16 LE) — skip
        // pdata[10:14] = unk (uint32 LE) — skip (NOT uint16!)
        // pdata[14] = heart rate (uint8)
        let heart = data[s + 14]
        // pdata[15] = RR count
        let rrnum = data[s + 15]
        // pdata[16:24] = up to 4 RR intervals (uint16 LE each)
        var rrIntervals: [UInt16] = []
        if rrnum > 0 {
            let maxRR = min(Int(rrnum), 4)
            for i in 0..<maxRR {
                let rrOffset = s + 16 + i * 2
                guard rrOffset + 1 < data.endIndex else { break }
                let rr = UInt16(data[rrOffset]) | (UInt16(data[rrOffset + 1]) << 8)
                if rr > 0 { rrIntervals.append(rr) }
            }
        }

        return HRReading(timestamp: unix, heartRate: heart, rrIntervals: rrIntervals)
    }

    /// Parse history batch metadata (type 49, cmd 2 = META_HISTORY_END)
    /// Returns the trim value needed for acknowledgment
    static func parseHistoryMetadata(data: Data) -> UInt32? {
        // Python: unix, subsec, unk0, trim = struct.unpack("<LHHL", pkt.data[:12])
        guard data.count >= 12 else { return nil }
        let offset = data.startIndex + 8  // skip unix(4) + subsec(2) + unk(2)
        let trim = UInt32(data[offset]) | (UInt32(data[offset+1]) << 8) |
                   (UInt32(data[offset+2]) << 16) | (UInt32(data[offset+3]) << 24)
        return trim
    }

    // MARK: - Extended Command Builders (v66 — Whoop full signal capture)

    static func firmwareVersionPacket() -> Data {
        buildPacket(type: .command, cmd: .reportVersionInfo, data: Data([0x00]))
    }

    static func extendedBatteryPacket() -> Data {
        buildPacket(type: .command, cmd: .getExtendedBatteryInfo, data: Data([0x00]))
    }

    static func bodyLocationPacket() -> Data {
        buildPacket(type: .command, cmd: .getBodyLocationAndStatus, data: Data([0x00]))
    }

    static func selectWristPacket(right: Bool) -> Data {
        buildPacket(type: .command, cmd: .selectWrist, data: Data([right ? 0x01 : 0x00]))
    }

    /// START_RAW_DATA (CMD 81). v101: the payload is a u32 LE DURATION IN
    /// MILLISECONDS, not a mode selector. Two independent confirmations: the
    /// on-device wearable RE doc, and our own strap — the cmd-81 response
    /// `0a 00 01 <u32 LE>` echoes a live millisecond counter that advanced by
    /// exactly the wall-clock gap between our connects. The old [0x00]/[0x01]
    /// payloads therefore requested 0 ms and 1 ms of raw data: the strap ACKed,
    /// ran for that long, and went silent — which is why every
    /// stream_enable_checkpoint since v100 logged imu_samples_this_session: 0.
    /// v106 — the single-byte payload v100 used. The u32-duration reading above is
    /// what the RE doc says, but on THIS strap it is the one-byte form that has ever
    /// produced a RAW_DATA_ON event: exactly one in five months, 2026-09-16 12:39:11,
    /// inside the 93-minute window v100 was installed. Since v101 switched to the
    /// u32, the strap has never confirmed raw data on again. Both are sent now and
    /// the event says which one the firmware actually takes.
    static func startRawDataLegacyPacket() -> Data {
        buildPacket(type: .command, cmd: .startRawData, data: Data([0x01]))
    }

    static func startRawDataPacket(durationMs: UInt32) -> Data {
        var d = Data(count: 4)
        d[0] = UInt8(durationMs & 0xFF)
        d[1] = UInt8((durationMs >> 8) & 0xFF)
        d[2] = UInt8((durationMs >> 16) & 0xFF)
        d[3] = UInt8((durationMs >> 24) & 0xFF)
        return buildPacket(type: .command, cmd: .startRawData, data: d)
    }

    /// STOP_RAW_DATA with the payload the official app sends ([0x01], RE doc table row 82).
    static func stopRawDataPacket() -> Data {
        buildPacket(type: .command, cmd: .stopRawData, data: Data([0x01]))
    }

    static func stopRawOpticalPacket() -> Data {
        buildPacket(type: .command, cmd: .stopRawData, data: Data([0x00]))
    }

    // MARK: - IMU Parsing (type 51 realtime, type 52 historical)
    //
    // Verified layout from whoomp RawDataStreamResult (decompiled Whoop app):
    //   [unix uint32 LE][subsec uint16 LE][heart_rate int32 LE]
    //   [accel_x int16 LE][accel_y int16 LE][accel_z int16 LE]
    //   [gyro_x  int16 LE][gyro_y  int16 LE][gyro_z  int16 LE]
    //   ... more triplets (batched frames per packet)
    // Scale: ±4g → 8192 LSB/g for accel; ±250 dps → 131 LSB/dps for gyro.
    // Stride: 12 bytes (6× int16) per additional frame after the first.

    struct IMUFrame {
        let timestamp: UInt32   // seconds since epoch
        let heartRate: Int32    // carried in packet header (verified vs HR stream)
        let accelX: Int16
        let accelY: Int16
        let accelZ: Int16
        let gyroX: Int16
        let gyroY: Int16
        let gyroZ: Int16

        /// Accel magnitude in milli-g (assuming ±4g → 8192 LSB/g)
        var accelMagnitudeMg: Int {
            let ax = Double(accelX) / 8.192   // → mg
            let ay = Double(accelY) / 8.192
            let az = Double(accelZ) / 8.192
            return Int((ax * ax + ay * ay + az * az).squareRoot())
        }

        /// Normalized movement score 0..1 (1g = still, deviation = movement).
        var movementScore: Double {
            let deviation = abs(Double(accelMagnitudeMg) - 1000.0)
            return min(1.0, deviation / 2000.0)
        }
    }

    /// Parse one or more IMU frames from a type-51 realtime packet.
    /// Uses the verified whoomp layout. Header is 10 bytes (unix + subsec + int32 HR).
    static func parseIMUPacket(cmd: UInt8, data: Data) -> [IMUFrame] {
        var recon = Data([cmd])
        recon.append(data)
        guard recon.count >= 22 else { return [] }  // 10-byte header + at least 1 frame

        let unix = UInt32(recon[0]) | (UInt32(recon[1]) << 8) |
                   (UInt32(recon[2]) << 16) | (UInt32(recon[3]) << 24)
        if unix < 1_600_000_000 || unix > 2_500_000_000 { return [] }

        let hr = Int32(bitPattern:
            UInt32(recon[6])  | (UInt32(recon[7]) << 8) |
            (UInt32(recon[8]) << 16) | (UInt32(recon[9]) << 24)
        )

        var frames: [IMUFrame] = []
        let headerLen = 10
        let frameStride = 12

        var i = recon.startIndex + headerLen
        while i + frameStride <= recon.endIndex {
            let ax = Int16(bitPattern: UInt16(recon[i])   | (UInt16(recon[i+1]) << 8))
            let ay = Int16(bitPattern: UInt16(recon[i+2]) | (UInt16(recon[i+3]) << 8))
            let az = Int16(bitPattern: UInt16(recon[i+4]) | (UInt16(recon[i+5]) << 8))
            let gx = Int16(bitPattern: UInt16(recon[i+6]) | (UInt16(recon[i+7]) << 8))
            let gy = Int16(bitPattern: UInt16(recon[i+8]) | (UInt16(recon[i+9]) << 8))
            let gz = Int16(bitPattern: UInt16(recon[i+10]) | (UInt16(recon[i+11]) << 8))

            frames.append(IMUFrame(
                timestamp: unix,
                heartRate: hr,
                accelX: ax, accelY: ay, accelZ: az,
                gyroX: gx, gyroY: gy, gyroZ: gz
            ))
            i += frameStride
        }
        return frames
    }

    /// v101 — parse a type-43 cmd-41 raw IMU frame. This is how the IMU actually
    /// arrives on this firmware once CMD 81 opens a raw window: ~1917-byte frame,
    /// 100 samples per axis at ~100 Hz, s16 LE arrays at frame-absolute offsets
    /// 89/289/489 (accel x/y/z) and 692/892/1092 (gyro x/y/z), accel 4096 LSB/g.
    /// packet.data begins at frame offset 7, so the arrays sit at data offsets
    /// 82/282/482 and 685/885/1085. Timestamps: the batch spans ~1 s; the 1 Hz
    /// decimation in BLEManager collapses it anyway, so all samples share now().
    static func parseIMUArrayFrame(data: Data) -> [IMUFrame] {
        let accelOff = [82, 282, 482]
        let gyroOff = [685, 885, 1085]
        let n = 100
        guard data.count >= gyroOff[2] + n * 2 else { return [] }
        let base = data.startIndex
        func s16(_ off: Int, _ i: Int) -> Int16 {
            let j = base + off + i * 2
            return Int16(bitPattern: UInt16(data[j]) | (UInt16(data[j + 1]) << 8))
        }
        let now = UInt32(Date().timeIntervalSince1970)
        var out: [IMUFrame] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            out.append(IMUFrame(
                timestamp: now,
                heartRate: 0,
                accelX: s16(accelOff[0], i), accelY: s16(accelOff[1], i), accelZ: s16(accelOff[2], i),
                gyroX: s16(gyroOff[0], i), gyroY: s16(gyroOff[1], i), gyroZ: s16(gyroOff[2], i)
            ))
        }
        return out
    }

    // MARK: - MAX77818 ModelGauge m5 Decoder (verified register map)
    //
    // CMD 98 GET_EXTENDED_BATTERY_INFO returns a dump of the fuel-gauge registers.
    // Register offsets / scales (Maxim MAX77818 datasheet):
    //   0x06 RepSOC   — uint16, 1/256 % per LSB
    //   0x07 Age      — uint16, 1/256 % per LSB (State of Health, full-cap ratio)
    //   0x09 VCell    — uint16, 78.125 µV per LSB
    //   0x17 Cycles   — uint16, 1% per LSB (older rev = 0.16%, but reading as uint16 is consistent)
    // Whoop's response packet is not fully documented — empirically, the register
    // block starts at a small offset (often 2-4 bytes after the command byte).
    // We scan the first ~16 bytes looking for plausible values at the known offsets.
    struct ExtendedBattery {
        let voltageMv: Int?
        let socPct: Double?           // state of charge
        let stateOfHealthPct: Int?
        let cycleCount: Int?
        let currentMa: Double?
    }
    static func parseExtendedBattery(_ data: Data) -> ExtendedBattery {
        func u16(_ offset: Int) -> Int? {
            let start = data.startIndex + offset
            guard start + 1 < data.endIndex else { return nil }
            return Int(data[start]) | (Int(data[start + 1]) << 8)
        }
        func s16(_ offset: Int) -> Int? {
            guard let raw = u16(offset) else { return nil }
            return Int(Int16(bitPattern: UInt16(raw)))
        }

        // Harvard firmware struct: CMD 98 starts at offset 3 (after 0a 01 01), Event 63 at offset 10 (after timestamp + 1c 00 01).
        let candidateBases: [Int] = {
            if data.count >= 29 && data[data.startIndex] == 0x0A && data[data.startIndex + 1] == 0x01 { return [3, 10] }
            if data.count >= 36 && data[data.startIndex + 7] == 0x1C { return [10, 3] }
            return [3, 10]
        }()

        for base in candidateBases {
            guard let mv = u16(base + 4), mv >= 2800 && mv <= 4500,
                  let remRaw = u16(base + 10),
                  let fullRaw = u16(base + 12), fullRaw >= 500 && fullRaw <= 1500 else { continue }
            let remMah = Double(remRaw) / 10.0
            let fullMah = Double(fullRaw) / 10.0
            let computedSoc = min(100.0, max(0.0, (remMah / fullMah) * 100.0))
            let soh = min(100, max(1, Int((fullMah / 100.0 * 100.0).rounded())))
            let curRaw = s16(base) ?? 0
            let curMa = abs(curRaw) > 1500 ? Double(curRaw) / 100.0 : Double(curRaw) / 10.0
            return ExtendedBattery(
                voltageMv: mv,
                socPct: (computedSoc * 10).rounded() / 10,
                stateOfHealthPct: soh,
                cycleCount: nil,
                currentMa: (curMa * 10).rounded() / 10
            )
        }

        for base in [0, 2, 4] {
            guard let vRaw = u16(base + 0x09 * 2) else { continue }
            let mv = Int(Double(vRaw) * 78.125 / 1000.0)
            guard mv > 2500 && mv < 5000 else { continue }
            let socRaw = u16(base + 0x06 * 2) ?? 0
            let socPct = Double(socRaw) / 256.0
            let ageRaw = u16(base + 0x07 * 2) ?? 0
            let soh = Int(Double(ageRaw) / 256.0)
            let cyclesRaw = u16(base + 0x17 * 2) ?? 0
            return ExtendedBattery(
                voltageMv: mv,
                socPct: socPct > 0 && socPct <= 100 ? socPct : nil,
                stateOfHealthPct: soh > 0 && soh <= 100 ? soh : nil,
                cycleCount: cyclesRaw >= 0 && cyclesRaw < 10000 ? cyclesRaw : nil,
                currentMa: nil
            )
        }
        return ExtendedBattery(voltageMv: nil, socPct: nil, stateOfHealthPct: nil, cycleCount: nil, currentMa: nil)
    }

    // MARK: - PPG / Raw Optical Decoder (type-43 packets)
    //
    // MAX86171 FIFO format (Maxim datasheet §8.8.1):
    //   Each sample = 3 bytes.
    //     byte0 bits [7:5] = sample tag high bits
    //     byte0 bits [4:0] = ADC value bits [18:14]
    //     byte1            = ADC value bits [13:6]
    //     byte2 bits [7:2] = ADC value bits [5:0]
    //     byte2 bits [1:0] = sample tag low bits
    //   Effectively: [5-bit tag][19-bit signed ADC] packed across 3 bytes big-endian.
    // Whoop wraps a batch of these samples with a timestamp header similar to the IMU layout.

    enum PPGChannel: Int {
        case green1 = 1, green2 = 2, green3 = 3
        case red = 4, infrared = 5
        case unknown = 0
    }

    struct PPGSample {
        let timestamp: UInt32
        let channel: PPGChannel
        let adc: Int32            // 19-bit signed, promoted to int32
    }

    /// Parse a type-43 raw optical packet into per-channel samples.
    /// Header format mirrors IMU: uint32 unix + uint16 subsec + optional bytes.
    /// Body = repeated 3-byte MAX86171 FIFO words.
    static func parsePPGPacket(cmd: UInt8, data: Data) -> [PPGSample] {
        var recon = Data([cmd])
        recon.append(data)
        guard recon.count >= 9 else { return [] }   // 6-byte header + at least one 3-byte word

        let unix = UInt32(recon[0]) | (UInt32(recon[1]) << 8) |
                   (UInt32(recon[2]) << 16) | (UInt32(recon[3]) << 24)
        if unix < 1_600_000_000 || unix > 2_500_000_000 { return [] }

        // Try two header lengths: 6 (timestamp+subsec) and 10 (with int32 extra field).
        for headerLen in [6, 10] {
            var out: [PPGSample] = []
            var i = recon.startIndex + headerLen
            while i + 3 <= recon.endIndex {
                let b0 = UInt32(recon[i])
                let b1 = UInt32(recon[i + 1])
                let b2 = UInt32(recon[i + 2])

                // Tag: 5 high bits of byte0 concatenated with 2 low bits of byte2? Some
                // MAX86171 revs split the tag across bits. Whoop's actual split is not
                // fully published — use bits [23:19] of the 24-bit word as the channel tag,
                // which matches the datasheet in "sample-tag-only" mode.
                let word = (b0 << 16) | (b1 << 8) | b2
                let tag = Int((word >> 19) & 0x1F)

                // ADC: bits [18:0] sign-extended from 19-bit.
                var adc = Int32(word & 0x7FFFF)
                if adc & 0x40000 != 0 { adc -= 0x80000 }

                let channel: PPGChannel = {
                    switch tag {
                    case 1, 2, 3: return .green1    // grouped green channels
                    case 4: return .red
                    case 5: return .infrared
                    default: return .unknown
                    }
                }()

                out.append(PPGSample(timestamp: unix, channel: channel, adc: adc))
                i += 3
            }
            if !out.isEmpty { return out }
        }
        return []
    }

    // MARK: - Empirical Probe Builders
    //
    // These send commands whose responses we want to capture raw for later analysis.
    // Responses land in whoop_events as raw_bytes so we can mine them later.

    /// Build a command packet for an arbitrary CMD byte NOT defined in WhoopCommand.
    /// Needed for probes (CMD 124/125/132/139) since we don't want to pollute the enum
    /// with experimental commands.
    static func buildRawCommandPacket(cmd: UInt8, data: Data = Data([0x00])) -> Data {
        var payload = Data([PacketType.command.rawValue, 10, cmd])
        payload.append(data)
        let length = UInt16(payload.count + 4)
        var lengthBytes = Data(count: 2)
        lengthBytes[0] = UInt8(length & 0xFF)
        lengthBytes[1] = UInt8(length >> 8)
        let crc8Val = crc8(lengthBytes)
        let crc32Val = crc32(payload)
        var crc32Bytes = Data(count: 4)
        crc32Bytes[0] = UInt8(crc32Val & 0xFF)
        crc32Bytes[1] = UInt8((crc32Val >> 8) & 0xFF)
        crc32Bytes[2] = UInt8((crc32Val >> 16) & 0xFF)
        crc32Bytes[3] = UInt8((crc32Val >> 24) & 0xFF)
        var packet = Data([0xAA])
        packet.append(lengthBytes)
        packet.append(crc8Val)
        packet.append(payload)
        packet.append(crc32Bytes)
        return packet
    }

    /// CMD 132 — GET_RESEARCH_PACKET.
    static func getResearchPacket() -> Data {
        buildRawCommandPacket(cmd: 132)
    }

    /// CMD 124 — TOGGLE_LABRADOR_DATA_GENERATION.
    static func labradorDataGenPacket(enable: Bool) -> Data {
        buildRawCommandPacket(cmd: 124, data: Data([enable ? 0x01 : 0x00]))
    }

    /// CMD 125 — TOGGLE_LABRADOR_RAW_SAVE.
    static func labradorRawSavePacket(enable: Bool) -> Data {
        buildRawCommandPacket(cmd: 125, data: Data([enable ? 0x01 : 0x00]))
    }

    /// CMD 139 — TOGGLE_LABRADOR_FILTERED.
    static func labradorFilteredPacket(enable: Bool) -> Data {
        buildRawCommandPacket(cmd: 139, data: Data([enable ? 0x01 : 0x00]))
    }

    /// CMD 107 — ENABLE_OPTICAL_DATA.
    /// Community RE (bWanShiTong, 2026) hypothesises this is the required
    /// precursor that tells the MAX86171 AFE to start pushing optical frames
    /// into the BLE pipeline. Expected to be sent BEFORE CMD 81 (START_RAW_DATA).
    static func enableOpticalDataPacket(enable: Bool = true) -> Data {
        // v101 — two-byte [revision, on/off] like CMD 106; single-byte payloads
        // are read as a bare revision selector and rejected.
        buildRawCommandPacket(cmd: 107, data: Data([0x01, enable ? 0x01 : 0x00]))
    }

    /// CMD 108 — TOGGLE_OPTICAL_MODE.
    /// Switches the optical front-end between modes (likely HR vs raw-PPG).
    static func toggleOpticalModePacket(enable: Bool = true) -> Data {
        buildRawCommandPacket(cmd: 108, data: Data([0x01, enable ? 0x01 : 0x00]))
    }

    // MARK: - Realtime Temperature (decode_1c subtype 0x31)
    //
    // Skin temperature streams continuously on packet type 49 (0x31) — what our
    // enum previously called "metadata". bWanShiTong's misc.py exposes the layout:
    //   data[0..3]  = unix timestamp (LE)
    //   data[4..9]  = temperature raw int48 LE; divide by 100,000 = °C
    // Source: bWanShiTong/reverse-engineering-whoop misc.py → decode_1c.
    //
    // Accept range clamped to [20°C, 45°C] — everything outside is treated as
    // a non-temperature type-49 packet (e.g., actual metadata during history sync).
    static func parseRealtimeTemperature(data: Data) -> Double? {
        guard data.count >= 10 else { return nil }
        var rawInt: UInt64 = 0
        for i in 0..<6 {
            rawInt |= UInt64(data[4 + i]) << (8 * i)
        }
        let tempC = Double(rawInt) / 100_000.0
        return (tempC >= 20.0 && tempC <= 45.0) ? tempC : nil
    }

    // MARK: - Type-47 "decode_5c" Full Sensor Packet (v70)
    //
    // Observed on Fabi's strap in v1.1.41 firmware: packet type 47 (HISTORICAL_DATA
    // per our enum), length 93 bytes, arriving in bursts after BLE reconnect.
    //
    // Byte-variance analysis across 50 samples revealed 25+ bytes with range 195-255
    // in the [26..85] region — dynamic signal data, not padding.
    //
    // Layout (empirical, from 5 samples):
    //   [0..1]   = packet sequence / type indicator (varies)
    //   [2..3]   = "0003" constant — subtype marker
    //   [4..7]   = unix timestamp seconds LE
    //   [8..11]  = unix timestamp sub-second LE
    //   [12]     = 0x4A constant flag
    //   [13]     = 0x01 constant flag
    //   [14..15] = incrementing counter (u16 LE)
    //   [16..25] = 10 bytes of zero padding
    //   [26..85] = 60 bytes of IEEE-754 float data (15 × 4-byte LE floats)
    //   [86..92] = 7 bytes trailing (alignment / next-chunk marker)
    //
    // The 15 floats likely represent: accelerometer XYZ, gyroscope XYZ, PPG channels
    // (green1/2/3 + red + IR normalised), optional skin temp / derived signals.
    // Ordering TBD — correlate with motion vs stillness to identify XYZ axes.
    struct Type47Decoded {
        let seq: UInt16
        let timestamp: UInt32
        let timestampFrac: UInt32
        let counter: UInt16
        let floats: [Float]     // 15 values from bytes [26..85]
        let trailingHex: String
    }

    static func parseType47Packet(_ data: Data) -> Type47Decoded? {
        guard data.count >= 93 else { return nil }
        let seq = UInt16(data[0]) | (UInt16(data[1]) << 8)
        let ts = UInt32(data[4]) | (UInt32(data[5]) << 8) | (UInt32(data[6]) << 16) | (UInt32(data[7]) << 24)
        let tsFrac = UInt32(data[8]) | (UInt32(data[9]) << 8) | (UInt32(data[10]) << 16) | (UInt32(data[11]) << 24)
        let counter = UInt16(data[14]) | (UInt16(data[15]) << 8)

        var floats: [Float] = []
        floats.reserveCapacity(15)
        for i in 0..<15 {
            let offset = 26 + i * 4
            let raw = UInt32(data[offset])
                   | (UInt32(data[offset+1]) << 8)
                   | (UInt32(data[offset+2]) << 16)
                   | (UInt32(data[offset+3]) << 24)
            floats.append(Float(bitPattern: raw))
        }

        let trailing = data[86..<93].map { String(format: "%02x", $0) }.joined()
        return Type47Decoded(
            seq: seq,
            timestamp: ts,
            timestampFrac: tsFrac,
            counter: counter,
            floats: floats,
            trailingHex: trailing
        )
    }

    // MARK: - Payload-variant probe builders (v69)
    //
    // CMD 131 (SET_RESEARCH_PACKET) returned status 0 with our [0x00] payload.
    // Different payload bytes may unlock different research modes.
    static func setResearchPacket(_ value: UInt8) -> Data {
        buildRawCommandPacket(cmd: 131, data: Data([value]))
    }

    // CMD 107 (ENABLE_OPTICAL_DATA) returned `0a 01 01 00 00` with our [0x01].
    // Try other modes — the trailing 0x01 in the response might be "currently enabled"
    // meaning we need a different payload to actually start the raw stream.
    static func enableOpticalDataRaw(_ value: UInt8) -> Data {
        buildRawCommandPacket(cmd: 107, data: Data([value]))
    }

    // CMD 41 (SET_TIA_GAIN) returned status 0 with our [0x00] payload.
    // Gain values 0-7 or 0-15 depending on MAX86171 register config. Try a sweep.
    static func setTiaGain(_ value: UInt8) -> Data {
        buildRawCommandPacket(cmd: 41, data: Data([value]))
    }

    // CMD 39 (SET_LED_DRIVE) — configure PPG LED current. Values 0-255.
    static func setLedDrive(_ value: UInt8) -> Data {
        buildRawCommandPacket(cmd: 39, data: Data([value]))
    }

    // MARK: - Firmware Version (dual-MCU decode)
    //
    // CMD 7 response is 3 status bytes + 16 × uint32-LE:
    //   fields[0..3] = Harvard (MAX32652 MCU) version — our "user-visible" firmware
    //   fields[4..7] = Boylston (nRF52840 BLE chip) version
    //   fields[8..15] = build metadata (unknown)
    // Source: jogolden/whoomp packet.js → parseVersionData.
    static func decodeFirmwareVersion(from data: Data) -> (harvard: String, boylston: String, meta: [UInt32])? {
        // Skip first 3 bytes of header/status, then read 16 × u32 LE.
        guard data.count >= 3 + 16 * 4 else { return nil }
        var fields: [UInt32] = []
        var i = 3
        while i + 4 <= data.endIndex && fields.count < 16 {
            let v = UInt32(data[i]) | (UInt32(data[i+1]) << 8) | (UInt32(data[i+2]) << 16) | (UInt32(data[i+3]) << 24)
            fields.append(v)
            i += 4
        }
        guard fields.count >= 8 else { return nil }
        let harvard = "\(fields[0]).\(fields[1]).\(fields[2]).\(fields[3])"
        let boylston = "\(fields[4]).\(fields[5]).\(fields[6]).\(fields[7])"
        let meta = Array(fields.dropFirst(8))
        return (harvard, boylston, meta)
    }
}
