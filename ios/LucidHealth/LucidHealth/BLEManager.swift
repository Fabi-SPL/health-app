import Foundation
import CoreBluetooth
import AVFoundation
import Combine
import UserNotifications
import ActivityKit
import WidgetKit
import UIKit
import MetricKit
import MachO

extension Notification.Name {
    static let whoopDoubleTapReceived = Notification.Name("whoopDoubleTapReceived")
    /// The strap's backlog has landed on the server.
    static let strapHistoryCaughtUp = Notification.Name("strapHistoryCaughtUp")
}

enum ConnectionState: String {
    case disconnected = "Disconnected"
    case scanning     = "Scanning..."
    case connecting   = "Connecting..."
    case connected    = "Connected"
    case syncing      = "Syncing history..."
    case streaming    = "Streaming"
}

class BLEManager: NSObject, ObservableObject {

    // MARK: - Published State
    @Published var connectionState: ConnectionState = .disconnected
    @UIGated var heartRate: Int = 0

    // Tonight's smart-alarm plan (Module 7 sync). Drives the alcohol UI + card.
    @Published var tonightPlanMode: String = "normal"
    @Published var tonightPlanNote: String = ""
    @Published var tonightWindowStart: Int = 0
    @Published var tonightWindowEnd: Int = 0

    // v154 Smart Wake — server-driven adaptive wake. When armed, the SERVER is
    // the primary wake trigger (it owns the hard sleep-need floor + never-in-deep
    // rule); the local light-sleep detector defers to it. Persisted so the flag
    // + logic survive an app relaunch during the night.
    static let smartWakeArmedKey = "lucid_smart_wake_armed"
    @Published var smartWakeArmed: Bool = UserDefaults.standard.bool(forKey: BLEManager.smartWakeArmedKey)
    @Published var smartWakePlan: SmartWakePlan?
    @Published var smartWakeStatus: SmartWakeStatus?

    static let napArmedKey = "lucid_nap_armed"
    @Published var napArmed: Bool = UserDefaults.standard.bool(forKey: BLEManager.napArmedKey)
    @Published var activeNap: SupabaseClient.NapStatus?
    @Published var strapVoltageMv: Int?
    @Published var strapStateOfHealthPct: Int?
    private var isNapAlarmRinging: Bool = false
    private var lastNapPollAt: Date = .distantPast
    static let deliveredPartnerTouchIdsKey = "lucid_delivered_partner_touch_ids"
    private let partnerTouchLock = NSLock()
    private var lastPartnerTouchPollAt: Date = .distantPast
    private var partnerTouchPollInFlight: Bool = false
    private var lastLivePulseAt: Date? = nil
    private var lastLivePulseBpm: Int = 0
    private var partnerMotorQuietUntil: Date = .distantPast
    private var partnerTouchWorkItems: [DispatchWorkItem] = []

    // The short buzz after a double tap. The choice lives in UserDefaults, the published values are for the card.
    static let tapTickPresetKey = "lucid_tap_tick_preset"      // 0 to 6, -1 = off
    static let tapTickTooLongKey = "lucid_tap_tick_too_long"   // build in which the strap ran far longer than one loop
    static let wristSleepKey = "lucid_wrist_sleep_minutes"
    static let appBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
    @Published var tapTickPreset: Int = BLEManager.activeTapTickPreset.map { Int($0) } ?? -1
    @Published var tapTickNote: String = ""
    @Published var tapPresetLengths: [Int: String] = [:]
    private var presetBeforeTest: Int = 0
    private var loopBuzzWatch = LoopBuzzWatch()                // under partnerTouchLock
    private var heartPlayer: HeartPlayer?                      // under partnerTouchLock
    private var tickQuietUntil: Date = .distantPast            // bleQueue
    private var lastTapTickAt: Date?                           // bleQueue
    private var longTickRun = LongTickRun()                    // bleQueue
    private var lastTapUnix: UInt32?                           // bleQueue
    private var tickTapAt: Double?                             // bleQueue, strap time of the tap the last tick belongs to
    private lazy var wristSleep: WristSleepRead = {            // bleQueue
        guard let d = UserDefaults.standard.data(forKey: Self.wristSleepKey),
              let saved = try? JSONDecoder().decode(WristSleepRead.self, from: d) else { return WristSleepRead() }
        return saved
    }()
    private lazy var deliveredPartnerTouchOrder: [String] = {
        UserDefaults.standard.stringArray(forKey: Self.deliveredPartnerTouchIdsKey) ?? []
    }()
    private var lastRoutineConsolePushAt: Date = .distantPast

    @UIGated var battery: Double = 0
    @UIGated var deviceClock: Date?
    @UIGated var isWorn: Bool = false
    @UIGated var isCharging: Bool = false
    @UIGated var readingsToday: Int = 0
    @UIGated var lastSync: Date?
    @UIGated var historySyncProgress: String = ""
    @UIGated var historySyncCount: Int = 0
    @UIGated var skinTemperature: Double = 0
    private var skinTempHistory: [(temp: Double, time: Date)] = []

    /// Diagnostic surface for the skin-temp pipeline. Exposed via SettingsView's
    /// SkinTempDiagnosticsCard so Fabi can see what's arriving without log
    /// access. If `lastTempEventAt` is nil 5+ min after BLE connect → strap
    /// firmware doesn't send temp events. If `lastTempRawHex` is non-nil but
    /// `skinTemperature` is 0 → decoder failed → log raw and add fallback parse.
    @UIGated var lastTempEventAt: Date?
    @UIGated var lastTempRawHex: String?
    @UIGated var lastTempEventSource: String?  // "TEMPERATURE event" | "type-49 metadata"
    @UIGated var totalTempEventsReceived: Int = 0
    /// All type-49 packets observed, unconditional. Lets the diagnostics card
    /// distinguish "packets arrive but get gated by isDownloadingHistory" from
    /// "no packets at all". Counter increments BEFORE any state checks.
    @UIGated var totalType49PacketsSeen: Int = 0
    /// Mirror of isDownloadingHistory for the diagnostics card. If this stays
    /// true forever, the gate is stuck and skin-temp decoding is blocked.
    @Published var isHistorySyncing: Bool = false

    // MARK: - Manual 72h Backfill State
    //
    // User-triggered from Settings → "Backfill last 72h". Different from the
    // automatic post-reconnect sync because:
    //   - Window is fixed at 72h, not "since lastSync"
    //   - Uses the strap-embedded timestamps (not distributed across the gap)
    //   - Pre-fetches existing minute-buckets from Supabase to dedup
    //   - Writes with source = 'whoop_ble_backfill' so we can distinguish later
    @Published var manualBackfillState: String = "idle"        // idle | querying | requesting | parsing | uploading | done | failed
    @Published var manualBackfillProgress: String = ""
    @Published var manualBackfillResult: String = ""           // human-readable result line for UI
    @Published var historyFlushState: String = "idle"          // idle | erasing | done | failed
    @Published var historyFlushResult: String = ""             // human-readable result line for the flush escape-hatch
    private var isManualBackfillMode: Bool = false
    private var manualBackfillExistingMinutes: Set<Int> = []
    /// v137 — timestamp of the last AUTOMATIC history erase (stuck-cursor self-heal).
    /// Cooldown-guards autoEraseStuckHistory() so a wedged strap can't trigger an
    /// erase loop. Persisted so the cooldown survives app relaunch / overnight kills.
    private var lastAutoHistoryErase: Date = {
        let t = UserDefaults.standard.double(forKey: "lucid_last_auto_history_erase")
        return t > 0 ? Date(timeIntervalSince1970: t) : .distantPast
    }()
    private var manualBackfillWindowStart: Date = Date()
    private var manualBackfillWindowEnd: Date = Date()

    // MARK: - All-Streams Diagnostics (v70 — power-user always-on visibility)
    //
    // Counts every packet by `type` so the SettingsView "All Streams" card can
    // show what's actually arriving. After CMD 106 + 107 + 81 fire on connect,
    // we expect type-51 (IMU @ 52Hz), type-43 (raw PPG), and type-2 (HR) to
    // all increment continuously. If any stays at 0, that capability isn't
    // streaming on this firmware.
    @UIGated var packetTypeCounts: [Int: Int] = [:]
    @UIGated var packetTypeLastSeen: [Int: Date] = [:]
    @Published var sessionStartedAt: Date = Date()

    // MARK: - Debug Log (visible on screen)
    // 2026-10-20: no view shows debugLog, so it no longer publishes. Its once-a-second flush redrew every tab, also in the background.
    var debugLog: [String] = []
    private let maxLogLines = 200
    // v115: lines wait here and reach debugLog at most once a second. One @Published write per line
    // re-rendered every observing view for every line (hundreds a second during a history download).
    private var uiLogPending: [String] = []          // main only
    private var uiLogFlushScheduled = false           // main only
    private var pendingTypeCounts: [Int: Int] = [:]   // bleQueue only
    private var typeCountsFlushScheduled = false      // bleQueue only
    private var stdHRSeen = false                     // bleQueue only
    private var phoneBatteryPct = -1
    private var hasBatteryReading = false
    private var connectFailCount = 0
    private var clockSyncedThisLaunch = false
    private var lastWatchdogNudgePoll = Date.distantPast
    private var lastTailWrite = Date.distantPast      // logQueue only
    private static let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
    // v115: the unsent console tail is mirrored to disk every 5 s, so the last minutes before a crash
    // or an iOS kill reach the server on the next launch instead of dying with the process.
    private static let logTailURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("log_tail.txt")
    }()
    private static let aliveMarkerKey = "app_alive_marker"

    /// Physical memory footprint in MB, the number iOS compares against its kill limits.
    static func memoryFootprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : -1
    }
    private let appLaunchTime = Date()
    var sessionUptimeText: String {
        let s = Int(Date().timeIntervalSince(appLaunchTime))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s/60)m" }
        return "\(s/3600)h \((s%3600)/60)m"
    }

    // Health engine publishes its own state
    let healthEngine = HealthEngine()

    // Activity auto-detection engine
    let activityDetector = ActivityDetector()

    // MARK: - IMU State (stored here because extensions can't have stored properties)
    @UIGated var imuActive = false
    var imuSampleCount = 0
    var lastIMULog: Date?

    // MARK: - Packet Debug Capture (v68) — reverse-engineering toggle
    //
    // When `debugPacketCapture` is on, every parsed BLE packet is pushed to
    // `whoop_packet_debug` (grouped by `reSessionId`). Used to hunt unknown packet
    // types that might carry PPG / SpO2 / skin temp / etc.
    //
    // When `cmdSweepEnabled` is on, a curated probe sweep of untested opcodes
    // runs 15-60s after connect — responses land in whoop_events.
    //
    // Both default ON for now; can be toggled via UserDefaults in Settings UI later.
    //
    // NOTE: `reSessionId` is distinct from the class-level `sessionId` which is a
    // per-app-launch id used for continuous remote log flushing. `reSessionId`
    // regenerates on every BLE reconnect so packet_debug rows group cleanly per
    // connection session.
    var debugPacketCapture: Bool {
        guard !LiveWorkout.isOn else { return false }
        return UserDefaults.standard.object(forKey: "debug_packet_capture") as? Bool ?? true
    }
    // v100 — default OFF. The opcode sweep + payload-variant scan were RE tools to
    // find the IMU enable format; that's solved (81[1]->106[1,1]). Leaving them on
    // just floods whoop_events and the console ring buffer with dead probes. Flip the
    // UserDefault to re-arm if we go hunting for another undocumented stream (e.g. PPG).
    var cmdSweepEnabled: Bool {
        UserDefaults.standard.object(forKey: "cmd_sweep_enabled") as? Bool ?? false
    }
    /// Opt-in only. On, the strap records raw IMU into history (see the v108 note in the connect path).
    var rawCaptureEnabled: Bool {
        guard !LiveWorkout.isOn else { return false }
        return UserDefaults.standard.object(forKey: "raw_imu_capture_enabled") as? Bool ?? false
    }
    /// v115: how far back a history record may be and still be stored. Was 96 h, but the strap is trimmed
    /// before this filter runs, so a backlog older than the window was downloaded, trimmed and thrown away
    /// (3,024 records on 10-04 alone). Two weeks covers any backlog the strap can hold.
    let historyAcceptDepth: TimeInterval = 14 * 86_400
    /// History records the strap has already trimmed but the server has not confirmed yet.
    private var carriedHistory: [HRReading] = []
    private var pendingHistoryGen = 0
    private var pendingHistoryURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history_pending.json")
    }

    /// Written before every destructive ack, so a trim can never lose records the app dies holding.
    private func savePendingHistory(_ records: [HRReading]) {
        pendingHistoryGen += 1
        let keep = records.count > 20_000 ? Array(records.suffix(20_000)) : records
        guard let data = try? JSONEncoder().encode(keep) else { return }
        try? data.write(to: pendingHistoryURL, options: .atomic)
    }

    /// Anything older than the finalizer's accept window is dropped here, so carried records can never
    /// read as a stuck cursor and trip autoEraseStuckHistory.
    private func loadPendingHistory() -> [HRReading] {
        guard let data = try? Data(contentsOf: pendingHistoryURL),
              let recs = try? JSONDecoder().decode([HRReading].self, from: data) else { return [] }
        let floor = UInt32(max(0, Date().addingTimeInterval(-(historyAcceptDepth - 3600)).timeIntervalSince1970))
        let fresh = recs.filter { $0.timestamp >= floor }
        if !recs.isEmpty {
            supabase.pushDebugLog(key: "history_pending_carried", value: "records=\(fresh.count) dropped_stale=\(recs.count - fresh.count)")
        }
        return fresh
    }

    private func clearPendingHistory(ifGen gen: Int) {
        guard gen == pendingHistoryGen else { return }
        try? FileManager.default.removeItem(at: pendingHistoryURL)
    }

    private var v25OutboxURL: URL {
        pendingHistoryURL.deletingLastPathComponent().appendingPathComponent("history_v25_outbox.txt")
    }

    private static let hexDigits = Array("0123456789abcdef".utf8)

    private func captureV25(_ d: Data) {
        let s = d.startIndex
        let unix = UInt32(d[s+4]) | (UInt32(d[s+5]) << 8) | (UInt32(d[s+6]) << 16) | (UInt32(d[s+7]) << 24)
        let subsec = UInt16(d[s+8]) | (UInt16(d[s+9]) << 8)
        var hex = [UInt8]()
        hex.reserveCapacity(d.count * 2)
        for b in d {
            hex.append(Self.hexDigits[Int(b >> 4)])
            hex.append(Self.hexDigits[Int(b & 0x0F)])
        }
        historyRawV25.append("\(unix) \(subsec) \(String(decoding: hex, as: UTF8.self))")
        historyV25ThisChunk += 1
    }

    /// Appends captured waveform records to the outbox. Runs on bleQueue before every ack.
    private func persistV25() {
        guard !historyRawV25.isEmpty else { return }
        let url = v25OutboxURL
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
        guard size < 40_000_000 else {
            supabase.pushDebugLog(key: "history_v25_outbox_full", value: "bytes=\(size) dropped=\(historyRawV25.count)")
            historyRawV25.removeAll()
            return
        }
        let chunk = Data((historyRawV25.joined(separator: "\n") + "\n").utf8)
        historyRawV25.removeAll(keepingCapacity: true)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let h = try FileHandle(forWritingTo: url)
                defer { try? h.close() }
                try h.seekToEnd()
                try h.write(contentsOf: chunk)
            } else {
                try chunk.write(to: url, options: .atomic)
            }
        } catch {
            supabase.pushDebugLog(key: "history_v25_outbox_error", value: error.localizedDescription)
        }
    }

    /// Moves the outbox aside and uploads every pending file; a file is deleted only once all of it landed.
    private func uploadV25Outbox() {
        persistV25()
        guard !v25UploadInFlight else { return }
        let fm = FileManager.default
        let dir = v25OutboxURL.deletingLastPathComponent()
        if fm.fileExists(atPath: v25OutboxURL.path) {
            let aside = dir.appendingPathComponent("history_v25_upload_\(Int(Date().timeIntervalSince1970 * 1000)).txt")
            try? fm.moveItem(at: v25OutboxURL, to: aside)
        }
        var files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("history_v25_upload_") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.count > 300 {
            for f in files.prefix(files.count - 300) { try? fm.removeItem(at: f) }
            supabase.pushDebugLog(key: "history_v25_outbox_full", value: "files=\(files.count) dropped_oldest=\(files.count - 300)")
            files = Array(files.suffix(300))
        }
        guard !files.isEmpty else { return }
        v25UploadInFlight = true
        let pending = files
        Task { [weak self] in
            guard let self else { return }
            var uploaded = 0, failed = 0, done = 0
            for f in pending {
                guard let text = try? String(contentsOf: f, encoding: .utf8) else {
                    try? FileManager.default.removeItem(at: f)
                    continue
                }
                let r = await self.supabase.pushHistRaw(lines: text.split(separator: "\n").map(String.init))
                uploaded += r.uploaded
                failed += r.failed
                guard r.failed == 0 else { break }
                try? FileManager.default.removeItem(at: f)
                done += 1
            }
            self.supabase.pushDebugLog(key: "history_v25_upload", value: "files=\(pending.count) done=\(done) uploaded=\(uploaded) failed=\(failed)")
            self.bleQueue.async { self.v25UploadInFlight = false }
        }
    }

    private var recordOutboxURL: URL {
        pendingHistoryURL.deletingLastPathComponent().appendingPathComponent("history_records_outbox.bin")
    }

    /// Writes the full strap records to disk. Runs on bleQueue before every ack; on an error they wait for the next one.
    private func persistRecords() {
        guard !historyRecordBytes.isEmpty else { return }
        do {
            if try !StrapRecordFile.append(historyRecordBytes, to: recordOutboxURL) {
                supabase.pushDebugLog(key: "history_records_full", value: "dropped=\(historyRecordBytes.count / StrapRecordFile.recordSize)")
            }
            historyRecordBytes.removeAll(keepingCapacity: true)
        } catch {
            supabase.pushDebugLog(key: "history_records_error", value: error.localizedDescription)
            if historyRecordBytes.count > 4_000_000 { historyRecordBytes.removeAll() }
        }
    }

    /// A file is deleted only once the server has taken all of it; sending the same records twice is harmless.
    private func uploadRecordOutbox() {
        persistRecords()
        guard !recordUploadInFlight else { return }
        let fm = FileManager.default
        let dir = recordOutboxURL.deletingLastPathComponent()
        if fm.fileExists(atPath: recordOutboxURL.path) {
            let aside = dir.appendingPathComponent("history_records_upload_\(Int(Date().timeIntervalSince1970 * 1000)).bin")
            try? fm.moveItem(at: recordOutboxURL, to: aside)
        }
        var files = ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("history_records_upload_") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if files.count > 300 {
            for f in files.prefix(files.count - 300) { try? fm.removeItem(at: f) }
            supabase.pushDebugLog(key: "history_records_full", value: "files=\(files.count) dropped_oldest=\(files.count - 300)")
            files = Array(files.suffix(300))
        }
        guard !files.isEmpty else { return }
        recordUploadInFlight = true
        let pending = files
        Task { [weak self] in
            guard let self else { return }
            var sent = 0, done = 0
            var problem: String?
            for f in pending {
                guard let data = try? Data(contentsOf: f) else { break }
                for part in StrapRecordFile.requests(data) {
                    problem = await self.supabase.pushStrapRecords(part)
                    if problem != nil { break }
                    sent += part.count / StrapRecordFile.recordSize
                }
                guard problem == nil else { break }
                try? FileManager.default.removeItem(at: f)
                done += 1
            }
            self.supabase.pushDebugLog(key: "history_records_upload", value: "files=\(pending.count) done=\(done) records=\(sent) problem=\(problem ?? "none")")
            self.bleQueue.async { self.recordUploadInFlight = false }
        }
    }
    var reSessionId: String = UUID().uuidString
    var debugPacketsThisSession: Int = 0
    let maxDebugPacketsPerSession: Int = 15000  // hard cap — prevents runaway volume

    // v105 — the counters that end the blindfold. Every (type,cmd) the strap sends
    // is counted in memory and shipped once per checkpoint, so "is type-43 arriving
    // at all" is answerable from the server without the per-packet write flood that
    // got whoop_packet_debug switched off in June (last row: 2026-06-04).
    var packetKindCounts: [String: Int] = [:]
    // Hex is uploaded only for the first frames of a (type,cmd) not yet seen this
    // session. Hard-bounded, so the debug table stays readable instead of enormous.
    private var hexSampledCounts: [String: Int] = [:]
    private let maxHexSamplesPerKind = 2
    private let maxHexSamplesPerSession = 80

    // v69 — realtime raw payload decimation. Push every Nth type-40 packet to
    // whoop_realtime_raw for offline correlation of undecoded data0/data1 fields.
    // HR arrives ~every 10s → every-6 decimation = roughly 1 row / minute.
    var realtimeRawSampleCounter: Int = 0
    let realtimeRawSampleEvery: Int = 6

    // MARK: - Manual Activity State (must be in main class body, not extension)
    @Published var manualActivityType: String? = nil
    @Published var manualActivityStart: Date? = nil

    // MARK: - Fallback Alarm ID (must be in main class body, not extension)
    let fallbackAlarmId = "lucid_fallback_alarm"

    // MARK: - Smart-wake actuator idempotency (double-fire prevention)
    // Set on EVERY wake-actuator fire (server nudge OR local light detection).
    // Any second entry within the window is skipped so he's never buzzed twice.
    private var lastActuatorFireAt: Date?
    private var lastActuatedSessionId: String?
    private let actuatorDedupWindow: TimeInterval = 8 * 60   // ~8 min
    private let smartWakeBackupId = "lucid_smartwake_backup"

    /// Cancellable steps of the currently-running wake haptic ramp (see
    /// fireWakeHapticRamp below). stopAlarm()/cancelWakeHapticRamp() cancel
    /// every item here — this is what makes the alarm actually stoppable
    /// instead of running its fixed ~80s script no matter what.
    private var wakeRampWorkItems: [DispatchWorkItem] = []
    private var stopHapticWorkItems: [DispatchWorkItem] = []   // under partnerTouchLock

    static let lastImAwakeAtKey = "lucid_last_im_awake_at"
    static let lastSmartWakeArmedAtKey = "lucid_last_smart_wake_armed_at"
    static let napWakeHapticEnabledKey = "lucid_nap_haptic_enabled"

    private var lastImAwakeAt: Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastImAwakeAtKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private var lastSmartWakeArmedAt: Date? {
        let t = UserDefaults.standard.double(forKey: Self.lastSmartWakeArmedAtKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private func recordImAwakeTap(_ at: Date = Date()) {
        UserDefaults.standard.set(at.timeIntervalSince1970, forKey: Self.lastImAwakeAtKey)
    }

    private func recordSmartWakeArmed(_ at: Date = Date()) {
        UserDefaults.standard.set(at.timeIntervalSince1970, forKey: Self.lastSmartWakeArmedAtKey)
    }

    /// Wall-clock of the last wake-ramp START. Distinct from lastActuatorFireAt
    /// (an 8-min DEDUP window, deliberately long so two code paths can't stack a
    /// double buzz) - this one answers a different question: "is the alarm
    /// bothering him RIGHT NOW", which is what every kill gesture needs to know.
    private var lastAlarmFireAt: Date?

    // MARK: - Sleep onset tracking (for sleep timing/consistency)
    private var lastSleepOnsetTime: Date?

    // MARK: - Live Activity + Widget sync
    private var currentLiveActivity: Activity<LucidActivityAttributes>?
    private var liveActivityStartTime: Date?
    private var lastLiveActivityState: LucidActivityAttributes.ContentState?
    private var lastLiveActivityUpdate: Date?
    private var sharedDataSyncCounter: Int = 0  // sync every N readings

    // MARK: - Supabase
    let supabase = SupabaseClient()


    // MARK: - CoreBluetooth (dedicated queue for background reliability)
    private var centralManager: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var cmdToStrap: CBCharacteristic?
    private var connectionInitiated = false
    internal let bleQueue = DispatchQueue(label: "com.lucid.ble", qos: .userInitiated)

    // MARK: - Service/Characteristic UUIDs
    private let serviceUUID = CBUUID(string: WhoopUUID.service)
    private let cmdToStrapUUID = CBUUID(string: WhoopUUID.cmdToStrap)
    private let cmdFromStrapUUID = CBUUID(string: WhoopUUID.cmdFromStrap)
    private let eventsUUID = CBUUID(string: WhoopUUID.events)
    private let dataUUID = CBUUID(string: WhoopUUID.data)
    private let memfaultUUID = CBUUID(string: WhoopUUID.memfault)

    // IMU decimation buffer — iOS pulls 52Hz frames but pushes ~1Hz averaged to Supabase.
    // Flush every N frames or every N seconds, whichever comes first.
    private var imuBuffer: [WhoopProtocol.IMUFrame] = []
    private var lastImuFlush: Date = .distantPast
    private let imuFlushInterval: TimeInterval = 1.0   // 1 row per second
    private let imuFlushMaxFrames: Int = 60            // safety cap — never buffer more than ~1 sec at 52 Hz

    // v101 — per-characteristic reassembly buffers. Raw-mode frames (type-43)
    // are up to ~1.9 KB and arrive fragmented across ~244-byte notifications.
    private var rxAssembly: [CBUUID: Data] = [:]
    // v101 — invalidates stale CMD-81 re-arm chains across reconnects.
    private var rawArmGeneration = 0
    // v106 — the strap's own RAW_DATA_ON (event 46) is the only honest confirmation
    // that CMD 81 was accepted. It has fired once in five months. Used to pick which
    // payload form this firmware actually takes.
    private var rawDataOnAt: Date?
    private var historyBatchStartTotal = 0
    // v116: every packet the strap sent inside the current batch, by type. A page of console logs
    // or off-wrist records has no heart rate but is still a page the strap wants acknowledged.
    private var historyBatchKinds: [UInt8: Int] = [:]
    private var historyNoHRAcks = 0
    // v117: since 2026-09-21 the strap stores no heart-rate records, only v25 pulse-waveform records
    // (24 samples at 25 Hz each) that the server turns into heart rate (migration v203). They go to an
    // outbox file before every ack, so a page is never acked while its records exist only in memory.
    private var historyRawV25: [String] = []
    private var historyV25ThisChunk = 0
    private var v25UploadInFlight = false
    private var historyRecordBytes = Data()
    private var recordUploadInFlight = false

    // Standard BLE Device Information Service (0x180A)
    private let deviceInfoServiceUUID = CBUUID(string: "180A")
    private let manufacturerUUID = CBUUID(string: "2A29")
    private let modelNumberUUID = CBUUID(string: "2A24")
    private let serialNumberUUID = CBUUID(string: "2A25")
    private let hardwareRevUUID = CBUUID(string: "2A27")
    private let firmwareRevUUID = CBUUID(string: "2A26")
    private let softwareRevUUID = CBUUID(string: "2A28")
    private let systemIdUUID = CBUUID(string: "2A23")

    // MARK: - Device Info (read from BLE 0x180A)
    @Published var deviceInfo: [String: String] = [:]

    // MARK: - Reconnect & Timeout
    private var reconnectTimer: Timer?
    private var connectTimeout: Timer?
    private let connectionTimeout: TimeInterval = 10

    // MARK: - Supabase push timer
    // v66 — pushInterval was 10s. Downstream consumers felt lagged because
    // realtime_health rows arrived once every 10s. Dropping to 1s keeps live
    // consumers in near-real-time (BLE strap samples at 1Hz so 1s push
    // interval matches the source rate). Cellular network adds 50-500ms;
    // total perceived latency now <2s.
    private var pushTimer: Timer?
    /// Push cadence is conditional on the high-frequency broadcast toggle:
    ///   • Broadcaster ON  → 1s (BLE-rate, near-real-time)
    ///   • Broadcaster OFF → 10s (battery + bandwidth conservation)
    /// UserDefaults mirror is kept in sync by BroadcastCard.saveHFB()
    /// and .load() — BLEManager re-reads on every timer rebuild, triggered by
    /// .lucidHFBToggleChanged notification.
    static let hfbBroadcastEnabledKey = "lucid_hfb_broadcast_enabled"
    /// v235 — written by pollHFBAutoLiveIfDue(): the desktop bridge is live, so 1s even with the manual flag off.
    static let hfbAutoLiveKey = "lucid_hfb_auto_live"
    private var pushInterval: TimeInterval {
        let d = UserDefaults.standard
        return (d.bool(forKey: Self.hfbBroadcastEnabledKey) || d.bool(forKey: Self.hfbAutoLiveKey)) ? 1.0 : 10.0
    }
    // v235 — only touched on bleQueue (flush site), so no lock needed.
    private var lastAutoLivePoll: Date = .distantPast
    private var pendingReadings: [HRReading] = []
    // v141 — gates the opportunistic drain on the BLE wake path. Only ever
    // touched on bleQueue (append site + flush site), so no lock needed.
    private var lastFlush: Date = .distantPast
    // v98 — latest IMU values cached for realtime_health pushes. Without this,
    // realtime_health.accel_mag_mg / movement_score were always NULL even with
    // IMU streaming enabled, breaking the wake-up detector's movement signal.
    private var lastAccelMagMg: Int = 0
    private var lastMovementScore: Double = 0
    private var lastImuUpdate: Date = .distantPast

    // MARK: - History Download State
    private var isDownloadingHistory = false
    private var historyBuffer: [HRReading] = []
    private var historyBatchCount = 0
    private var historyRawCaptureCount = 0  // v113 — bounds raw-hex logging of history packets per sync
    private var historySyncTimer: DispatchSourceTimer?  // background-safe (was Timer on main runloop — frozen while suspended)
    private let lastSyncKey = "lucid_last_sync_timestamp"

    // MARK: - Strap Clock Offset (used for getClock response display)
    private var strapClockOffset: Int64 = 0
    private var clockReadsThisConnection = 0

    // MARK: - Scan mode
    private var useServiceFilter = false

    // MARK: - Silent Audio Keep-Alive
    private var audioPlayer: AVAudioPlayer?
    private var silentAudioActive = false

    // MARK: - Double-Tap State (Raw Event Hook; Quick-Tag Logging Disabled)
    @Published var lastDoubleTap: Date?
    @Published var doubleTapMessage: String = ""
    @Published var showDoubleTapSheet: Bool = false
    var onRawDoubleTap: ((Date, UInt32, Data) -> Void)? = nil
    private var doubleTapDebounce: Date = .distantPast
    private var pendingTapTimestamp: Date?
    private var lastFavoriteAutoLog: Date = .distantPast
    private var lastAutoDetectedActivity: Date = .distantPast
    private var autoDetectStartTime: Date?

    // MARK: - Background Keepalive Watchdog
    private var lastDataReceived: Date = Date()
    private var watchdogTimer: DispatchSourceTimer?  // background-safe (was Timer on main runloop — frozen while suspended)
    private let watchdogInterval: TimeInterval = 30  // Check every 30s
    private let dataStaleThreshold: TimeInterval = 60  // If no data for 60s, poke connection

    // MARK: - Audio Keep-Alive Self-Healing
    // The silent-audio keep-alive dies when another app holds the audio session
    // (music while socializing, a call, Siri) and iOS never delivers a matching
    // .ended interruption. On .began we re-arm a backoff probe that retries
    // setActive(true) — fails while the other app holds audio, succeeds the
    // instant it frees, no reliance on the unreliable .ended callback.
    private var audioRecoveryTimer: DispatchSourceTimer?
    private let audioRecoveryQueue = DispatchQueue(label: "com.lucid.audioRecovery", qos: .utility)
    private let audioRecoveryInterval: TimeInterval = 5  // retry setActive every 5s while interrupted

    // MARK: - Battery Prediction
    @UIGated var batteryPrediction: String = ""
    private var batteryHistory: [(date: Date, level: Double)] = []
    private let batteryHistoryKey = "lucid_battery_history"

    /// Public read-only snapshot of battery history for diagnostics UI.
    var batteryHistorySnapshot: [(date: Date, level: Double)] { batteryHistory }
    /// Estimated drain per hour (% / hr), based on the last 4-12h of history.
    /// Negative = draining (normal). Positive = charging. nil if not enough samples.
    var batteryDrainPerHour: Double? {
        let now = Date()
        let recent = batteryHistory.filter { now.timeIntervalSince($0.date) < 12 * 3600 }
        guard recent.count >= 3 else { return nil }
        guard let oldest = recent.first, let newest = recent.last else { return nil }
        let dt = newest.date.timeIntervalSince(oldest.date) / 3600
        guard dt > 0.5 else { return nil }
        return (newest.level - oldest.level) / dt
    }

    // MARK: - Strain Limit
    private var strainAlertSent = false
    private let strainThreshold: Double = 14.0

    // MARK: - Battery Alert (once per depletion cycle, resets above 50%)
    private var batteryAlertSent = false
    // Strap buzz guard — same lifecycle as batteryAlertSent. Without this the
    // strap was vibrating non-stop because the buzz block (line 2506) was
    // firing every battery reading (every few seconds).
    private var lowBatteryBuzzSent = false

    // MARK: - Stored peripheral identifier for reconnection
    private let peripheralIdKey = "lucid_whoop_peripheral_id"

    // MARK: - Continuous Remote Logging
    private var logPushTimer: DispatchSourceTimer?
    private var logPushBuffer: [String] = []
    private let logPushInterval: TimeInterval = 120 // Push every 2 min
    private let logQueue = DispatchQueue(label: "com.lucid.logBuffer", qos: .utility)
    let sessionId = UUID().uuidString.prefix(8).lowercased()

    // MARK: - Combine cancellables (used for connectionState → widget sync)
    private var cancellables = Set<AnyCancellable>()

    override init() {
        super.init()
        let previousTail = (try? String(contentsOf: Self.logTailURL, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: Self.logTailURL)
        let previousAlive = UserDefaults.standard.string(forKey: Self.aliveMarkerKey)
        supabase.onLog = { [weak self] msg in
            self?.log(msg)
        }
        reportPreviousRun(tail: previousTail, alive: previousAlive)

        // Wire activity detector
        activityDetector.bleManager = self
        purgeQuickTagNotifications()

        // Cold-start baseline fetch — pull last-known scores from Supabase BEFORE
        // the strap connects so the dashboard + lock screen widgets aren't empty
        // on app launch. Previously fetchBaseline was only called on BLE connect,
        // which left all stats at 0 whenever the app was reopened without the
        // strap nearby.
        healthEngine.fetchBaseline(supabase: supabase)
        healthEngine.debugSupabase = supabase

        // When HealthEngine finishes restoring, push the fresh data into the
        // App Group so lock screen widgets can render immediately.
        NotificationCenter.default.addObserver(
            forName: .healthBaselineRestored,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncSharedHealthData()
            self?.log("Cold-start widget sync: shared health data written to App Group")
        }

        // High-frequency broadcast toggle observer — when Fabi flips the toggle
        // in Settings, restart pushTimer with the new interval (1s when on for
        // near-real-time, 10s when off to save battery+data).
        NotificationCenter.default.addObserver(
            forName: .lucidHFBToggleChanged,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            let enabled = UserDefaults.standard.bool(forKey: Self.hfbBroadcastEnabledKey)
            self.log("HFB toggle changed: broadcaster \(enabled ? "ON" : "OFF") → pushInterval \(self.pushInterval)s")
            // Restart timer only if currently streaming (otherwise it's already
            // invalidated and will pick up the new interval on next connect).
            if self.pushTimer != nil {
                self.startPushTimer()
            }
        }

        // Connection-state observer — every BLE transition flips
        // SharedHealthData.isConnected and reloads widgets so the lock-screen
        // "Bridge live/offline" pill updates within ~1s of a state change,
        // not 60s later when the next periodic sync fires. Only react to
        // distinct transitions (.removeDuplicates) to skip redundant writes.
        $connectionState
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .dropFirst() // skip the initial .disconnected emission at init time
            .sink { [weak self] newState in
                guard let self = self else { return }
                self.log("Connection transition → \(newState.rawValue) — pushing widget sync")
                self.syncSharedHealthData()
                // 2026-04-27 — auto-start of bridge Live Activity removed
                // per user feedback ("we want the widget, not a fucking
                // activity thingy"). Lock-screen widgets are the canonical
                // surface; Live Activity stays for manual workout/sauna/etc.
                // The startBridgeActivityIfNeeded helper still exists in
                // case we want to bring back the bar behind a setting.
            }
            .store(in: &cancellables)

        // Smart alarm callback — progressive haptic ramp per wake-science research.
        // Start gentle (pattern 0 at -60s from "done"), escalate (pattern 1), peak
        // (pattern 2 twice tightly). Total arc ~90s. Matches dawn-simulation mechanism.
        healthEngine.onSmartAlarmTrigger { [weak self] stage in
            guard let self = self else { return }
            self.log("SMART ALARM! Stage: \(stage.rawValue) — progressive ramp")
            if ImAwakeSuppressionGate.shouldSuppressSmartWake(
                now: Date(), lastImAwakeAt: self.lastImAwakeAt, lastSmartWakeArmedAt: self.lastSmartWakeArmedAt
            ) {
                self.evt("alarm_skip", "reason=im-awake-confirmed stage=\(stage.rawValue)")
                self.cancelFallbackAlarm()
                return
            }
            if self.smartWakeArmed {
                self.evt("smart_alarm_defer", "reason=v154_armed stage=\(stage.rawValue)")
                return
            }
            if self.recentlyActuated() {
                self.evt("alarm_skip", "reason=recent-actuation stage=\(stage.rawValue)")
                return
            }
            self.markActuatorFired(sessionId: nil)
            self.fireWakeHapticRamp(reasonLabel: "stage=\(stage.rawValue)", hapticReason: .smartAlarm)
            // Cancel the fallback alarm — smart alarm fired, no need for safety net notification
            self.cancelFallbackAlarm()
            // Also send iOS notification so it shows on lock screen
            self.sendAlarmNotification(stage: stage)
        }

        // v154 server smart-wake: NotificationListener posts .lucidSmartWakeFire
        // when the server writes the alarm nudge. Run the SAME strap-buzz
        // actuator here (decoupled via NotificationCenter — no BLEManager ref in
        // the listener). Idempotent, so a 30s re-poll never re-buzzes.
        NotificationCenter.default.addObserver(
            forName: .lucidSmartWakeFire, object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self else { return }
            let sid = note.userInfo?["session_id"] as? String
            let reason = (note.userInfo?["reason"] as? String) ?? "unknown"
            if reason.hasPrefix("nap_") {
                self.log("Received nap wake nudge — session=\(sid?.prefix(8) ?? "?") reason=\(reason)")
                self.runNapWakeActuator(sessionId: sid, reason: reason)
            } else {
                self.log("Received .lucidSmartWakeFire — session=\(sid?.prefix(8) ?? "?") reason=\(reason)")
                self.runSmartWakeActuator(sessionId: sid, reason: reason)
            }
        }

        // Lock-screen "Stop Alarm" kill switch. AppDelegate's UNUserNotification-
        // CenterDelegate.didReceive posts this (decoupled via NotificationCenter —
        // AppDelegate has no BLEManager ref, same pattern as .lucidSmartWakeFire
        // above) whenever the user taps the Stop Alarm action, or the alarm
        // notification itself, on a LUCID_ALARM-category alert.
        NotificationCenter.default.addObserver(
            forName: .lucidStopAlarm, object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self else { return }
            let src = (note.userInfo?["source"] as? String) ?? "unknown"
            self.log("Received .lucidStopAlarm — source=\(src)")
            self.stopAlarm(reason: "user_dismissed_\(src)")
        }

        // Round-alarm: SleepEngine calls this when it detects he's already awake,
        // so the pending noon fallback notification gets cancelled instead of
        // firing "good morning" at someone who's been up for hours.
        healthEngine.cancelFallbackCallback = { [weak self] in
            self?.cancelFallbackAlarm()
        }

        healthEngine.onPreAlarmMicroPing { [weak self] in
            self?.writeStrapHaptic(patternId: 0, reason: .preAlarmMicroPing)
        }

        // Wake-up detection callback — notify Lucid for morning briefing
        healthEngine.onWakeUpDetected { [weak self] in
            guard let self = self else { return }
            self.log("WAKE-UP DETECTED — notifying Lucid for morning briefing")
            // No buzz here: he is already awake, and a buzz 20 min after waking reads as the alarm going off.
            // Notify Supabase so the health engine can compute morning briefing
            self.supabase.notifyWakeUp { success in
                self.log("Wake-up notification to Lucid: \(success ? "OK" : "FAILED")")
            }
            // v111 (2026-05-27) — Alcohol detection moved server-side.
            // Postgres `detect_overnight_alcohol()` RPC runs in v106 sleep
            // detection and stamps `health_metrics.alcohol_impact`. The chip
            // already reads `scores["alcohol_impact"]` from the recompute
            // result above. iOS = stupid transmitter. No more `source='auto'`
            // activity writes from this path. Overnight buffer in
            // ActivityDetector.processReading still accumulates (harmless,
            // dormant — can be re-armed later if server detection regresses).
            // self.activityDetector.processWakeUp()

            // v100 architecture migration — sleep score + recovery are now
            // computed server-side. Local stamp the wake time for UI, then fire
            // the RPC. Other intelligence metrics (illness, training, etc.)
            // remain iOS-side and continue to feed the experimental columns
            // via upsertDailyMetrics below.
            self.healthEngine.sleepEndTime = Date()
            Task { [weak self] in
                guard let self = self else { return }
                if let result = await self.supabase.recomputeHealthMetrics() {
                    await MainActor.run {
                        self.healthEngine.applyServerRecompute(result)
                    }
                    self.log("[AutoWake] Server recompute → recovery=\(Int(result.recovery)) sleepScore=\(Int(result.sleepScore)) sleepHours=\(String(format: "%.1f", result.sleepHours))")
                } else {
                    self.log("[AutoWake] Server recompute failed — keeping local in-memory values")
                }
            }
            self.healthEngine.checkIllnessDeviation()
            self.healthEngine.updateTrainingLoad()
            self.healthEngine.computeNocturnalDip()
            self.healthEngine.checkOvertrainingRisk()
            self.healthEngine.computeSleepDebt()
            self.healthEngine.computeVO2max()

            // Check for alcohol impact if detected last night
            if self.activityDetector.detectionHistory.contains(where: { $0.type == "alcohol" }) {
                self.healthEngine.computeAlcoholImpact()
            }

            // Save sleep timing for consistency tracking
            if let sleepStart = self.lastSleepOnsetTime {
                self.healthEngine.saveSleepTiming(bedtime: sleepStart, waketime: Date())
            }

            // Push full daily health summary to Supabase (all intelligence metrics)
            let he = self.healthEngine
            // Use sleepingMinHR (tracked during non-awake stages) as the authoritative
            // resting HR — avoids the pre-sleep elevated HR corrupting the daily metric.
            let avgHR: Int
            if he.sleepingMinHR > 0 {
                avgHR = Int(he.sleepingMinHR)
            } else if !he.recentHR.isEmpty {
                avgHR = Int(he.recentHR.suffix(30).reduce(0, +) / Double(min(he.recentHR.count, 30)))
            } else {
                avgHR = Int(he.baselineRHR)
            }
            self.supabase.upsertDailyMetrics(
                restingHR: avgHR,
                hrvAvg: he.currentRMSSD,
                sleepHours: he.sleepDurationHours,
                deepMin: Int(he.stageMinutes[.deep] ?? 0),
                remMin: Int(he.stageMinutes[.rem] ?? 0),
                lightMin: Int(he.stageMinutes[.light] ?? 0),
                sleepStart: he.sleepStartTime,
                sleepEnd: he.sleepEndTime,
                recoveryScore: he.recoveryScore,
                strainScore: he.strainScore,
                respiratoryRate: he.respiratoryRate,
                bodyBattery: he.bodyBattery,
                sdnnAvg: he.sdnn,
                pnn50Avg: he.pnn50,
                dfaAlpha1Avg: he.dfaAlpha1,
                cognitiveCapacity: he.cognitiveCapacity,
                cognitiveLabel: he.cognitiveLabel,
                illnessRisk: he.illnessRisk,
                illnessAlert: he.illnessAlert,
                trainingMonotony: he.trainingMonotony,
                trainingStrain: he.trainingStrain,
                acwr: he.trainingLoadRatio,
                // New quick-win metrics
                poincaréSD1: he.poincaréSD1,
                poincaréSD2: he.poincaréSD2,
                poincaréRatio: he.poincaréRatio,
                nocturnalHRDip: he.nocturnalHRDip,
                sleepFragmentation: he.sleepFragmentationIndex,
                sleepDebt: he.sleepDebtHours,
                vo2max: he.vo2maxEstimate,
                overtrainingRisk: he.overtrainingRisk,
                alcoholImpact: he.lastAlcoholImpact,
                skinTemp: self.skinTemperature,
                awakeMin: Int(he.stageMinutes[.awake] ?? 0),
                readinessLevel: he.readiness.rawValue,
                readinessScore: he.cognitiveCapacity,
                strainPhysical: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    return round(he.strainScore * (high / total) * 10) / 10
                }(),
                strainStress: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    let physFrac = high / total
                    let dfaFrac = he.dfaAlpha1 > 0 ? max(0.0, min(0.5, (1.5 - he.dfaAlpha1) / 1.5)) : 0.2
                    let sPhysical = he.strainScore * physFrac
                    let sAutonomic = he.strainScore * dfaFrac * (1.0 - physFrac)
                    return round(max(0.0, he.strainScore - sPhysical - sAutonomic) * 10) / 10
                }(),
                strainAutonomic: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    let physFrac = high / total
                    let dfaFrac = he.dfaAlpha1 > 0 ? max(0.0, min(0.5, (1.5 - he.dfaAlpha1) / 1.5)) : 0.2
                    return round(he.strainScore * dfaFrac * (1.0 - physFrac) * 10) / 10
                }(),
                hrr1: Double(he.lastHRR1),
                hrr2: Double(he.lastHRR2)
            )
            self.log("Full daily health intelligence pushed to Supabase")

            // Reset sleep onset for next night
            self.lastSleepOnsetTime = nil

            // Push weekly report on Sundays
            let weekday = Calendar.current.component(.weekday, from: Date())
            if weekday == 1 {
                let report = self.healthEngine.generateWeeklyReport()
                self.supabase.pushBrainDump(content: report, tags: ["weekly-report", "health", "auto"])
                self.log("Weekly health report pushed")
            }
        }

        // Reset alarm daily
        healthEngine.resetAlarmForNewDay()

        // Start continuous remote logging
        startRemoteLogging()

        // Use dedicated BLE queue (not main) for background reliability
        centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: [
                CBCentralManagerOptionRestoreIdentifierKey: "com.lucid.whoop-bridge",
                CBCentralManagerOptionShowPowerAlertKey: true
            ]
        )

        // Listen for background task reconnect triggers (posted by BGAppRefreshTask / BGProcessingTask)
        NotificationCenter.default.addObserver(forName: .lucidReconnectBLE, object: nil, queue: .main) { [weak self] _ in
            guard let self = self, self.connectionState == .disconnected else { return }
            self.log("Background task triggered reconnect — scanning...")
            self.startScanning()
        }
    }

    // MARK: - Debug Logging

    func log(_ msg: String) {
        let line = "[\(Self.logTimeFormatter.string(from: Date()))] \(msg)"
        print(line)
        logQueue.async {
            self.logPushBuffer.append(line)
            if self.logPushBuffer.count > 2_000 {
                self.logPushBuffer.removeFirst(self.logPushBuffer.count - 1_600)
            }
            let now = Date()
            if now.timeIntervalSince(self.lastTailWrite) >= 5 {
                self.lastTailWrite = now
                self.persistLogTail(now)
            }
        }
        DispatchQueue.main.async {
            self.uiLogPending.append(line)
            if self.uiLogPending.count > 200 {
                self.uiLogPending.removeFirst(self.uiLogPending.count - 200)
            }
            guard !self.uiLogFlushScheduled else { return }
            self.uiLogFlushScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.uiLogFlushScheduled = false
                var next = self.debugLog + self.uiLogPending
                self.uiLogPending.removeAll()
                if next.count > self.maxLogLines { next.removeFirst(next.count - self.maxLogLines) }
                self.debugLog = next
            }
        }
    }

    /// logQueue only. The unsent lines plus a one-line "last seen alive" marker for the next launch.
    private func persistLogTail(_ now: Date) {
        let text = logPushBuffer.suffix(400).joined(separator: "\n")
        try? text.data(using: .utf8)?.write(to: Self.logTailURL, options: .atomic)
        let iso = ISO8601DateFormatter().string(from: now)
        UserDefaults.standard.set("\(iso) state=\(connectionState.rawValue) hr=\(heartRate) mem=\(Self.memoryFootprintMB())MB up=\(sessionUptimeText)",
                                  forKey: Self.aliveMarkerKey)
    }

    /// v115: the previous process's unsent tail and its last-alive marker, crash reports via MetricKit,
    /// and the phone battery for the heartbeat.
    private func reportPreviousRun(tail: String, alive: String?) {
        if !tail.isEmpty {
            let lines = ["⚰️ Unsent tail of the previous run, saved before it ended:"]
                + tail.split(separator: "\n").map(String.init)
            supabase.pushAppLog(lines: lines, sessionId: "prev-" + String(sessionId))
        }
        if let alive {
            supabase.pushDebugLog(key: "app_prev_exit", value: "last_alive=\(alive)")
        }
        StrapWatchdog.shared.supabase = supabase
        AppDiagnostics.shared.start(self)
        DispatchQueue.main.async {
            UIDevice.current.isBatteryMonitoringEnabled = true
            self.phoneBatteryPct = Int((UIDevice.current.batteryLevel * 100).rounded())
        }
        NotificationCenter.default.addObserver(
            forName: UIDevice.batteryLevelDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.phoneBatteryPct = Int((UIDevice.current.batteryLevel * 100).rounded())
        }
    }

    func clearLog() {
        DispatchQueue.main.async {
            self.debugLog.removeAll()
        }
    }

    /// High-signal lifecycle event → bridge_logs, so any night is fully
    /// backtrackable (connect, disconnect, alarm execution, sync, app state).
    /// Prefixed "evt_" to filter cleanly from the history-sync debug noise.
    /// NOT for per-reading data — these are infrequent timeline markers.
    func evt(_ category: String, _ value: String = "") {
        log("\u{1F4CD} \(category) \(value)")
        supabase.pushDebugLog(key: "evt_\(category)", value: value)
    }

    /// Start periodic push of debug logs to Supabase.
    ///
    /// Uses DispatchSourceTimer on bleQueue instead of Timer.scheduledTimer.
    /// Timer requires an active RunLoop — when iOS backgrounds the app, the
    /// RunLoop pauses and logs never get flushed. DispatchSourceTimer fires
    /// on the BLE queue which stays alive during background CoreBluetooth
    /// sessions, so overnight logs actually reach Supabase.
    func startRemoteLogging() {
        logPushTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + logPushInterval, repeating: logPushInterval)
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            // Heartbeat: every flush, inject a status line so we can see
            // when the app was alive even if nothing else logs
            let hr = self.heartRate
            let conn = self.connectionState.rawValue
            let batText = self.hasBatteryReading ? "\(Int(self.battery))%" : "unknown"
            let sleep = self.healthEngine.sleepDetected
            let uptime = self.sessionUptimeText
            let phone = self.phoneBatteryPct
            let mem = Self.memoryFootprintMB()
            let thermal = ProcessInfo.processInfo.thermalState.rawValue
            let lpm = ProcessInfo.processInfo.isLowPowerModeEnabled ? 1 : 0
            self.log("💓 Heartbeat: \(conn) HR=\(hr) bat=\(batText) sleep=\(sleep) up=\(uptime) phone=\(phone)% mem=\(mem)MB thermal=\(thermal) lpm=\(lpm)")
            self.flushRemoteLogs()
        }
        timer.resume()
        logPushTimer = timer
    }

    /// Flush buffered logs to Supabase — thread-safe via logQueue
    func flushRemoteLogs() {
        logQueue.sync {
            guard !logPushBuffer.isEmpty else { return }
            let batch = logPushBuffer
            logPushBuffer.removeAll()
            try? FileManager.default.removeItem(at: Self.logTailURL)
            // 10-25 13:06-13:38 the network was down and every heartbeat from it was dropped.
            supabase.pushAppLog(lines: batch, sessionId: String(sessionId)) { [weak self] failed in
                guard let self else { return }
                self.logQueue.async {
                    self.logPushBuffer.insert(contentsOf: failed.suffix(400), at: 0)
                    if self.logPushBuffer.count > 800 { self.logPushBuffer.removeFirst(self.logPushBuffer.count - 800) }
                }
            }
        }
    }

    // MARK: - Silent Audio Keep-Alive

    // Battery: when disabled, rely on CoreBluetooth State Restoration alone — already wired
    // (CBCentralManagerOptionRestoreIdentifierKey at init + willRestoreState + aggressive
    // reconnect-on-disconnect). Default ON (no behavior change). Set UserDefaults
    // "lucid_audio_keepalive_disabled" = true to validate burst-sync battery savings over one
    // night before fully removing the keep-alive. Restoration is the backstop either way.
    static var audioKeepAliveEnabled: Bool {
        !UserDefaults.standard.bool(forKey: "lucid_audio_keepalive_disabled")
    }

    func startSilentAudio() {
        guard Self.audioKeepAliveEnabled else {
            log("Silent audio keep-alive disabled by setting — relying on CoreBluetooth state restoration")
            return
        }
        guard !silentAudioActive else { return }

        // Listen for audio interruptions (phone calls, Spotify, etc.)
        // Without this, the silent audio stops and iOS suspends BLE
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAudioInterruption(_:)),
            name: AVAudioSession.interruptionNotification, object: nil
        )

        // Media services can reset (rare, fatal): every audio object becomes
        // invalid and the silent player is dead PERMANENTLY unless we rebuild the
        // whole session. Without this observer that's a silent BLE-death path.
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleMediaServicesReset(_:)),
            name: AVAudioSession.mediaServicesWereResetNotification, object: nil
        )

        // Audio ROUTE changes (a Bluetooth speaker the player was routed to gets grabbed
        // by another device, headphones unplugged): on .oldDeviceUnavailable iOS auto-PAUSES
        // our silent player with NO interruption notification — a silent keep-alive death.
        // This is the BT-speaker-handoff gap. Scoped to .oldDeviceUnavailable ONLY: our own
        // setCategory/setActive emit .categoryChange/.routeConfigurationChange, and rebuilding
        // on those would infinite-loop.
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleAudioRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification, object: nil
        )

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            // Generate a tiny silent audio buffer instead of loading a file
            let sampleRate: Double = 44100
            let duration: Double = 1.0
            let numSamples = Int(sampleRate * duration)
            let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(numSamples))!
            buffer.frameLength = AVAudioFrameCount(numSamples)
            // Buffer is already zeroed (silent)

            // Write to temp file
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("silence.wav")
            let audioFile = try AVAudioFile(forWriting: tempURL, settings: format.settings)
            try audioFile.write(from: buffer)

            audioPlayer = try AVAudioPlayer(contentsOf: tempURL)
            audioPlayer?.numberOfLoops = -1  // Loop forever
            audioPlayer?.volume = 0.0
            audioPlayer?.play()

            silentAudioActive = true
            log("Silent audio keep-alive STARTED")
        } catch {
            log("Silent audio ERROR: \(error.localizedDescription)")
        }
    }

    func stopSilentAudio() {
        stopAudioRecoveryProbe()
        audioPlayer?.stop()
        audioPlayer = nil
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        silentAudioActive = false
        log("Silent audio keep-alive STOPPED")
    }

    /// Re-activate silent audio after interruption ends (phone call, Spotify, etc.)
    /// Without this, BLE connection drops after hours because iOS suspends the app.
    @objc private func handleAudioInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        switch type {
        case .began:
            log("Audio interrupted (another app took over) — starting self-healing reactivation probe")
            // Don't wait for .ended (Apple does NOT guarantee it fires). Retry
            // setActive on a background-safe timer until the session is ours again.
            startAudioRecoveryProbe()
        case .ended:
            log("Audio interruption ended — full restart of silent keep-alive")
            stopAudioRecoveryProbe()
            // Always do a clean stop + restart. Reusing the existing player is unreliable:
            // silentAudioActive can be true while the player is dead (race condition),
            // causing the keep-alive to silently fail and BLE to drop during overnight sleep.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self else { return }
                self.stopSilentAudio()
                self.startSilentAudio()
            }
        @unknown default:
            break
        }
    }

    // MARK: - Audio Recovery Probe (background-safe)

    /// Retry AVAudioSession.setActive(true) on a background timer. While another
    /// app holds the audio session this throws every tick; the moment it frees,
    /// it succeeds and we rebuild the silent keep-alive — no reliance on .ended.
    private func startAudioRecoveryProbe() {
        guard Self.audioKeepAliveEnabled else { return }
        // ALL audioRecoveryTimer access is funneled onto audioRecoveryQueue. Without
        // this, the notification thread (.began/.ended), main (stopSilentAudio), and
        // the timer's own handler race on the non-atomic optional → ARC double-release
        // (use-after-free) in always-on overnight code. Serial queue = one writer.
        audioRecoveryQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioRecoveryTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.audioRecoveryQueue)
            timer.schedule(deadline: .now() + self.audioRecoveryInterval, repeating: self.audioRecoveryInterval)
            timer.setEventHandler { [weak self] in
                guard let self = self else { return }
                do {
                    try AVAudioSession.sharedInstance().setActive(true)
                    // Session reclaimed — cancel inline (already on-queue), then rebuild
                    // on main. startSilentAudio re-creates and .play()s the player, so
                    // liveness is restored there (not merely trusting setActive success).
                    self.log("Audio session reclaimed — rebuilding silent keep-alive")
                    self.audioRecoveryTimer?.cancel()
                    self.audioRecoveryTimer = nil
                    DispatchQueue.main.async {
                        self.stopSilentAudio()
                        self.startSilentAudio()
                    }
                } catch {
                    // Still held by an exclusive app (call/Siri) — keep probing until it frees.
                }
            }
            timer.resume()
            self.audioRecoveryTimer = timer
        }
    }

    private func stopAudioRecoveryProbe() {
        audioRecoveryQueue.async { [weak self] in
            guard let self = self else { return }
            self.audioRecoveryTimer?.cancel()
            self.audioRecoveryTimer = nil
        }
    }

    /// Media services reset — every audio object is now invalid. Rebuild the
    /// entire silent keep-alive from scratch or BLE dies permanently.
    @objc private func handleMediaServicesReset(_ notification: Notification) {
        log("⚠️ Media services were reset — rebuilding audio keep-alive from scratch")
        stopAudioRecoveryProbe()
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.audioPlayer = nil          // old player object is invalid after reset
            self.silentAudioActive = false
            self.startSilentAudio()
        }
    }

    /// Audio output route changed. On .oldDeviceUnavailable (the Bluetooth speaker /
    /// headphones the silent player was routed to went away — e.g. another device grabbed
    /// the speaker) iOS auto-pauses playback with NO interruption notification, silently
    /// killing the keep-alive. Rebuild. Scoped to .oldDeviceUnavailable ONLY — our own
    /// setCategory/setActive emit .categoryChange/.routeConfigurationChange and rebuilding
    /// on those would loop.
    @objc private func handleAudioRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let reasonValue = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue),
              reason == .oldDeviceUnavailable else { return }
        log("Audio route lost its output device (BT speaker handoff?) — rebuilding silent keep-alive")
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.silentAudioActive else { return }
            self.stopSilentAudio()
            self.startSilentAudio()
        }
    }

    // MARK: - Background Watchdog (detects iOS throttling)

    private func startWatchdog() {
        // DispatchSourceTimer on bleQueue — NOT Timer.scheduledTimer. A main-runloop
        // Timer is frozen while the app is suspended, so the old watchdog could never
        // fire exactly when it was needed (overnight, app backgrounded). The BLE queue
        // stays alive during background CoreBluetooth sessions (same fix as the log timer).
        watchdogTimer?.cancel()
        lastDataReceived = Date()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + watchdogInterval, repeating: watchdogInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.checkDataFreshness()
            self.considerHistoryDrain()
            if Date().timeIntervalSince(self.lastWatchdogNudgePoll) >= 30 {
                self.lastWatchdogNudgePoll = Date()
                NotificationCenter.default.post(name: Notification.Name("lucidPollPendingNudges"), object: nil)
            }
        }
        timer.resume()
        watchdogTimer = timer
        log("Watchdog started (background-safe DispatchSourceTimer) — will detect data throttling")
    }

    private func stopWatchdog() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }

    private func checkDataFreshness() {
        let staleness = Date().timeIntervalSince(lastDataReceived)

        if staleness > dataStaleThreshold {
            log("WATCHDOG: No data for \(Int(staleness))s — iOS may be throttling BLE")

            // Strategy 0: the silent keep-alive may have silently died (player dead while
            // silentAudioActive=true, or output priority lost from a NON-mixable interruption
            // that never posted .began). The .began probe structurally can't see that case —
            // but if we're awake enough to run the watchdog, we can verify the player is
            // actually playing and rebuild if not.
            DispatchQueue.main.async {
                if self.silentAudioActive, self.audioPlayer?.isPlaying != true {
                    self.log("WATCHDOG: silent keep-alive player is dead — rebuilding")
                    self.stopSilentAudio()
                    self.startSilentAudio()
                }
            }

            // Strategy 1: Re-send the startHR command to wake up the data stream. Never mid-download:
            // live HR is off on purpose while the strap serves history, and the history timeout owns that stretch.
            if isDownloadingHistory {
                log("WATCHDOG: history download in progress — not restarting live HR")
            } else if let p = peripheral, let c = cmdToStrap, p.state == .connected {
                log("WATCHDOG: Re-sending startHR to wake data stream")
                p.writeValue(WhoopProtocol.startHRPacket(), for: c, type: .withResponse)

                // Strategy 2: Read RSSI to force iOS to maintain the connection priority
                p.readRSSI()
            } else if let p = peripheral, p.state != .connected {
                // Peripheral got disconnected silently
                log("WATCHDOG: Peripheral disconnected! Reconnecting...")
                immediateReconnect(to: p)
            }
        }
    }

    // MARK: - Public API

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            log("BT not ready (state: \(centralManager.state.rawValue))")
            return
        }
        DispatchQueue.main.async { self.connectionState = .scanning }

        // Start silent audio to keep app alive in background
        DispatchQueue.main.async { self.startSilentAudio() }

        if useServiceFilter {
            log("Scanning WITH service filter...")
            centralManager.scanForPeripherals(
                withServices: [serviceUUID],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        } else {
            log("Scanning ALL BLE devices (no filter)...")
            centralManager.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
    }

    func startScanWithFilter() {
        useServiceFilter = true
        centralManager.stopScan()
        startScanning()
    }

    func startScanWithoutFilter() {
        useServiceFilter = false
        centralManager.stopScan()
        startScanning()
    }

    /// Manually trigger a history download from the strap buffer
    func syncHistory() {
        guard connectionState == .streaming || connectionState == .connected else {
            log("Can't sync — not connected (state: \(connectionState.rawValue))")
            return
        }
        flushReadings()
        log("Manual history sync triggered")
        pauseLiveAndDownload()
    }

    // v116: the strap records every second into its own queue and always serves the OLDEST unacked
    // page first. Drained only when the server saw a gap, that queue grew for days while live HR
    // looked fine, so a two-minute dropout queued behind all of it and never came back. Keeping the
    // queue short is what makes a dropout cheap: drain it every 45 min while connected.
    private let historyDrainedKey = "lucid_history_drained_at"
    private let historyDrainEvery: TimeInterval = 45 * 60
    private var lastDrainAttempt = Date.distantPast
    // A drain is cut into chunks: the in-memory buffer and the pending file stay small, each chunk is
    // uploaded before the next starts, and live HR runs between chunks.
    private let historyChunkRecords = 3000
    private var drainChunkRecords = 3000
    private var historyUploadInFlight = false
    private var historyUploadFailedAt = Date.distantPast
    // A chunk pause leaves the rest of a real gap on the strap. That rest is not queue upkeep, so it
    // drains whether the engine thinks he is asleep or not; only the alarm window holds it.
    // Saved, because live pulse now starts before the download: after a relaunch the server sees fresh rows and no gap.
    private static let historyBacklogKey = "lucid_history_backlog_pending"
    private var historyBacklogPending = UserDefaults.standard.bool(forKey: BLEManager.historyBacklogKey) {
        didSet { if historyBacklogPending != oldValue { UserDefaults.standard.set(historyBacklogPending, forKey: Self.historyBacklogKey) } }
    }
    private var lastDrainSkipLog = Date.distantPast
    private var historyUploadedSinceDrain = 0
    private var sequenceStartedAt = Date.distantPast
    // Start of the first connect whose gap check never finished. A link that dies after 2 s now leaves live rows
    // behind, and measured from its successor the server would see no gap at all.
    private let gapCheckFromKey = "lucid_gap_check_from"
    private var liveResumedAt = Date.distantPast
    private var lastRSSIRead = Date.distantPast
    private var rssiLog: [(at: Date, dbm: Int)] = []

    var historyDrainDue: Bool {
        let at = UserDefaults.standard.double(forKey: historyDrainedKey)
        return at <= 0 || Date().timeIntervalSince1970 - at > historyDrainEvery
    }

    /// Live HR feeds the night's staging and the smart alarm, so a drain that only keeps the queue
    /// short waits for the morning. A real gap still downloads at any hour (the connect path).
    func historyDrainAllowed(sleeping: Bool, at date: Date = Date()) -> Bool {
        if sleeping { return false }
        guard healthEngine.alarmEnabled else { return true }
        let cal = Calendar.current
        let minute = cal.component(.hour, from: date) * 60 + cal.component(.minute, from: date)
        let start = healthEngine.alarmWindowStart - 45, end = healthEngine.alarmWindowEnd + 15
        return !(minute >= start && minute <= end)
    }

    /// Why a backlog did not drain, at most every 10 min. 10-25 a backlog sat for hours and nothing said why.
    private func logDrainSkip(_ reason: String) {
        guard historyBacklogPending, Date().timeIntervalSince(lastDrainSkipLog) > 10 * 60 else { return }
        lastDrainSkipLog = Date()
        supabase.pushDebugLog(key: "history_drain_skipped", value: "reason=\(reason) backlog=1")
    }

    /// The covered minutes load while live pulse still runs. With the pulse off and nothing arriving over
    /// Bluetooth, iOS froze the app in that wait 13 times in 45 days, 4 to 9 min each.
    private func pauseLiveAndDownload(gapStart: Date? = nil, chunkRecords: Int? = nil) {
        // Rows still uploading are not in the covered set yet and would be stored twice.
        guard !historyUploadInFlight else { return }
        Task { [weak self] in
            guard let self else { return }
            // As deep as the finalizer accepts (14 days), or stored minutes would upload again.
            let covered = await self.supabase.fetchMinutesWithData(
                since: Date().addingTimeInterval(-self.historyAcceptDepth), until: Date())
            self.bleQueue.async {
                guard let covered else {
                    self.supabase.pushDebugLog(key: "history_drain_skipped", value: "reason=covered_minutes_failed backlog=\(self.historyBacklogPending ? 1 : 0)")
                    return
                }
                let wait = HistoryTurn.waitBeforeStop(sinceLiveStart: Date().timeIntervalSince(self.liveResumedAt))
                self.bleQueue.asyncAfter(deadline: .now() + wait) { [weak self] in
                    guard let self, !self.isDownloadingHistory, !self.historyUploadInFlight, !LiveWorkout.isOn,
                          let p = self.peripheral, let c = self.cmdToStrap else { return }
                    p.writeValue(WhoopProtocol.stopHRPacket(), for: c, type: .withResponse)
                    self.bleQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        guard let self, !self.isDownloadingHistory else { return }
                        self.startHistoryDownload(overrideGapStart: gapStart, chunkRecords: chunkRecords, covered: covered)
                    }
                }
            }
        }
    }

    /// A command sent into a running download leaves the strap silent until the timeout: one "I'm awake" tap
    /// cost 9 min of sync. So the chunk ends here, live pulse comes back and the rest follows as backlog.
    private func endHistoryChunk(reason: String) {
        bleQueue.async { [weak self] in
            guard let self, self.isDownloadingHistory, !self.isManualBackfillMode else { return }
            self.supabase.pushDebugLog(key: "history_chunk_pause", value: "trigger=auto-reconnect reason=\(reason) batch=\(self.historyBatchCount) records=\(self.historyBuffer.count) trim=0")
            if let p = self.peripheral, let c = self.cmdToStrap {
                p.writeValue(WhoopProtocol.abortHistoricalTransmitsPacket(), for: c, type: .withResponse)
            }
            self.historyBacklogPending = true
            self.historySyncTimer?.cancel(); self.historySyncTimer = nil
            self.finishHistoryDownload()
        }
    }

    /// Watchdog tick (bleQueue, every 30 s while streaming), and 12 s after a chunk has uploaded.
    private func considerHistoryDrain() {
        let backlog = historyBacklogPending
        // a drain turns live heart rate off; during a workout the strap keeps the rows until it is over
        guard !LiveWorkout.isOn else { logDrainSkip("live_workout"); return }
        guard !isDownloadingHistory, !historyUploadInFlight, peripheral != nil, cmdToStrap != nil, backlog || historyDrainDue,
              Date().timeIntervalSince(liveResumedAt) >= HistoryTurn.liveSeconds(sleeping: false),
              Date().timeIntervalSince(lastDrainAttempt) > (backlog ? 60 : 10 * 60) else { return }
        guard Date().timeIntervalSince(historyUploadFailedAt) > 15 * 60 else { logDrainSkip("upload_failed_recently"); return }
        guard Date().timeIntervalSince(lastDataReceived) < 60 else { logDrainSkip("no_live_data"); return }
        // Before the server round trip: inside the alarm window that was one request a minute for an hour.
        guard historyDrainAllowed(sleeping: false) else { logDrainSkip("alarm_window"); return }
        lastDrainAttempt = Date()
        Task { [weak self] in
            guard let self else { return }
            // Every ack trims the strap for good, so never drain while the server can't take the rows
            // (away from home the edge firewall can hide it). The strap keeps them until it answers.
            guard await self.supabase.fetchSyncCursor(before: Date()) != nil else {
                self.supabase.pushDebugLog(key: "history_drain_skipped", value: "reason=server_unreachable")
                return
            }
            let sleeping = await MainActor.run { self.healthEngine.sleepDetected }
            self.bleQueue.async {
                // Asleep, a backlog still drains, but live HR gets 5 min between chunks for the night's staging.
                let allowed = backlog
                    ? self.historyDrainAllowed(sleeping: false) && Date().timeIntervalSince(self.liveResumedAt) >= HistoryTurn.liveSeconds(sleeping: sleeping)
                    : self.historyDrainAllowed(sleeping: sleeping)
                guard !self.isDownloadingHistory, !self.historyUploadInFlight, allowed, !LiveWorkout.isOn,
                      self.peripheral != nil, self.cmdToStrap != nil else {
                    self.logDrainSkip(allowed ? "busy" : (backlog && self.historyDrainAllowed(sleeping: false) ? "live_turn" : "alarm_window"))
                    return
                }
                let at = UserDefaults.standard.double(forKey: self.historyDrainedKey)
                let mins = at > 0 ? Int((Date().timeIntervalSince1970 - at) / 60) : -1
                self.supabase.pushDebugLog(key: "history_drain_start", value: "reason=\(backlog ? "backlog" : "periodic") mins_since_drained=\(mins)")
                // A chunk keeps live HR off for about 50 s; asleep, a third of the size keeps the night staged.
                self.pauseLiveAndDownload(chunkRecords: sleeping ? 1000 : self.historyChunkRecords)
            }
        }
    }

    func disconnect() {
        StrapWatchdog.shared.disarm()
        reconnectTimer?.invalidate()
        pushTimer?.invalidate()
        connectTimeout?.invalidate()
        if let p = peripheral {
            if let char = cmdToStrap {
                p.writeValue(WhoopProtocol.stopHRPacket(), for: char, type: .withResponse)
            }
            centralManager.cancelPeripheralConnection(p)
        }
        DispatchQueue.main.async {
            self.connectionState = .disconnected
            self.stopSilentAudio()
        }
        log("Disconnected manually")
    }

    // MARK: - Connection Sequence

    private func runConnectionSequence() {
        guard let char = cmdToStrap, let p = peripheral else { return }

        // v138: anchor "when did this connection start?" at the top of the
        // sequence. The gap-check scopes the server cursor to rows older than
        // this, so handshake-window packets (stamped now() by the DB) can't
        // poison the staleness read. Captured by value into the +4.5s closure.
        let sequenceStart = Date()
        sequenceStartedAt = sequenceStart
        let owedFrom = UserDefaults.standard.double(forKey: gapCheckFromKey)
        let connectStart = owedFrom > 0 ? Date(timeIntervalSince1970: owedFrom) : sequenceStart
        UserDefaults.standard.set(connectStart.timeIntervalSince1970, forKey: gapCheckFromKey)

        // Read before live pulse starts, since every live row moves it.
        let localLastSync = getLastSyncTimestamp()

        // The pulse comes back first on every connect; the handshake below runs beside it. Behind the handshake
        // and the download it took 37 s (median of 215 reconnects), and a third of the links died before one beat.
        let workout = LiveWorkout.isOn
        if workout { startRealtimeStreaming() } else { startLivePulse() }

        log("Step 1: Requesting battery...")
        p.writeValue(WhoopProtocol.batteryPacket(), for: char, type: .withResponse)

        if !workout || !clockSyncedThisLaunch {
            bleQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("Step 2: Requesting clock...")
                p.writeValue(WhoopProtocol.clockPacket(), for: c, type: .withResponse)
            }

            clockReadsThisConnection = 0
            bleQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("Step 3: Syncing strap clock to real time...")
                for pkt in WhoopProtocol.setClockPackets() {
                    p.writeValue(pkt, for: c, type: .withResponse)
                }
                self.clockSyncedThisLaunch = true
            }

            bleQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.clockPacket(), for: c, type: .withResponse)
            }
        }

        if !workout {
            bleQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("Step 4: Requesting device status...")
                p.writeValue(WhoopProtocol.helloHarvardPacket(), for: c, type: .withResponse)
            }

            bleQueue.asyncAfter(deadline: .now() + 3.5) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("Step 4b: Listing available haptic patterns...")
                p.writeValue(WhoopProtocol.listHapticsPacket(), for: c, type: .withResponse)
            }

            bleQueue.asyncAfter(deadline: .now() + 3.9) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.getDataRangePacket(), for: c, type: .withResponse)
            }
        }

        // After Step 4/4b: when CMD 35 + haptic list landed after CMD 22, 130 of 139 syncs froze after ~5 packets.
        bleQueue.asyncAfter(deadline: .now() + 4.5) { [weak self] in
            guard let self, let _ = self.peripheral, let _ = self.cmdToStrap,
                  self.sequenceStartedAt == sequenceStart else { return }

            // Asked again after the hello at 3.0 s, which can drop the strap's notify state, and before the
            // server answers, so an offline phone still shows a pulse.
            if !workout { self.startRealtimeStreaming() }

            // v138: SERVER-AUTHORITATIVE + FAIL-SAFE gap detection.
            //
            // Invariant: "every gap is permanent UNTIL the server PROVES recent
            // data." We skip backfill ONLY when the server can show a live
            // whoop_ble sample, captured BEFORE this connection, that is <=1 min
            // old. Every other path — no proof, first sync, cursor fetch failed —
            // downloads the strap buffer. The download is minute-deduped against
            // realtime_health (fetchMinutesWithData) and pushes real strap
            // timestamps, so an unnecessary re-download is cheap and idempotent,
            // while a silent SKIP is the exact regression that bit us on May 7 /
            // May 21 / Jun 13. Over-fetch beats under-fetch, always.
            //
            // The cursor is scoped to recorded_at < connectStart (handshake
            // packets get stamped now() and would otherwise look like fresh data).
            // The local UserDefaults timestamp is NO LONGER in the decision — it
            // is kept only in the shadow log as an audit of the old logic.
            let deviceId = self.peripheral?.identifier.uuidString ?? "unknown"
            let localGapMin = Int(Date().timeIntervalSince(localLastSync) / 60)
            // Strap holds ~72h; on any "we can't prove freshness" path we pull the
            // whole buffer and let minute-dedup discard what's already covered.
            let fullBufferStart = Date().addingTimeInterval(-72 * 3600)

            Task { [weak self] in
                guard let self else { return }
                let cursor = await self.supabase.fetchSyncCursor(before: connectStart)
                let serverMins = cursor?.minutesSinceLast
                let (sleeping, appActive) = await MainActor.run {
                    (self.healthEngine.sleepDetected, UIApplication.shared.applicationState == .active)
                }
                let drainNow = self.historyDrainDue && self.historyDrainAllowed(sleeping: sleeping)
                let downloadFirst = !workout && HistoryTurn.downloadsFirst(
                    sleeping: sleeping, appActive: appActive, outsideAlarmWindow: self.historyDrainAllowed(sleeping: false))

                // Resolve the authoritative decision + the backfill start boundary.
                let usedSource: String
                let willDownload: Bool
                let gapMinutes: Int
                let gapStart: Date
                if let cursor, let mins = serverMins, let lastAt = cursor.lastRecordedAt {
                    // Server PROVED a pre-connect live sample. Skip only if fresh.
                    usedSource = drainNow && mins <= 1 ? "server_drain_due" : "server"
                    gapMinutes = Int(mins)
                    willDownload = mins > 1 || drainNow
                    gapStart = lastAt
                } else if cursor != nil {
                    // Fetched OK but no live rows before connect = genuine first
                    // sync (or strap offline past retention). Pull the full buffer.
                    usedSource = "server_first_sync"
                    gapMinutes = Int(Date().timeIntervalSince(fullBufferStart) / 60)
                    willDownload = true
                    gapStart = fullBufferStart
                } else {
                    // FAIL-SAFE: cursor fetch failed (offline / captive wifi / 5xx —
                    // the exact 6am-reconnect scenario). NEVER silently skip.
                    usedSource = "cursor_unavailable_failsafe"
                    gapMinutes = Int(Date().timeIntervalSince(fullBufferStart) / 60)
                    willDownload = true
                    gapStart = fullBufferStart
                }

                // Shadow audit: would the legacy local-timestamp logic have skipped
                // here? A `disagree` with client=skip is precisely the silent miss
                // the old code shipped — surfaced now instead of swallowed.
                let clientDecision = localGapMin > 1 ? "download" : "skip"
                let serverDecision = willDownload ? "download" : "skip"
                let agree = clientDecision == serverDecision
                self.supabase.pushDebugLog(
                    key: "history_sync_shadow",
                    value: "agree=\(agree) used=\(usedSource) client=\(clientDecision) server=\(serverDecision) "
                         + "client_gap_min=\(localGapMin) server_mins=\(serverMins.map{ String(format: "%.1f", $0) } ?? "nil") "
                         + "device_id=\(deviceId.prefix(8))"
                )
                self.supabase.pushDebugLog(
                    key: "history_sync_gap_check",
                    value: "decision=\(willDownload ? "download" : "skip") gap_min=\(gapMinutes) source=\(usedSource) gap_start=\(Int(gapStart.timeIntervalSince1970))"
                )

                self.bleQueue.async { [weak self] in
                    guard let self else { return }
                    // Noted before looking at the link, which may be gone again by now.
                    if willDownload { self.historyBacklogPending = true }
                    if self.sequenceStartedAt == sequenceStart { UserDefaults.standard.removeObject(forKey: self.gapCheckFromKey) }
                    guard willDownload else {
                        self.log("No gap (\(usedSource), \(gapMinutes) min)")
                        return
                    }
                    guard self.peripheral != nil, self.cmdToStrap != nil, self.sequenceStartedAt == sequenceStart else { return }
                    if downloadFirst {
                        self.log("GAP/BACKFILL (\(usedSource)): \(gapMinutes) min — downloading history")
                        self.pauseLiveAndDownload(gapStart: gapStart)
                    } else {
                        self.log("GAP/BACKFILL (\(usedSource)): \(gapMinutes) min — live pulse first, history next")
                    }
                }
            }
        }
    }

    /// Pulse and upload only, before the handshake has run.
    private func startLivePulse() {
        guard let p = peripheral, let c = cmdToStrap else { return }
        p.writeValue(WhoopProtocol.startHRPacket(), for: c, type: .withResponse)
        liveResumedAt = Date()
        DispatchQueue.main.async { self.connectionState = .streaming }
        startPushTimer()
    }

    private func startRealtimeStreaming() {
        guard let p = peripheral, let c = cmdToStrap else { return }
        p.writeValue(WhoopProtocol.startHRPacket(), for: c, type: .withResponse)
        liveResumedAt = Date()
        DispatchQueue.main.async {
            self.connectionState = .streaming
            // Reset per-session packet counters so the diagnostics card shows
            // current streaming activity, not all-time totals.
            self.packetTypeCounts.removeAll()
            self.packetTypeLastSeen.removeAll()
            self.sessionStartedAt = Date()
        }
        startPushTimer()
        startWatchdog()
        // v97: Removed premature saveLastSyncTimestamp() here. Entering streaming
        // state ≠ data has flowed. If the strap reconnected but disconnected
        // before any HR row arrived, this used to save "now" as last-sync,
        // which then made the next reconnect's gap-check see no gap and skip
        // backfill entirely. Real save points: line 3626 (every data tick) and
        // line 1826 (on actual disconnect). May 7 silent backfill miss → fixed.
        log("STREAMING - HR data active!")

        if !LiveWorkout.isOn {
            bleQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v66: Requesting firmware version (CMD 7)")
                p.writeValue(WhoopProtocol.firmwareVersionPacket(), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v66: Requesting extended battery (CMD 98)")
                p.writeValue(WhoopProtocol.extendedBatteryPacket(), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v66: Requesting body location (CMD 84)")
                p.writeValue(WhoopProtocol.bodyLocationPacket(), for: c, type: .withResponse)
            }
        }
        // v108 — raw capture is OFF unless raw_imu_capture_enabled is set. Since v105
        // (09-21) 106+81 in the working order made the strap flash 1917/1921-byte
        // IMU records instead of 73/93-byte HR records: ~20x the size, a history
        // backlog that sat a constant 35 h behind, and nights that never came back.
        // The official app only enables 106/108 for its live view and sends 0 after.
        if rawCaptureEnabled {
            // v101 — corrected raw-stream enable sequence. CMD 81's payload is a u32
            // duration in ms (the strap's own cmd-81 response echoes a ms counter);
            // v100's [0x01] asked for one millisecond of data, hence months of
            // imu_samples_this_session: 0. Order per on-device RE: optical enables
            // (107/108, two-byte like 106) → 81 with a real window → 106.
            rawArmGeneration += 1
            let armGen = rawArmGeneration
            bleQueue.asyncAfter(deadline: .now() + 2.6) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v101: ENABLE_OPTICAL_DATA [1,1] (CMD 107)")
                p.writeValue(WhoopProtocol.enableOpticalDataPacket(enable: true), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v101: TOGGLE_OPTICAL_MODE [1,1] (CMD 108)")
                p.writeValue(WhoopProtocol.toggleOpticalModePacket(enable: true), for: c, type: .withResponse)
            }
            // v105 — order corrected to the on-device-verified recovery recipe in the
            // wearable RE doc (§8): ENABLE_OPTICAL_DATA -> TOGGLE_OPTICAL_MODE ->
            // TOGGLE_IMU_MODE -> START_RAW_DATA. v101 put 81 before 106, which is the
            // one ordering the doc never observed working. 106 is the actual GEN_4
            // enable; 81 is the WhoopLabs timed-capture window on top of it.
            bleQueue.asyncAfter(deadline: .now() + 3.6) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                self.log("v105: TOGGLE_IMU [0x01,0x01] (CMD 106)")
                p.writeValue(WhoopProtocol.toggleIMUPacket(enable: true), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 4.2) { [weak self] in
                guard let self else { return }
                self.armRawStream(generation: armGen)
                self.supabase.pushWhoopEvent(type: "imu_enable_sent", data: ["seq": "107[1,1]->108[1,1]->106[1,1]->81[u32 600000ms]", "version": "v105"])
            }
        } else if !LiveWorkout.isOn {
            rawArmGeneration += 1   // kills any re-arm chain from an earlier connect
            bleQueue.asyncAfter(deadline: .now() + 2.6) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.stopRawDataPacket(), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.toggleIMUPacket(enable: false), for: c, type: .withResponse)
            }
            bleQueue.asyncAfter(deadline: .now() + 3.4) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.toggleOpticalModePacket(enable: false), for: c, type: .withResponse)
                self.supabase.pushWhoopEvent(type: "raw_capture_off_sent", data: ["seq": "82[1]->106[1,0]->108[1,0]", "version": "v108"])
            }
        }

        // v105 — probes 132 / 124 / 139 retired. They have returned the same constant
        // on every connect for months (132 -> 0001010000, 124 and 139 -> 0a03000000)
        // and the RE doc marks the labrador builders as dead code the official app
        // never instantiates. All they did was write three rows per reconnect into
        // whoop_events and crowd out the events worth reading.
        // v101 — the v68 probe copies of 107/108/81 are gone: they are now part
        // of the real enable sequence above, with the corrected payloads.

        // v100 — the cmd-106 payload fuzz and the 81/107/108 reorder probe are
        // retired. The firmware told us the answer for months ("unsupported
        // revision/option"): it wants a 2-byte payload, sent above. Fuzzing now
        // only pollutes whoop_events and the strap's console ring buffer, which we
        // want clean to read its own wear/sleep detector lines.

        // Silence detector — if no type-51 or type-43 arrives in the next 30s, log it.
        // Helps diagnose whether commands enabled the stream or not.
        bleQueue.asyncAfter(deadline: .now() + 35.0) { [weak self] in
            guard let self else { return }
            self.supabase.pushWhoopEvent(
                type: "stream_enable_checkpoint",
                data: [
                    "imu_samples_this_session": self.imuSampleCount,
                    "debug_packets_captured": self.debugPacketsThisSession,
                    // v105 — the answer to "is the strap sending type-43 at all",
                    // which no previous checkpoint could distinguish from "we
                    // received it and failed to parse it".
                    "packet_kinds": self.packetKindCounts,
                    "code_version": BuildInfo.codeVersion,
                    "note": "packet_kinds is every type/cmd seen this connection"
                ]
            )
        }

        // v68 — kick off the CMD sweep 15s after streaming starts.
        // Every response lands in whoop_events; every resulting packet (if any)
        // lands in whoop_packet_debug. Mining ground for untested signals.
        runCommandSweep()

        // v69 — payload-variant scan 60s after connect. CMD 131/107/41 returned
        // status 0 on their initial probe — try different payloads to see which
        // (if any) unlock additional data flow.
        runPayloadVariantScan()
    }

    // MARK: - History Download (Gap Sync)

    // Store gap boundaries for timestamp distribution
    private var gapStartTime: Date = Date()
    private var gapEndTime: Date = Date()

    // MARK: - Manual 72h Backfill

    /// User-triggered from Settings. Pre-fetches the set of minutes already
    /// covered in realtime_health for the last 72h, then re-requests history
    /// from the strap. Records arriving in handleHistoryData are appended to
    /// historyBuffer as usual; the branch in finishHistoryDownload uses
    /// real strap timestamps + dedups against the existing minute set, then
    /// uploads via SupabaseClient.pushBackfillBatch.
    ///
    /// Safe to call when already streaming — strap will pause to dump history
    /// then resume. Caller should not invoke a second time while one is in
    /// flight (UI button disables itself via manualBackfillState).
    /// Send the strap's ERASE_HISTORY command (0x19) to wipe its internal flash
    /// buffer, then auto-kick a fresh 72h backfill once the strap has had a few
    /// seconds to process the erase.
    ///
    /// WHY THIS EXISTS: the strap can get stuck re-serving a dead ancient buffer
    /// region (off-wrist HR 1-7 from weeks ago). Every history request then returns
    /// out-of-range garbage and the drain never reaches "now" → 0 backfills for
    /// days. ERASE is the only documented escape (bWanShiTong RE). Destructive +
    /// irreversible, but that backlog is worthless off-wrist data so nothing real
    /// is lost. Live streaming is unaffected (live data never comes from the
    /// buffer). Manual-trigger only — never automatic.
    func flushHistoryBuffer() {
        guard let p = peripheral, let c = cmdToStrap, p.state == .connected else {
            DispatchQueue.main.async {
                self.historyFlushState = "failed"
                self.historyFlushResult = "Strap not connected — connect first."
            }
            return
        }

        DispatchQueue.main.async {
            self.historyFlushState = "erasing"
            self.historyFlushResult = ""
        }

        bleQueue.async { [weak self] in
            guard let self else { return }
            p.writeValue(WhoopProtocol.eraseHistoryPacket(), for: c, type: .withResponse)
            self.evt("history_erase_sent", "cmd=0x19 trigger=manual-flush")
            self.log("\u{26A0}\u{FE0F} ERASE_HISTORY (0x19) sent — wiping strap flash buffer")

            DispatchQueue.main.async {
                self.historyFlushState = "done"
                self.historyFlushResult = "Buffer wiped. Pulling fresh history in 5s…"
            }

            // Give the strap time to process the erase before re-dumping, then
            // auto-run the standard 72h backfill from a now-clean buffer.
            self.bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                DispatchQueue.main.async { self.manualBackfill72h() }
            }
        }
    }

    /// v137 — automatic sibling of flushHistoryBuffer(). Fired by the stuck-cursor
    /// detector in finishHistoryWithDedup (NOT the manual button). Sends ERASE 0x19
    /// to wipe the wedged buffer, then kicks a clean 72h pull once the strap settles
    /// so the read-cursor resets and the NEXT real gap drains correctly. No manual
    /// flush UI state — this is silent self-healing. Cooldown enforced by the caller.
    private func autoEraseStuckHistory() {
        bleQueue.async { [weak self] in
            guard let self else { return }
            guard let p = self.peripheral, let c = self.cmdToStrap, p.state == .connected else {
                self.log("autoEraseStuckHistory: strap not connected — skipping erase")
                return
            }
            p.writeValue(WhoopProtocol.eraseHistoryPacket(), for: c, type: .withResponse)
            self.evt("history_erase_sent", "cmd=0x19 trigger=auto-stuck-cursor")
            self.log("\u{26A0}\u{FE0F} ERASE_HISTORY (0x19) sent automatically — wiping wedged buffer")
            self.bleQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                DispatchQueue.main.async { self.manualBackfill72h() }
            }
        }
    }

    func manualBackfill72h() {
        guard !isManualBackfillMode else {
            log("manualBackfill72h: already in progress — ignoring")
            return
        }
        guard let p = peripheral, let c = cmdToStrap else {
            DispatchQueue.main.async {
                self.manualBackfillState = "failed"
                self.manualBackfillResult = "Strap not connected — connect first."
            }
            return
        }

        isManualBackfillMode = true
        manualBackfillWindowEnd = Date()
        manualBackfillWindowStart = Date().addingTimeInterval(-72 * 3600)

        DispatchQueue.main.async {
            self.manualBackfillState = "querying"
            self.manualBackfillProgress = "Checking existing data…"
            self.manualBackfillResult = ""
        }

        self.supabase.pushDebugLog(key: "history_sync_request_sent", value: "trigger=manual-72h start=\(manualBackfillWindowStart.timeIntervalSince1970) end=\(manualBackfillWindowEnd.timeIntervalSince1970)")

        Task { [weak self] in
            guard let self else { return }
            // 1. Fetch the set of minutes already covered
            // v115: the dedup set must span the finalizer's whole accept window, or a re-run re-inserts
            // records 3 to 14 days old (pushBackfillBatch is a plain insert).
            let existing = await self.supabase.fetchMinutesWithData(
                since: Date().addingTimeInterval(-self.historyAcceptDepth),
                until: self.manualBackfillWindowEnd
            )
            guard let existing else {
                self.isManualBackfillMode = false
                DispatchQueue.main.async {
                    self.manualBackfillState = "failed"
                    self.manualBackfillResult = "Couldn't reach the server. Try again when you're online."
                    self.manualBackfillProgress = ""
                }
                return
            }
            self.manualBackfillExistingMinutes = existing
            let floor = Int(self.manualBackfillWindowStart.timeIntervalSince1970)
            let gapsMinutes = (72 * 60) - existing.filter { $0 >= floor }.count
            self.log("manualBackfill: \(existing.count) minutes have data, \(gapsMinutes) minutes are gaps to fill")
            self.supabase.pushDebugLog(key: "history_sync_dedup_set", value: "trigger=manual-72h minutes_with_data=\(existing.count) gaps_to_fill=\(gapsMinutes)")

            DispatchQueue.main.async {
                self.manualBackfillState = "requesting"
                self.manualBackfillProgress = "Asking strap for buffered history (\(gapsMinutes) min of gaps)…"
            }

            // 2. Trigger a fresh history request. finishHistoryDownload routes
            //    into finishHistoryWithDedup which handles both auto + manual
            //    via the isManualBackfillMode flag.
            self.bleQueue.async {
                self.isDownloadingHistory = true
                DispatchQueue.main.async { self.isHistorySyncing = true }
                self.historyBuffer.removeAll()
                self.carriedHistory = self.loadPendingHistory()
                self.historyBatchCount = 0
                self.historyNoHRAcks = 0
                self.historyV25ThisChunk = 0
                self.gapStartTime = self.manualBackfillWindowStart
                self.gapEndTime = self.manualBackfillWindowEnd

                // 120s timeout — if strap is silent, finish gracefully
                self.armHistorySyncTimeout(trigger: "manual-72h")

                // v113 — preamble-ordered request (CMD 7→35→10→22) replaces the bare
                // CMD 22 that raced the hello handshake on firmware 41.x.
                self.sendHistoryRequestWithPreamble(p, c, trigger: "manual-72h")
            }
        }
    }

    /// v114 — REVERTED the v113 preamble. Live logs proved it was a REGRESSION:
    /// the re-sent helloHarvard (CMD 35) mid-session caused the strap to accept the
    /// request (sent batch START) then go SILENT — zero data packets, no END marker
    /// — until the 120s timeout. The pre-v113 bare CMD 22 at least cycled 68
    /// START/END batches. Theory: re-sending hello resets the strap's GATT notify
    /// state, so every notification after START is lost. runConnectionSequence
    /// already sends the 7→35→10 handshake ONCE at connect — that is the correct
    /// place; we must NOT re-send it per history request. So this now sends the bare
    /// history request (the known-cycling baseline) and just resets the raw-capture
    /// counter. Name kept to avoid churning the two call sites.
    private func sendHistoryRequestWithPreamble(_ p: CBPeripheral, _ c: CBCharacteristic, trigger: String) {
        historyRawCaptureCount = 0
        p.writeValue(WhoopProtocol.requestHistoryPacket(), for: c, type: .withResponse)
        supabase.pushDebugLog(key: "history_request_sent_bare", value: "trigger=\(trigger) v114 bare-cmd22 (preamble reverted)")
        log("History request (bare CMD 22) sent [\(trigger)] — waiting for strap…")
    }

    private func startHistoryDownload(overrideGapStart: Date?, chunkRecords: Int?, covered: Set<Int>) {
        drainChunkRecords = chunkRecords ?? historyChunkRecords
        guard let p = peripheral, let c = cmdToStrap else {
            log("History download skipped — no peripheral/char")
            return
        }

        // Record gap boundaries — used for both timestamp validation
        // and as the dedup window when fetching existing minutes.
        // v137: prefer the server-derived gap start (last MAX(recorded_at)) when the
        // caller resolved one; the local timestamp is the offline fallback only.
        gapStartTime = overrideGapStart ?? getLastSyncTimestamp()
        gapEndTime = Date()
        let gapMinutes = Int(gapEndTime.timeIntervalSince(gapStartTime) / 60)
        log("Gap: \(gapMinutes) min (\(gapStartTime) → \(gapEndTime))")

        isDownloadingHistory = true
        stdHRSeen = false
        StrapWatchdog.shared.note("Then the app started downloading strap history, which pauses live heart rate.")
        DispatchQueue.main.async { self.isHistorySyncing = true }
        historyBuffer.removeAll()
        carriedHistory = loadPendingHistory()
        historyBatchCount = 0
        historyNoHRAcks = 0
        historyV25ThisChunk = 0

        DispatchQueue.main.async {
            self.connectionState = .syncing
            self.historySyncCount = 0
            self.historySyncProgress = "Requesting history..."
        }

        // Shared with the manual flow; isManualBackfillMode is false here, so the finalizer treats it as auto.
        manualBackfillExistingMinutes = covered
        supabase.pushDebugLog(key: "history_sync_dedup_set", value: "trigger=auto-reconnect minutes_with_data=\(covered.count) gap_min=\(gapMinutes)")
        supabase.pushDebugLog(key: "history_sync_request_sent", value: "trigger=auto-reconnect gap_min=\(gapMinutes) start=\(gapStartTime.timeIntervalSince1970) end=\(gapEndTime.timeIntervalSince1970)")
        armHistorySyncTimeout(trigger: "auto-reconnect")
        sendHistoryRequestWithPreamble(p, c, trigger: "auto-reconnect")
    }

    /// One-shot stall watchdog, on bleQueue rather than the main runloop.
    /// A main-runloop Timer is frozen while the app is suspended, so a background
    /// sync that stalled never finalized — and since startRealtimeStreaming() is
    /// only reached from the finalizer, live HR was lost for the whole connection.
    private func armHistorySyncTimeout(trigger: String) {
        historySyncTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        let stall = HistoryTurn.stallSeconds(batches: historyBatchCount)
        timer.schedule(deadline: .now() + stall)
        timer.setEventHandler { [weak self] in
            guard let self, self.isDownloadingHistory else { return }
            self.log("History download TIMEOUT after \(Int(stall))s [\(trigger)] — \(self.historyBuffer.count) records received")
            // With nothing moved the 45 min drain asks again later.
            self.historyBacklogPending = HistoryTurn.keepsBacklogAfterStall(batches: self.historyBatchCount)
            self.supabase.pushDebugLog(
                key: "history_sync_timeout",
                value: "trigger=\(trigger) records_buffered=\(self.historyBuffer.count) batches=\(self.historyBatchCount)"
            )
            self.finishHistoryDownload()
        }
        historySyncTimer = timer
        timer.resume()
    }

    /// Finish history download: dedup against existing minute-buckets, upload
    /// records with their REAL strap-embedded timestamps. Same finalizer for
    /// both auto-reconnect and manual-72h paths — branches on isManualBackfillMode
    /// only for UI state updates.
    private func finishHistoryDownload() {
        isDownloadingHistory = false
        DispatchQueue.main.async { self.isHistorySyncing = false }

        let trigger = isManualBackfillMode ? "manual-72h" : "auto-reconnect"
        supabase.pushDebugLog(key: "history_sync_complete", value: "trigger=\(trigger) records=\(historyBuffer.count) batches=\(historyBatchCount)")

        // Manual UI: jump to "parsing" state immediately
        if isManualBackfillMode {
            DispatchQueue.main.async {
                self.manualBackfillState = "parsing"
                self.manualBackfillProgress = "Strap returned \(self.historyBuffer.count) records, deduping…"
            }
        }

        // Resume live streaming immediately so we don't leave the strap idle
        // while the upload async-runs in the background.
        bleQueue.async { self.startRealtimeStreaming() }
        finishHistoryWithDedup(trigger: trigger)
        bleQueue.async {
            self.uploadV25Outbox()
            self.uploadRecordOutbox()
        }
    }

    /// Shared finalizer for both auto-reconnect and manual-72h paths.
    /// Uses real strap timestamps + dedups against pre-fetched minute set.
    private func finishHistoryWithDedup(trigger: String) {
        historyUploadInFlight = true
        let recordsFromStrap = carriedHistory + historyBuffer
        historyBuffer.removeAll()
        carriedHistory = []
        savePendingHistory(recordsFromStrap)
        let pendingGen = pendingHistoryGen
        let windowStart = isManualBackfillMode ? manualBackfillWindowStart : gapStartTime
        let windowEnd = isManualBackfillMode ? manualBackfillWindowEnd : gapEndTime
        let existingMinutes = manualBackfillExistingMinutes

        Task { [weak self] in
            guard let self else { return }
            defer {
                self.bleQueue.async {
                    self.historyUploadInFlight = false
                    guard self.historyBacklogPending else {
                        // 10 min or more came back: scores on screen are older than the data now.
                        if self.historyUploadedSinceDrain >= 600 {
                            DispatchQueue.main.async { NotificationCenter.default.post(name: .strapHistoryCaughtUp, object: nil) }
                        }
                        self.historyUploadedSinceDrain = 0
                        return
                    }
                    self.bleQueue.asyncAfter(deadline: .now() + HistoryTurn.liveSeconds(sleeping: false)) { [weak self] in
                        self?.considerHistoryDrain()
                    }
                }
            }

            let nowUnix = Int(Date().timeIntervalSince1970)
            // The accept window is the strap's whole ring depth, NOT the gap window.
            // The strap serves from its oldest unacked record (~72h back) while the
            // gap window is usually only minutes wide, so matching the two rejected
            // 100% of records by construction — 756 syncs since 2026-05-07 produced
            // 5 uploads. gapStartTime still decides WHETHER to sync; it must never
            // filter records. Novelty is the dedup set's job, and that is idempotent.
            let acceptDepth = self.historyAcceptDepth
            let minUnix = Int(Date().addingTimeInterval(-acceptDepth).timeIntervalSince1970)
            let maxUnix = nowUnix + 60
            let gapDesc = "gap=[\(Int(windowStart.timeIntervalSince1970))..\(Int(windowEnd.timeIntervalSince1970))]"

            var dedupedRecords: [(timestamp: Date, hr: UInt8, rrIntervals: [UInt16], hrv: Double)] = []
            var sleepReplayPairs: [(hr: Int, time: Date)] = []
            var skippedAlreadyCovered = 0
            var skippedOutOfRange = 0
            var skippedZeroHR = 0
            var oorNewestTs = 0   // v137: newest out-of-range ts — if even this is ancient, the cursor is stuck
            var oorMaxHR = 0      // highest HR among rejected records — a real pulse here means the buffer is NOT dead
            // v104 diagnostic: capture the first N out-of-range timestamps so
            // we can see what the strap is actually returning. The May 21
            // manual-72h push returned 9 records, all out-of-range, with no
            // visibility into why. This logs samples (not all — bounded) so
            // the next reproduce surfaces strap-clock drift / wrong epoch /
            // empty buffer noise unambiguously.
            var oorSamples: [String] = []
            let oorSampleCap = 8
            var acceptedSeconds = Set<Int>()

            for r in recordsFromStrap {
                let ts = Int(r.timestamp)
                guard ts >= minUnix && ts <= maxUnix else {
                    if ts > 0 && ts < 4_102_444_800 && ts > oorNewestTs { oorNewestTs = ts }
                    if Int(r.heartRate) > oorMaxHR { oorMaxHR = Int(r.heartRate) }
                    if oorSamples.count < oorSampleCap {
                        // hr=NN ts=UNIX (ISO) — compact, parseable in bridge_logs
                        let isoStr: String = {
                            if ts > 0 && ts < 4_102_444_800 { // < year 2100
                                let f = ISO8601DateFormatter()
                                return f.string(from: Date(timeIntervalSince1970: TimeInterval(ts)))
                            }
                            return "invalid"
                        }()
                        oorSamples.append("hr=\(r.heartRate) ts=\(ts) iso=\(isoStr)")
                    }
                    skippedOutOfRange += 1
                    continue
                }
                // Type-47 arrives in two layouts. The 93-byte cmd=5 variant carries a
                // real HR at byte 14; the 73-byte cmd=0 variant does not, and byte 14
                // there reads 1-7. `heartRate > 0` admitted both, which is why 690 of
                // 785 backfilled rows landed with HR under 20. Only a physiological
                // pulse gets through now.
                guard r.heartRate >= 25 && r.heartRate <= 220 else {
                    skippedZeroHR += 1
                    continue
                }
                let minute = (ts / 60) * 60
                if existingMinutes.contains(minute) {
                    skippedAlreadyCovered += 1
                    continue
                }
                // 7 days to 10-25: 5.5 % of backfill rows were the same second twice from one upload.
                guard acceptedSeconds.insert(ts).inserted else { continue }
                let recordedAt = Date(timeIntervalSince1970: TimeInterval(ts))
                let rmssd: Double = {
                    let rrs = r.rrIntervals.map { Double($0) }
                    guard rrs.count >= 2 else { return 0 }
                    let diffs = zip(rrs, rrs.dropFirst()).map { abs($0 - $1) }
                    let meanSqDiff = diffs.map { $0 * $0 }.reduce(0, +) / Double(diffs.count)
                    return meanSqDiff > 0 ? meanSqDiff.squareRoot() : 0
                }()
                dedupedRecords.append((recordedAt, r.heartRate, r.rrIntervals, rmssd))
                // v115: the accept window is 14 days now; days-old records must not land in tonight's stages.
                if r.heartRate > 30, recordedAt >= Date().addingTimeInterval(-16 * 3600) {
                    sleepReplayPairs.append((Int(r.heartRate), recordedAt))
                }
            }

            self.supabase.pushDebugLog(key: "history_sync_dedup_result", value: "trigger=\(trigger) to_upload=\(dedupedRecords.count) already_covered=\(skippedAlreadyCovered) out_of_range=\(skippedOutOfRange) zero_hr=\(skippedZeroHR) total_from_strap=\(recordsFromStrap.count)")
            self.log("Dedup [\(trigger)]: \(dedupedRecords.count) to upload, \(skippedAlreadyCovered) already covered, \(skippedOutOfRange) out of window, \(skippedZeroHR) zero-HR (of \(recordsFromStrap.count))")
            // v104 diagnostic: dump out-of-range samples + window so we can
            // diagnose the empty/garbage buffer mystery (May 21 manual backfill).
            if !oorSamples.isEmpty {
                let windowDesc = "accept=[\(minUnix)..\(maxUnix)] \(gapDesc) now=\(nowUnix)"
                self.supabase.pushDebugLog(
                    key: "history_sync_oor_samples",
                    value: "trigger=\(trigger) \(windowDesc) count=\(skippedOutOfRange) oor_max_hr=\(oorMaxHR) samples=[\(oorSamples.joined(separator: " | "))]"
                )
            }

            // v137 — AUTO CURSOR-RESET (the permanent fix for the 4×-recurring
            // phone-death gap). The strap can wedge its history read-cursor on a dead
            // ancient buffer region (off-wrist HR ~6 from weeks ago) and replay it on
            // every request → 100% out-of-range, 0 backfilled, forever. Manual ERASE
            // was the only escape. Detect the unambiguous signature — a big storm of
            // out-of-range records whose NEWEST sample is still >24h before the
            // requested window (i.e. the strap is serving ancient data, not "no data")
            // — and fire ERASE 0x19 automatically so the next sync drains clean.
            // Auto-reconnect only + 6h cooldown so a wedged strap can never loop-erase.
            // v171 — hard safety condition added: oorMaxHR < 25. This erase fired on
            // 2026-07-31 13:04 against a buffer holding real HR 92-96 from Jul 28 and
            // destroyed it, because the old narrow accept window made
            // skippedOutOfRange >= 100 permanently true. A real pulse among the
            // rejected records means the buffer is live, not wedged — never erase it.
            if trigger == "auto-reconnect",
               recordsFromStrap.count >= 100,
               dedupedRecords.isEmpty,
               skippedAlreadyCovered == 0,
               skippedOutOfRange >= 100,
               oorMaxHR < 25,
               oorNewestTs > 0,
               oorNewestTs < minUnix - 86_400 {
                let sinceLastErase = Date().timeIntervalSince(self.lastAutoHistoryErase)
                let staleDays = (minUnix - oorNewestTs) / 86_400
                if sinceLastErase > 6 * 3600 {
                    self.lastAutoHistoryErase = Date()
                    UserDefaults.standard.set(self.lastAutoHistoryErase.timeIntervalSince1970, forKey: "lucid_last_auto_history_erase")
                    let newestIso = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: TimeInterval(oorNewestTs)))
                    self.supabase.pushDebugLog(
                        key: "history_auto_erase_triggered",
                        value: "trigger=auto-stuck-cursor total=\(recordsFromStrap.count) out_of_range=\(skippedOutOfRange) newest_served=\(oorNewestTs) newest_iso=\(newestIso) window_start=\(minUnix) stale_days=\(staleDays)"
                    )
                    self.log("\u{1F500} Stuck history cursor detected (newest served \(newestIso), \(staleDays)d stale) — auto-firing ERASE 0x19")
                    self.autoEraseStuckHistory()
                } else {
                    self.supabase.pushDebugLog(
                        key: "history_auto_erase_skipped_cooldown",
                        value: "trigger=auto-stuck-cursor stale_days=\(staleDays) mins_since_last_erase=\(Int(sinceLastErase / 60))"
                    )
                }
            }

            if self.isManualBackfillMode {
                DispatchQueue.main.async {
                    self.manualBackfillState = "uploading"
                    self.manualBackfillProgress = "Uploading \(dedupedRecords.count) new records…"
                }
            }

            guard !dedupedRecords.isEmpty else {
                self.clearPendingHistory(ifGen: pendingGen)
                if self.isManualBackfillMode {
                    DispatchQueue.main.async {
                        self.manualBackfillState = "done"
                        self.manualBackfillResult = recordsFromStrap.isEmpty
                            ? "Strap buffer was empty — nothing to backfill."
                            : "All \(recordsFromStrap.count) strap records were already covered or outside the window."
                        self.manualBackfillProgress = ""
                    }
                    self.isManualBackfillMode = false
                }
                self.manualBackfillExistingMinutes = []
                // Do NOT advance the cursor here — nothing was uploaded. Saving it on
                // a zero-upload sync walked the offline fail-safe forward past data
                // that had never landed, so the gap became invisible.
                return
            }

            let result = await self.supabase.pushBackfillBatch(records: dedupedRecords)
            self.bleQueue.async { self.historyUploadedSinceDrain += result.uploaded }
            if result.failed == 0 { self.clearPendingHistory(ifGen: pendingGen) } else { self.bleQueue.async { self.historyUploadFailedAt = Date() } }
            self.supabase.pushDebugLog(key: "history_sync_upload_result", value: "trigger=\(trigger) uploaded=\(result.uploaded) failed=\(result.failed)")

            // Replay successfully-uploaded readings through sleep detection so
            // sleep_start/stages get retroactively corrected for any sleep window
            // that was in the gap (works for both auto-reconnect and manual paths).
            sleepReplayPairs.sort { $0.time < $1.time }
            // Only a gap that reaches now says anything about now. 10-25 a chunk from 02:00 was replayed at
            // 13:49, the engine decided he was still asleep, and that flag held the rest of the night on the strap.
            if let newest = sleepReplayPairs.last?.time, Date().timeIntervalSince(newest) < 10 * 60 {
                self.log("Replaying \(sleepReplayPairs.count) gap readings for sleep analysis")
                self.healthEngine.replayGapForSleep(readings: sleepReplayPairs)
            }

            if self.isManualBackfillMode {
                DispatchQueue.main.async {
                    if result.failed > 0 && result.uploaded == 0 {
                        self.manualBackfillState = "failed"
                        self.manualBackfillResult = "Upload failed (\(result.failed) records). Retry?"
                    } else {
                        self.manualBackfillState = "done"
                        let coveredMin = result.uploaded / 60
                        self.manualBackfillResult = "Backfilled \(result.uploaded) records (~\(coveredMin) min) into your gaps." +
                            (result.failed > 0 ? " \(result.failed) chunks failed." : "")
                    }
                    self.manualBackfillProgress = ""
                }
                self.isManualBackfillMode = false
            }
            self.manualBackfillExistingMinutes = []
            // Only advance the cursor once rows have actually landed.
            if result.uploaded > 0 { self.saveLastSyncTimestamp() }
        }
    }

    private func handleHistoryData(_ packet: WhoopPacket) {
        guard isDownloadingHistory else { return }

        // v113 — capture ground-truth bytes for the first 40 history packets per
        // sync (shared budget with the unknown-type branch). Firmware 41.x appears
        // to dump 93-byte decode_5c sensor packets (15 IEEE floats, HR NOT cooked
        // in-packet) instead of the old ~24-byte <LHLB> HR records our parser
        // assumes — so parseHistoricalRecord reads byte[14] (float data on a 93B
        // packet) → ~0 → filtered at the hr>0 check below → 0 records buffered.
        // Log size + seq (version discriminator) + the byte the parser treats as
        // HR + the parse outcome so the next build fixes the layout with zero
        // guessing. Pure diagnostic — behaviour below is unchanged.
        if historyRawCaptureCount < 4 {
            historyRawCaptureCount += 1
            let d = packet.data
            let s = d.startIndex
            let hex = d.prefix(96).map { String(format: "%02x", $0) }.joined()
            let hrByte14 = d.count >= 15 ? Int(d[s + 14]) : -1
            let parsed = WhoopProtocol.parseHistoricalRecord(data: d)
            let outcome = parsed == nil ? "nil" : "hr=\(parsed!.heartRate) rr=\(parsed!.rrIntervals.count)"
            supabase.pushDebugLog(
                key: "history_raw_packet",
                value: "n=\(historyRawCaptureCount) type=\(packet.type) seq=\(packet.seq) cmd=\(packet.cmd) len=\(d.count) hrByte14=\(hrByte14) parse=\(outcome) hex=\(hex)"
            )
        }

        // v117: a v25 record has no heart-rate byte (byte 14 reads 1-7); it holds the pulse waveform.
        if packet.seq == 25 && packet.data.count == 73 {
            captureV25(packet.data)
            return
        }
        if StrapRecordFile.isRecord(version: packet.seq, count: packet.data.count) {
            historyRecordBytes.append(packet.data)
        }

        // Parse the record — we only need HR and RR values
        // Timestamps will be distributed evenly across the gap later
        if let reading = WhoopProtocol.parseHistoricalRecord(data: packet.data) {
            if reading.heartRate > 0 {
                historyBuffer.append(reading)
                let count = historyBuffer.count
                if count % 500 == 0 {
                    DispatchQueue.main.async {
                        self.historySyncCount = count
                        self.historySyncProgress = "Downloaded \(count) readings..."
                    }
                    log("History: \(count) records buffered")
                }
            }
        }
    }

    private func handleHistoryMetadata(_ packet: WhoopPacket) {
        guard isDownloadingHistory else { return }
        let trigger = isManualBackfillMode ? "manual-72h" : "auto-reconnect"

        switch packet.cmd {
        case 1: // META_HISTORY_START
            historyBatchCount += 1
            historyBatchStartTotal = historyBuffer.count
            historyBatchKinds.removeAll()
            StrapWatchdog.shared.historyAlive()
            // Idle, not total: 7 syncs since 09-27 were cut off at 120 s with 9-20 batches still flowing.
            armHistorySyncTimeout(trigger: trigger)
            log("History batch \(historyBatchCount) started")
            if historyBatchCount <= 3 || historyBatchCount % 20 == 0 {
                supabase.pushDebugLog(key: "history_sync_batch_start", value: "trigger=\(trigger) batch=\(historyBatchCount) running_total=\(historyBuffer.count)")
            }

        case 2: // META_HISTORY_END — ack and request next batch
            // v113 — trim-offset fix + diagnostic. parseHistoryMetadata reads trim
            // at data[8:12] (<LHHL, unk=2B). But the record parser — whose HR@14 the
            // firmware-41 research confirms correct — implies the shared header is
            // unix4+subsec2+unk4 (10 bytes), so trim belongs at [10:14]. A wrong
            // trim froze at 655360 across 68 batches → strap re-sent batch 1 forever
            // → 0 records. We now ACK with [10:14] and log BOTH candidates so one
            // real sync proves which offset the firmware actually uses.
            let d = packet.data
            let s = d.startIndex
            let metaHex = d.prefix(32).map { String(format: "%02x", $0) }.joined()
            let trim8: UInt32? = d.count >= 12
                ? (UInt32(d[s+8]) | (UInt32(d[s+9]) << 8) | (UInt32(d[s+10]) << 16) | (UInt32(d[s+11]) << 24))
                : nil
            let trim10: UInt32? = d.count >= 14
                ? (UInt32(d[s+10]) | (UInt32(d[s+11]) << 8) | (UInt32(d[s+12]) << 16) | (UInt32(d[s+13]) << 24))
                : nil
            let wrap10: UInt32 = trim10 != nil && d.count >= 18
                ? (UInt32(d[s+14]) | (UInt32(d[s+15]) << 8) | (UInt32(d[s+16]) << 16) | (UInt32(d[s+17]) << 24))
                : 0
            let t8str = trim8.map { "\($0)" } ?? "nil"
            let t10str = trim10.map { "\($0)" } ?? "nil"
            if historyBatchCount <= 3 || historyBatchCount % 20 == 0 {
                supabase.pushDebugLog(key: "history_meta_raw", value: "trigger=\(trigger) batch=\(historyBatchCount) len=\(d.count) hex=\(metaHex) trim_at8=\(t8str) trim_at10=\(t10str)")
            }
            // v106 — the ack is a DESTRUCTIVE TRIM: it advances the strap's read
            // pointer past everything the batch covered. Until now it was sent
            // unconditionally, so every empty sync since 2026-09-20 17:00 trimmed a
            // window it had received nothing from — eleven of them, each logging
            // ack_trim with running_total=0. A batch that delivered no records is
            // aborted instead (CMD 20, read-only), so nothing can be thrown away
            // that we never got.
            persistV25()
            persistRecords()
            let deliveredThisBatch = historyBuffer.count - historyBatchStartTotal
            let packetsThisBatch = historyBatchKinds.values.reduce(0, +)
            let kinds = historyBatchKinds.sorted { $0.key < $1.key }.map { "t\($0.key):\($0.value)" }.joined(separator: ",")
            // v116: the strap re-serves a page until it is acked, and everything newer waits behind it.
            // From 10-06 21:10 it re-served one page of 53 console logs from 10-01 on every connect, the
            // app refused it for holding no heart rate, and no night after that could ever come back.
            // The guard only has a point when NOTHING arrived (lost notifications). A page that arrived
            // in full is acked whatever it holds; its console logs and events are already uploaded above.
            let emptyTrim = (trim10 ?? trim8).map { Int($0) }
            let ud = UserDefaults.standard
            let sameEmptyTrim = emptyTrim != nil && (ud.object(forKey: "history_empty_abort_trim") as? Int) == emptyTrim
            let emptyAborts = sameEmptyTrim ? ud.integer(forKey: "history_empty_abort_count") + 1 : 1
            let alarmWindowOpen = !historyDrainAllowed(sleeping: false)
            if alarmWindowOpen || historyBuffer.count + historyV25ThisChunk >= drainChunkRecords {
                // Chunk boundary, or the smart-alarm window opened: this batch is NOT acked, so the strap
                // keeps it and re-serves it next time; what is buffered uploads now, live HR resumes, and the
                // watchdog starts the next chunk once the upload has finished (after the window for an alarm).
                let reason = alarmWindowOpen ? "alarm_window" : "chunk"
                supabase.pushDebugLog(key: "history_chunk_pause", value: "trigger=\(trigger) reason=\(reason) batch=\(historyBatchCount) records=\(historyBuffer.count) trim=\(trim10 ?? trim8 ?? 0)")
                if let p = peripheral, let c = cmdToStrap {
                    p.writeValue(WhoopProtocol.abortHistoricalTransmitsPacket(), for: c, type: .withResponse)
                }
                if !alarmWindowOpen { lastDrainAttempt = .distantPast }
                historyBacklogPending = true
                historySyncTimer?.cancel(); historySyncTimer = nil
                finishHistoryDownload()
            } else if deliveredThisBatch == 0 && packetsThisBatch > 0, let trim = trim10 ?? trim8 {
                historyNoHRAcks += 1
                if historyNoHRAcks <= 3 || historyNoHRAcks % 50 == 0 {
                    supabase.pushDebugLog(key: "history_nohr_batch_ack", value: "trigger=\(trigger) batch=\(historyBatchCount) trim=\(trim) kinds=\(kinds) nohr_acks=\(historyNoHRAcks)")
                }
                ud.removeObject(forKey: "history_empty_abort_trim")
                ud.removeObject(forKey: "history_empty_abort_count")
                StrapWatchdog.shared.historyAlive()
                armHistorySyncTimeout(trigger: trigger)
                if let p = peripheral, let c = cmdToStrap {
                    p.writeValue(WhoopProtocol.historyAckPacket(trim: trim, wrap: wrap10), for: c, type: .withResponse)
                }
            } else if deliveredThisBatch == 0 && historyBuffer.isEmpty, let wedged = trim10 ?? trim8, emptyAborts >= 3 {
                log("History batch \(historyBatchCount) EMPTY at trim \(wedged) for the \(emptyAborts)th time — acking to unwedge")
                supabase.pushDebugLog(key: "history_unwedge_ack", value: "trigger=\(trigger) batch=\(historyBatchCount) trim=\(wedged) empty_aborts=\(emptyAborts)")
                ud.removeObject(forKey: "history_empty_abort_trim")
                ud.removeObject(forKey: "history_empty_abort_count")
                if let p = peripheral, let c = cmdToStrap {
                    p.writeValue(WhoopProtocol.historyAckPacket(trim: wedged, wrap: wrap10), for: c, type: .withResponse)
                }
            } else if deliveredThisBatch == 0 && historyBuffer.isEmpty {
                ud.set(emptyTrim, forKey: "history_empty_abort_trim")
                ud.set(emptyAborts, forKey: "history_empty_abort_count")
                log("History batch \(historyBatchCount) ended EMPTY — aborting instead of trimming")
                supabase.pushDebugLog(key: "history_sync_batch_empty_abort", value: "trigger=\(trigger) batch=\(historyBatchCount) would_have_trimmed=\(trim10 ?? trim8 ?? 0) kinds=\(kinds.isEmpty ? "none" : kinds)")
                if let p = peripheral, let c = cmdToStrap {
                    p.writeValue(WhoopProtocol.abortHistoricalTransmitsPacket(), for: c, type: .withResponse)
                }
                historyBacklogPending = false
                historySyncTimer?.cancel(); historySyncTimer = nil
                finishHistoryDownload()
            } else if let trim = trim10 ?? trim8 {
                log("History batch \(historyBatchCount) ended (trim10=\(t10str) trim8=\(t8str)), ACKing with \(trim)...")
                supabase.pushDebugLog(key: "history_sync_batch_end", value: "trigger=\(trigger) batch=\(historyBatchCount) ack_trim=\(trim) delivered=\(deliveredThisBatch) running_total=\(historyBuffer.count)")
                ud.removeObject(forKey: "history_empty_abort_count")
                savePendingHistory(carriedHistory + historyBuffer)
                if let p = peripheral, let c = cmdToStrap {
                    p.writeValue(WhoopProtocol.historyAckPacket(trim: trim, wrap: wrap10), for: c, type: .withResponse)
                }
            } else {
                log("History batch end — couldn't parse metadata (len=\(d.count))")
                supabase.pushDebugLog(key: "history_sync_batch_end_unparsed", value: "trigger=\(trigger) batch=\(historyBatchCount) hex=\(metaHex)")
            }

        case 3: // META_HISTORY_COMPLETE — all done!
            log("HISTORY COMPLETE! \(historyBuffer.count) total records across \(historyBatchCount) batches")
            historySyncTimer?.cancel(); historySyncTimer = nil
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: historyDrainedKey)
            historyBacklogPending = false
            supabase.pushDebugLog(key: "history_drained", value: "trigger=\(trigger) batches=\(historyBatchCount) records=\(historyBuffer.count) nohr_acks=\(historyNoHRAcks)")

            DispatchQueue.main.async {
                self.historySyncProgress = "Processing \(self.historyBuffer.count) records..."
            }

            finishHistoryDownload()

        default:
            log("History metadata: unknown cmd \(packet.cmd)")
            supabase.pushDebugLog(key: "history_sync_metadata_unknown", value: "trigger=\(trigger) cmd=\(packet.cmd)")
        }
    }

    // MARK: - Last Sync Timestamp

    private func saveLastSyncTimestamp() {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastSyncKey)
    }

    private func getLastSyncTimestamp() -> Date {
        let ts = UserDefaults.standard.double(forKey: lastSyncKey)
        if ts > 0 {
            return Date(timeIntervalSince1970: ts)
        }
        // No previous sync — return 24h ago to trigger a full download
        return Date().addingTimeInterval(-86400)
    }

    // MARK: - Haptics (Default-Deny Central Gate)

    @Published var availablePatterns: [UInt8] = []
    @Published var lastHapticResult: String = ""

    static var napWakeHapticEnabled: Bool {
        UserDefaults.standard.object(forKey: napWakeHapticEnabledKey) as? Bool ?? true
    }

    func listHapticPatterns() {
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot list patterns — not connected")
            return
        }
        log("Requesting haptic patterns (CMD 80)...")
        p.writeValue(WhoopProtocol.listHapticsPacket(), for: c, type: .withResponse)
    }

    private var hapticStopTimer: DispatchWorkItem?

    @discardableResult
    private func writeStrapHaptic(
        patternId: UInt8,
        loops: UInt8? = nil,
        reason: StrapHapticReason,
        explicitlyAllowed: Bool = false,
        caller: String = #function
    ) -> Bool {
        guard StrapHapticGate.decide(
            reason: reason,
            allowNapWake: Self.napWakeHapticEnabled,
            allowPartnerTouch: explicitlyAllowed,
            allowTapConfirm: explicitlyAllowed,
            allowPresetTest: explicitlyAllowed,
            allowHeartTest: explicitlyAllowed
        ), let packet = StrapHapticGate.packet(reason: reason, patternId: patternId, loops: loops) else {
            log("HAPTIC BLOCKED: reason=\(reason.rawValue) pattern=\(patternId) caller=\(caller)")
            evt("haptic_blocked", "reason=\(reason.rawValue) pattern=\(patternId) caller=\(caller)")
            return false
        }
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot run haptics — not connected (reason=\(reason.rawValue))")
            return false
        }
        log("HAPTIC SENT: reason=\(reason.rawValue) pattern=\(patternId) loops=\(loops.map(String.init) ?? "strap default") (CMD 79)")
        p.writeValue(packet, for: c, type: .withResponse)
        endHistoryChunk(reason: "strap_buzz")
        return true
    }

    func runHapticPattern(_ patternId: UInt8, reason: StrapHapticReason = .debugTest, caller: String = #function) {
        guard writeStrapHaptic(patternId: patternId, reason: reason, caller: caller) else { return }
        hapticStopTimer?.cancel()
        let stopWork = DispatchWorkItem { [weak self] in
            self?.log("Haptic safety timeout — force-stopping")
            self?.forceStopHaptics()
        }
        hapticStopTimer = stopWork
        bleQueue.asyncAfter(deadline: .now() + 2.0, execute: stopWork)
    }

    func stopHaptics() {
        forceStopHaptics()
    }

    func sendHapticRaw(_ patternId: UInt8, reason: StrapHapticReason = .debugTest, caller: String = #function) {
        _ = writeStrapHaptic(patternId: patternId, reason: reason, caller: caller)
    }

    /// The second and third stop command follow 0.1 and 0.2 s after the first. They must not hit a buzz that starts meanwhile.
    private func dropWaitingStops() {
        partnerTouchLock.lock()
        let items = stopHapticWorkItems
        stopHapticWorkItems.removeAll()
        partnerTouchLock.unlock()
        items.forEach { $0.cancel() }
    }

    internal func forceStopHaptics() {
        hapticStopTimer?.cancel()
        hapticStopTimer = nil
        dropWaitingStops()
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot stop haptics — not connected")
            return
        }
        log("Force-stopping haptics (CMD 122 x3, zero CMD 79)...")
        let packets = WhoopProtocol.stopHapticsBurstPackets()
        for (idx, pkt) in packets.enumerated() {
            if idx == 0 {
                p.writeValue(pkt, for: c, type: .withResponse)
            } else {
                let item = DispatchWorkItem { [weak self] in
                    guard let self, let p2 = self.peripheral, let c2 = self.cmdToStrap else { return }
                    p2.writeValue(pkt, for: c2, type: .withResponse)
                }
                partnerTouchLock.lock()
                stopHapticWorkItems.append(item)
                partnerTouchLock.unlock()
                bleQueue.asyncAfter(deadline: .now() + Double(idx) * 0.1, execute: item)
            }
        }
        endHistoryChunk(reason: "stop_buzz")
    }

    // MARK: - LED / Optical Experiments (SpO2 research)
    // CMD 107 = ENABLE_OPTICAL_DATA, CMD 108 = TOGGLE_OPTICAL_MODE
    // SpO2 response format is undocumented — activate and capture raw packets to decode.
    // All unknown packet types are logged to Supabase when optical mode is active.

    @Published var ledTestResult: String = ""
    @Published var opticalModeActive: Bool = false
    @Published var capturedOpticalPackets: [[String]] = []  // [type_hex, cmd_hex, data_hex]

    /// Enable optical LEDs for SpO2 measurement.
    /// Sends CMD 107 (enable) then CMD 108 (toggle on).
    /// Unknown response packets are automatically captured and logged to Supabase for decoding.
    func enableOpticalCapture() {
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot enable optical — not connected")
            return
        }
        log("OPTICAL: enabling data capture (CMD 107 + 108)...")
        // CMD 107 = ENABLE_OPTICAL_DATA
        let enable107 = WhoopProtocol.buildPacket(
            type: PacketType.command,
            cmd: WhoopCommand.enableOpticalData,
            data: Data([0x01])
        )
        p.writeValue(enable107, for: c, type: .withResponse)
        // CMD 108 = TOGGLE_OPTICAL_MODE (on)
        bleQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self, let p = self.peripheral, let c = self.cmdToStrap else { return }
            p.writeValue(WhoopProtocol.toggleOpticalPacket(mode: 1), for: c, type: .withResponse)
            DispatchQueue.main.async { self.opticalModeActive = true }
            self.log("OPTICAL: mode toggled ON — watching for SpO2 packets on data characteristic...")
            // Auto-disable after 60s (single on-demand measurement)
            self.bleQueue.asyncAfter(deadline: .now() + 60) { self.disableOpticalCapture() }
        }
    }

    func disableOpticalCapture() {
        guard let p = peripheral, let c = cmdToStrap else { return }
        p.writeValue(WhoopProtocol.toggleOpticalPacket(mode: 0), for: c, type: .withResponse)
        DispatchQueue.main.async { self.opticalModeActive = false }
        log("OPTICAL: mode toggled OFF")
        // Push captured packets to Supabase for analysis if any were collected
        if !capturedOpticalPackets.isEmpty {
            let summary = capturedOpticalPackets.prefix(10).map { "\($0[0]):\($0[1]) \($0[2])" }.joined(separator: "\n")
            supabase.pushDebugLog(key: "OPTICAL_CAPTURE", value: "Captured \(capturedOpticalPackets.count) unknown packets:\n\(summary)")
            log("OPTICAL: pushed \(capturedOpticalPackets.count) captured packets to Supabase")
            DispatchQueue.main.async { self.capturedOpticalPackets.removeAll() }
        }
    }

    /// Called from packet handler for any unknown packet type when optical mode is active
    func captureOpticalPacket(type: UInt8, cmd: UInt8, data: Data) {
        guard opticalModeActive else { return }
        let entry = [
            String(format: "0x%02X", type),
            String(format: "0x%02X", cmd),
            data.prefix(16).map { String(format: "%02X", $0) }.joined(separator: " ")
        ]
        DispatchQueue.main.async { self.capturedOpticalPackets.append(entry) }
        log("OPTICAL packet: type=\(entry[0]) cmd=\(entry[1]) data=[\(entry[2])]")
    }

    func testOpticalMode(_ mode: UInt8) {
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot test LED — not connected")
            return
        }
        log("Testing optical mode \(mode) (CMD 108)...")
        p.writeValue(WhoopProtocol.toggleOpticalPacket(mode: mode), for: c, type: .withResponse)
    }

    func testIMU(_ enable: Bool) {
        guard let p = peripheral, let c = cmdToStrap else {
            log("Cannot toggle IMU — not connected")
            return
        }
        if enable {
            // v101 — arm a real raw window (u32 duration ms) before the 2-byte toggle.
            log("IMU ON: START_RAW_DATA 600000 ms (CMD 81) then TOGGLE_IMU [0x01,0x01] (CMD 106)...")
            rawArmGeneration += 1
            armRawStream(generation: rawArmGeneration)
            bleQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                guard let self, let p = self.peripheral, let c = self.cmdToStrap else { return }
                p.writeValue(WhoopProtocol.toggleIMUPacket(enable: true), for: c, type: .withResponse)
            }
        } else {
            log("IMU OFF: TOGGLE_IMU [0x01,0x00] (CMD 106)...")
            rawArmGeneration += 1   // kill the re-arm chain
            p.writeValue(WhoopProtocol.toggleIMUPacket(enable: false), for: c, type: .withResponse)
        }
    }

    /// v101 — open the strap's raw-data window (CMD 81, u32 duration ms) and keep
    /// it open: the producer stops when the window expires, so re-arm every 8 min
    /// with a 10-min window while connected. The generation counter kills stale
    /// chains across reconnects and explicit IMU-off.
    /// v105 — re-arms the raw window, and re-sends the optical + IMU enables with it.
    /// The RE doc records a saturation latch that silently kills the whole raw
    /// optical+IMU stream mid-session; the only observed recovery is re-sending the
    /// full sequence (no reboot). v101 re-sent CMD 81 alone, which cannot clear it.
    private func armRawStream(generation: Int) {
        guard generation == rawArmGeneration, let p = peripheral, let c = cmdToStrap else { return }
        log("v105: re-enable raw stream (107 -> 108 -> 106 -> 81), re-arm in 8 min")
        p.writeValue(WhoopProtocol.enableOpticalDataPacket(enable: true), for: c, type: .withResponse)
        bleQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, generation == self.rawArmGeneration,
                  let p = self.peripheral, let c = self.cmdToStrap else { return }
            p.writeValue(WhoopProtocol.toggleOpticalModePacket(enable: true), for: c, type: .withResponse)
        }
        bleQueue.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, generation == self.rawArmGeneration,
                  let p = self.peripheral, let c = self.cmdToStrap else { return }
            p.writeValue(WhoopProtocol.toggleIMUPacket(enable: true), for: c, type: .withResponse)
        }
        bleQueue.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, generation == self.rawArmGeneration,
                  let p = self.peripheral, let c = self.cmdToStrap else { return }
            let before = self.rawDataOnAt
            p.writeValue(WhoopProtocol.startRawDataPacket(durationMs: 600_000), for: c, type: .withResponse)
            // v106 — if the u32 form does not produce RAW_DATA_ON within 3 s, send the
            // one-byte form v100 used. Exactly one RAW_DATA_ON exists in five months of
            // logs and it came from the one-byte form; the u32 has never produced one.
            self.bleQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                guard let self, generation == self.rawArmGeneration,
                      let p = self.peripheral, let c = self.cmdToStrap else { return }
                if self.rawDataOnAt == before {
                    p.writeValue(WhoopProtocol.startRawDataLegacyPacket(), for: c, type: .withResponse)
                    self.bleQueue.asyncAfter(deadline: .now() + 3.0) { [weak self] in
                        guard let self else { return }
                        self.supabase.pushWhoopEvent(type: "raw_enable_probe", data: [
                            "u32_worked": false,
                            "legacy_worked": self.rawDataOnAt != before,
                            "code_version": BuildInfo.codeVersion
                        ])
                    }
                } else {
                    self.supabase.pushWhoopEvent(type: "raw_enable_probe", data: [
                        "u32_worked": true, "legacy_worked": false,
                        "code_version": BuildInfo.codeVersion
                    ])
                }
            }
        }
        bleQueue.asyncAfter(deadline: .now() + 480) { [weak self] in
            self?.armRawStream(generation: generation)
        }
    }

    // MARK: - Supabase Push

    private func startPushTimer() {
        DispatchQueue.main.async {
            self.pushTimer?.invalidate()
            self.pushTimer = Timer.scheduledTimer(withTimeInterval: self.pushInterval, repeats: true) { [weak self] _ in
                self?.flushReadings()
            }
        }
    }

    /// v235 — every 30s while readings flow, ask whether the desktop bridge is live and retune the
    /// cadence when the effective interval changes. Rides the flush (timer AND BLE wake path) because
    /// the main-runloop timer is frozen on a backgrounded phone. MUST be called on bleQueue.
    private func pollHFBAutoLiveIfDue() {
        guard Date().timeIntervalSince(lastAutoLivePoll) >= 30 else { return }
        lastAutoLivePoll = Date()
        Task { [weak self] in
            guard let live = await ExperimentalFeaturesService.shared.fetchHFBDesktopLive() else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let d = UserDefaults.standard
                guard d.bool(forKey: Self.hfbAutoLiveKey) != live else { return }
                let before = self.pushInterval
                d.set(live, forKey: Self.hfbAutoLiveKey)
                guard self.pushInterval != before else { return }
                self.log("HFB auto: desktop bridge \(live ? "live" : "gone") → pushInterval \(self.pushInterval)s")
                // Same restart as the toggle observer, but skip a timer a disconnect already killed.
                if self.pushTimer?.isValid == true {
                    self.startPushTimer()
                }
            }
        }
    }

    private var deviceInfoUploaded = false

    private func uploadDeviceInfo() {
        guard !deviceInfoUploaded, !deviceInfo.isEmpty else { return }
        deviceInfoUploaded = true
        let info = deviceInfo
        let summary = info.map { "\($0.key): \($0.value)" }.sorted().joined(separator: "\n")
        log("Uploading device info to Supabase...")
        supabase.pushDebugLog(key: "device_info", value: summary)
    }

    /// Thin entry point. Funnels the snapshot-and-clear onto the serial bleQueue.
    /// v141 — flush is now triggered from TWO places: the main-runloop pushTimer
    /// AND opportunistically from the BLE wake path (didUpdateValueFor). Routing
    /// both through bleQueue means they can't race on pendingReadings (lost
    /// readings / double-send). This also fixes a pre-existing race: the old timer
    /// flushed on the main thread while appends ran on bleQueue.
    private func flushReadings() {
        bleQueue.async { [weak self] in self?.flushReadingsOnQueue() }
    }

    /// MUST be called on bleQueue. Snapshot pendingReadings, clear, and push.
    private func flushReadingsOnQueue() {
        guard !pendingReadings.isEmpty else { return }
        pollHFBAutoLiveIfDue()
        lastFlush = Date()
        let batch = pendingReadings
        pendingReadings.removeAll()

        let latestHR = batch.last.map { Int($0.heartRate) } ?? heartRate
        let allRR = batch.flatMap { $0.rrIntervals.map { Double($0) } }
        let rmssd = healthEngine.currentRMSSD

        // v98 — only attach IMU if we have a recent reading (within last 60s).
        // Stale IMU = strap was off-wrist or BLE bouncing — sending stale values
        // would mislead the wake-up detector.
        let imuFresh = Date().timeIntervalSince(lastImuUpdate) < 60
        let accelToSend = imuFresh ? lastAccelMagMg : 0
        let moveToSend = imuFresh ? lastMovementScore : 0

        supabase.pushReading(
            hr: latestHR,
            rr: allRR.map { Int($0) },
            hrv: rmssd,
            battery: battery,
            respiratoryRate: healthEngine.respiratoryRate,
            sleepStage: healthEngine.currentSleepStage.rawValue,
            readiness: healthEngine.readiness.rawValue,
            skinTemp: skinTemperature,
            sdnn: healthEngine.sdnn,
            pnn50: healthEngine.pnn50,
            dfaAlpha1: healthEngine.dfaAlpha1,
            cognitiveCapacity: healthEngine.cognitiveCapacity,
            cognitiveLabel: healthEngine.cognitiveLabel,
            illnessRisk: healthEngine.illnessRisk,
            accelMagMg: accelToSend,
            movementScore: moveToSend
        )
        DispatchQueue.main.async { self.lastSync = Date() }

        // Periodic daily metrics upsert (every 30 min of readings)
        // Ensures Supabase has latest scores even if wake-up detection doesn't fire
        if readingsToday > 0 && readingsToday % 180 == 0 {  // 180 readings × 10s = 30 min
            let he = healthEngine
            // Only write a real resting HR after sleep has ended for the day.
            // If sleep hasn't ended yet (e.g. periodic upsert fires at midnight while
            // user is still awake), fall back to the stored baseline to avoid writing
            // an elevated active HR as today's resting HR.
            let avgHR: Int
            if he.sleepEndTime != nil {
                avgHR = he.sleepingMinHR > 0 ? Int(he.sleepingMinHR) :
                    he.recentHR.isEmpty ? Int(he.baselineRHR) :
                    Int(he.recentHR.suffix(30).reduce(0, +) / Double(min(he.recentHR.count, 30)))
            } else {
                avgHR = Int(he.baselineRHR)  // no sleep yet today — use historical baseline
            }
            supabase.upsertDailyMetrics(
                restingHR: avgHR,
                hrvAvg: he.currentRMSSD,
                sleepHours: he.runningSleepHours,
                deepMin: Int(he.stageMinutes[.deep] ?? 0),
                remMin: Int(he.stageMinutes[.rem] ?? 0),
                lightMin: Int(he.stageMinutes[.light] ?? 0),
                sleepStart: he.sleepStartTime,
                sleepEnd: he.sleepEndTime,
                recoveryScore: he.recoveryScore,
                strainScore: he.strainScore,
                respiratoryRate: he.respiratoryRate,
                bodyBattery: he.bodyBattery,
                sdnnAvg: he.sdnn,
                pnn50Avg: he.pnn50,
                dfaAlpha1Avg: he.dfaAlpha1,
                cognitiveCapacity: he.cognitiveCapacity,
                cognitiveLabel: he.cognitiveLabel,
                illnessRisk: he.illnessRisk,
                illnessAlert: he.illnessAlert,
                trainingMonotony: he.trainingMonotony,
                trainingStrain: he.trainingStrain,
                acwr: he.trainingLoadRatio,
                skinTemp: skinTemperature,
                awakeMin: Int(he.stageMinutes[.awake] ?? 0),
                readinessLevel: he.readiness.rawValue,
                readinessScore: he.cognitiveCapacity,
                strainPhysical: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    return round(he.strainScore * (high / total) * 10) / 10
                }(),
                strainStress: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    let physFrac = high / total
                    let dfaFrac = he.dfaAlpha1 > 0 ? max(0.0, min(0.5, (1.5 - he.dfaAlpha1) / 1.5)) : 0.2
                    let sPhysical = he.strainScore * physFrac
                    let sAutonomic = he.strainScore * dfaFrac * (1.0 - physFrac)
                    return round(max(0.0, he.strainScore - sPhysical - sAutonomic) * 10) / 10
                }(),
                strainAutonomic: {
                    let total = max(1.0, he.zoneMinutesSafe.map(Double.init).reduce(0, +))
                    let high = Double(he.zoneMinutesSafe[2]) + Double(he.zoneMinutesSafe[3]) + Double(he.zoneMinutesSafe[4])
                    let physFrac = high / total
                    let dfaFrac = he.dfaAlpha1 > 0 ? max(0.0, min(0.5, (1.5 - he.dfaAlpha1) / 1.5)) : 0.2
                    return round(he.strainScore * dfaFrac * (1.0 - physFrac) * 10) / 10
                }(),
                hrr1: Double(he.lastHRR1),
                hrr2: Double(he.lastHRR2)
            )
        }
    }

    // MARK: - Auto-Reconnect (AGGRESSIVE — never gives up)

    private func immediateReconnect(to peripheral: CBPeripheral, minimalOptions: Bool = false) {
        log("IMMEDIATE RECONNECT — requesting persistent connection...")
        connectionInitiated = false
        cmdToStrap = nil

        // Do not pass CBConnectPeripheralOptionEnableAutoReconnect: iOS 26/27 rejects it with
        // CBError.invalidParameters on unpaired custom GATT peripherals; CoreBluetooth connect() + state restoration already persists indefinitely.
        if minimalOptions {
            centralManager.connect(peripheral, options: nil)
        } else {
            let options: [String: Any] = [
                CBConnectPeripheralOptionNotifyOnConnectionKey: true,
                CBConnectPeripheralOptionNotifyOnDisconnectionKey: true,
                CBConnectPeripheralOptionNotifyOnNotificationKey: true
            ]
            centralManager.connect(peripheral, options: options)
        }
        DispatchQueue.main.async {
            if self.connectionState != .connecting {
                self.connectionState = .connecting
            }
        }
    }

    private func scheduleReconnect() {
        guard connectionState != .connected && connectionState != .streaming && connectionState != .syncing else { return }
        DispatchQueue.main.async { self.connectionState = .disconnected }
        log("Will scan again in 5s...")
        DispatchQueue.main.async {
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: false) { [weak self] _ in
                self?.startScanning()
            }
        }
    }

    // MARK: - Save/Load peripheral identifier for reconnection across app launches

    private func savePeripheralId(_ id: UUID) {
        UserDefaults.standard.set(id.uuidString, forKey: peripheralIdKey)
    }

    private func loadPeripheralId() -> UUID? {
        guard let str = UserDefaults.standard.string(forKey: peripheralIdKey) else { return nil }
        return UUID(uuidString: str)
    }

    /// User-triggered private diagnostic snapshot sent straight to our EU Supabase server (zero Apple/third-party middleman, scrubbed of PII/health values).
    func sendDiagnosticsNow() async -> Bool {
        flushRemoteLogs()
        let base = AppDiagnostics.executableBaseHex()
        let iosVer = await MainActor.run { UIDevice.current.systemVersion }
        let payload = "commit=\(BuildInfo.commitHash) version=\(BuildInfo.codeVersion) state=\(connectionState.rawValue)"
            + " up=\(sessionUptimeText) mem=\(Self.memoryFootprintMB())MB thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"
            + " image_base=\(base) ios=\(iosVer)"
        supabase.pushDebugLog(key: "manual_diagnostic_report", value: AppDiagnostics.scrubPII(payload))
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty { AppDiagnostics.shared.didReceive(past, forceUpload: true) }
        return true
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            log("Bluetooth ON")

            // Try to reconnect to known peripheral first
            if let savedId = loadPeripheralId() {
                let known = central.retrievePeripherals(withIdentifiers: [savedId])
                if let knownPeripheral = known.first {
                    log("Found saved peripheral, reconnecting...")
                    self.peripheral = knownPeripheral
                    knownPeripheral.delegate = self
                    immediateReconnect(to: knownPeripheral)
                    return
                }
            }

            // Otherwise scan
            startScanning()

        case .poweredOff:
            log("Bluetooth OFF")
            StrapWatchdog.shared.note("Then Bluetooth was switched off on the phone.")
            DispatchQueue.main.async { self.connectionState = .disconnected }
        case .unauthorized:
            log("Bluetooth UNAUTHORIZED - check Settings > Keled Health > Bluetooth")
        case .unsupported:
            log("Bluetooth not supported on this device")
        case .resetting:
            log("Bluetooth resetting...")
        case .unknown:
            log("Bluetooth state unknown")
        @unknown default:
            log("Bluetooth state: \(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? "no-name"
        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let serviceStr = services.map { $0.uuidString }.joined(separator: ", ")

        log("Found: \(name) RSSI:\(RSSI) svcs:[\(serviceStr)]")

        let isWhoop = name.lowercased().contains("whoop")
            || name.lowercased().contains("4-")
            || services.contains(serviceUUID)

        if isWhoop {
            log(">>> WHOOP DETECTED! \(name) id:\(peripheral.identifier.uuidString.prefix(8))")
            central.stopScan()
            self.peripheral = peripheral
            peripheral.delegate = self

            // Save identifier for future reconnection
            savePeripheralId(peripheral.identifier)

            // Cancel any stale connection first, then connect
            central.cancelPeripheralConnection(peripheral)

            bleQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.immediateReconnect(to: peripheral)

                // Timeout — but only for initial connection
                DispatchQueue.main.async {
                    self.connectTimeout?.invalidate()
                    self.connectTimeout = Timer.scheduledTimer(withTimeInterval: self.connectionTimeout, repeats: false) { [weak self] _ in
                        guard let self else { return }
                        if self.connectionState == .connecting {
                            self.log("CONNECTION TIMEOUT after \(Int(self.connectionTimeout))s")
                            self.scheduleReconnect()
                        }
                    }
                }
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectFailCount = 0
        DispatchQueue.main.async { self.connectTimeout?.invalidate() }
        log("CONNECTED to \(peripheral.name ?? "Whoop")")
        evt("ble_connected", "name=\(peripheral.name ?? "Whoop") batt=\(Int(battery))%")
        DispatchQueue.main.async { self.connectionState = .connected }

        // v104 — a half-received frame from the previous link is not a prefix of
        // this one. Carrying it over desynced the parser for the whole session,
        // and history sync fires on exactly this event.
        rxAssembly.removeAll()

        // v68 — new RE session. Regenerate session id and reset the packet counter
        // so packet_debug rows from this connection group together cleanly.
        reSessionId = UUID().uuidString
        debugPacketsThisSession = 0
        packetKindCounts.removeAll()
        hexSampledCounts.removeAll()
        if debugPacketCapture {
            log("v68: debug packet capture ON — reSessionId=\(reSessionId.prefix(8))")
        }

        // Broadcast build info via simple constants only — no Info.plist access,
        // no complex formatting. Keeping this lean after a launch-crash scare.
        supabase.pushWhoopEvent(
            type: "build_info",
            data: [
                // v105 — was the literal string "v100" for five builds, so every
                // "which build is actually on the phone" check has been a guess.
                "code_version": BuildInfo.codeVersion,
                "commit": BuildInfo.commitHash,
                "build_date": BuildInfo.buildDate,
                "re_session_id": reSessionId
            ]
        )

        // Start silent audio to keep app alive
        DispatchQueue.main.async { self.startSilentAudio() }

        // Fetch personal health baseline from Supabase (for sleep staging)
        healthEngine.fetchBaseline(supabase: supabase)
        healthEngine.debugSupabase = supabase
        healthEngine.fetchTodaySteps() // HealthKit step count for illness detection

        // Retroactive sleep replay: if today's sleep was missed (phone died),
        // pull gap readings from Supabase and recalculate
        healthEngine.retroactiveReplayIfNeeded(supabase: supabase)

        // Restore any manual activity session that survived a force-quit
        restoreOrphanedManualActivity()

        log("Discovering ALL services...")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "clean disconnect"
        let errorCode = (error as? NSError)?.code ?? -1
        let errorDomain = (error as? NSError)?.domain ?? "none"
        let batText = hasBatteryReading ? "\(Int(battery))%" : "unknown"
        log("⚠️ DISCONNECTED: \(reason) [domain=\(errorDomain) code=\(errorCode)]")
        log("   State at disconnect: HR=\(heartRate) battery=\(batText) sleep=\(healthEngine.sleepDetected) readings=\(readingsToday)")
        log("   Session uptime: \(sessionUptimeText)")
        evt("ble_disconnected", "reason=\(reason) code=\(errorCode) hr=\(heartRate) batt=\(batText) sleep=\(healthEngine.sleepDetected) uptime=\(sessionUptimeText) \(rssiText) workout=\(LiveWorkout.isOn)")
        rssiLog.removeAll()
        StrapWatchdog.shared.note("Then the Bluetooth link dropped (\(reason), code \(errorCode)) and the app kept trying to reconnect. Strap battery \(batText).")

        // v104 — drop any partially received frame. See didConnect.
        rxAssembly.removeAll()
        lastLivePulseAt = nil
        lastLivePulseBpm = 0
        cancelPartnerTouchSequence(stopMotor: false)

        // v105 — one row per connection saying exactly which packet kinds arrived.
        // This is the measurement every IMU build since June has been missing.
        supabase.pushWhoopEvent(
            type: "packet_kinds_summary",
            data: [
                "re_session_id": reSessionId,
                "code_version": BuildInfo.codeVersion,
                "uptime": sessionUptimeText,
                "imu_samples": imuSampleCount,
                "kinds": packetKindCounts
            ]
        )

        // CRITICAL: reset history-sync flag on disconnect. If the strap drops
        // mid-history-download, finishHistoryDownload() never fires, and the
        // flag stays stuck = true forever. That would silently block all
        // skin-temp decoding (type-49 falls into the metadata branch).
        // Reset here so the next reconnect starts clean.
        let wasDownloading = isDownloadingHistory
        let bufferedAtDisconnect = historyBuffer.count
        isDownloadingHistory = false
        DispatchQueue.main.async { self.isHistorySyncing = false }

        // The auto path used to drop historyBuffer here with no log at all. At
        // 60-80 disconnects a day that silently discarded most interrupted syncs.
        // Salvage whatever arrived and always leave a trace. (Manual keeps its own
        // "failed" UI path below — running the finalizer would race it.)
        if wasDownloading && !isManualBackfillMode {
            supabase.pushDebugLog(
                key: "history_sync_aborted_disconnect",
                value: "trigger=auto-reconnect records_buffered=\(bufferedAtDisconnect)"
            )
            historySyncTimer?.cancel(); historySyncTimer = nil
            historyBacklogPending = true
            if bufferedAtDisconnect > 0 {
                finishHistoryWithDedup(trigger: "auto-reconnect")
            }
        }

        // Manual backfill cleanup: if user disconnected mid-flight, the UI
        // would be stuck on "running" forever. Surface as failed so the
        // button re-enables itself.
        if isManualBackfillMode {
            DispatchQueue.main.async {
                self.manualBackfillState = "failed"
                self.manualBackfillResult = "Strap disconnected during backfill — try again when reconnected."
                self.manualBackfillProgress = ""
            }
            isManualBackfillMode = false
            manualBackfillExistingMinutes = []
            supabase.pushDebugLog(key: "history_sync_aborted_disconnect", value: "trigger=manual-72h records_buffered=\(historyBuffer.count)")
        }

        // CRITICAL: flush logs NOW so the disconnect reason reaches Supabase
        // even if iOS kills the app right after
        flushRemoteLogs()

        DispatchQueue.main.async {
            self.pushTimer?.invalidate()
        }
        stopWatchdog()
        flushReadingsOnQueue()  // v141 — on bleQueue here; flush synchronously so the
                                // final batch is pushed before iOS can kill the app
        // Save the exact disconnect time so gap sync is precise — but only when
        // data actually landed. Advancing the cursor after a session that produced
        // nothing walked the offline fail-safe past a gap that was never filled.
        if readingsToday > 0 { saveLastSyncTimestamp() }

        // Persist today's daily summary on disconnect — if the strap never reconnects
        // before midnight, this write preserves the day's data. Uses the offline queue
        // so it survives a network outage at disconnect time.
        let he = healthEngine
        if he.recoveryScore > 0 || he.strainScore > 0 || he.sleepScore > 0 {
            let avgHR: Int
            if he.sleepEndTime != nil {
                avgHR = he.sleepingMinHR > 0 ? Int(he.sleepingMinHR) :
                    he.recentHR.isEmpty ? Int(he.baselineRHR) :
                    Int(he.recentHR.suffix(30).reduce(0, +) / Double(min(he.recentHR.count, 30)))
            } else {
                avgHR = Int(he.baselineRHR)
            }
            supabase.upsertDailyMetrics(
                restingHR: avgHR, hrvAvg: he.currentRMSSD,
                sleepHours: he.sleepDurationHours,
                deepMin: Int(he.stageMinutes[.deep] ?? 0),
                remMin: Int(he.stageMinutes[.rem] ?? 0),
                lightMin: Int(he.stageMinutes[.light] ?? 0),
                sleepStart: he.sleepStartTime, sleepEnd: he.sleepEndTime,
                recoveryScore: he.recoveryScore, strainScore: he.strainScore,
                respiratoryRate: he.respiratoryRate, bodyBattery: he.bodyBattery,
                sdnnAvg: he.sdnn, pnn50Avg: he.pnn50, dfaAlpha1Avg: he.dfaAlpha1,
                cognitiveCapacity: he.cognitiveCapacity, cognitiveLabel: he.cognitiveLabel,
                illnessRisk: he.illnessRisk, illnessAlert: he.illnessAlert,
                trainingMonotony: he.trainingMonotony, trainingStrain: he.trainingStrain,
                acwr: he.trainingLoadRatio,
                nocturnalHRDip: he.nocturnalHRDip, sleepFragmentation: he.sleepFragmentationIndex,
                sleepDebt: he.sleepDebtHours, vo2max: he.vo2maxEstimate,
                overtrainingRisk: he.overtrainingRisk, alcoholImpact: he.lastAlcoholImpact,
                skinTemp: skinTemperature, awakeMin: Int(he.stageMinutes[.awake] ?? 0),
                readinessLevel: he.readiness.rawValue, readinessScore: he.cognitiveCapacity,
                hrr1: Double(he.lastHRR1), hrr2: Double(he.lastHRR2)
            )
        }

        connectionInitiated = false
        cmdToStrap = nil

        // AGGRESSIVE RECONNECT — immediately request reconnection
        // CoreBluetooth connect() requests NEVER time out
        // iOS will reconnect whenever the peripheral is found, even hours later
        // This works even when the app is backgrounded or terminated (state restoration)
        log("AGGRESSIVE RECONNECT — will reconnect automatically when strap is in range")
        immediateReconnect(to: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        let reason = error?.localizedDescription ?? "no error given"
        let code = (error as? NSError)?.code ?? -1
        connectFailCount += 1
        let delay = min(30.0, pow(2.0, Double(min(max(connectFailCount - 1, 0), 5))))
        log("CONNECT FAILED (#\(connectFailCount), code=\(code)): \(reason) — retry in \(Int(delay))s")
        if connectFailCount >= 5 {
            connectFailCount = 0
            scheduleReconnect()
            return
        }
        let useMinimal = (code == CBError.invalidParameters.rawValue) || connectFailCount >= 2
        bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.immediateReconnect(to: peripheral, minimalOptions: useMinimal)
        }
    }

    // Background state restoration — iOS relaunches app after termination
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        log("RESTORING from background termination...")

        if let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restored = peripherals.first {
            log("Restored peripheral: \(restored.name ?? "Whoop") state:\(restored.state.rawValue)")
            self.peripheral = restored
            restored.delegate = self

            if restored.state == .connected {
                DispatchQueue.main.async { self.connectionState = .connected }
                // Re-discover services to re-subscribe to characteristics
                restored.discoverServices(nil)
                DispatchQueue.main.async { self.startSilentAudio() }
            } else {
                // Immediately request reconnection
                immediateReconnect(to: restored)
            }
        } else {
            log("No peripherals to restore, will scan...")
            // centralManagerDidUpdateState will fire next and trigger scanning
        }

        // Recover scan state if we were scanning
        if let scanServices = dict[CBCentralManagerRestoredStateScanServicesKey] as? [CBUUID] {
            log("Restored scan for \(scanServices.count) services")
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let err = error {
            log("Service discovery ERROR: \(err.localizedDescription)")
            return
        }
        guard let services = peripheral.services else {
            log("No services found!")
            return
        }

        log("Found \(services.count) services:")
        for service in services {
            log("  - \(service.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let err = error {
            log("Char discovery ERROR for \(service.uuid): \(err.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else {
            log("No characteristics for \(service.uuid)")
            return
        }

        // v70 — Push the full BLE surface (service + characteristics + properties)
        // to Supabase on every connect. Lets us verify whether firmware 1.1.41
        // added new chars/services we don't recognize, without needing on-phone
        // log access. If a new notify char appears, that's likely the auth gate
        // or the new IMU/PPG stream.
        var charSurface: [[String: Any]] = []
        for char in chars {
            charSurface.append([
                "uuid": char.uuid.uuidString,
                "props": describeProperties(char.properties),
                "is_known": [cmdToStrapUUID, cmdFromStrapUUID, eventsUUID, dataUUID, memfaultUUID].contains(char.uuid)
            ])
        }
        supabase.pushWhoopEvent(
            type: "ble_service_surface",
            data: [
                "service_uuid": service.uuid.uuidString,
                "char_count": chars.count,
                "characteristics": charSurface
            ]
        )

        log("Service \(service.uuid.uuidString.prefix(8))... has \(chars.count) chars:")
        for char in chars {
            let props = describeProperties(char.properties)
            log("  - \(char.uuid.uuidString.prefix(8))... [\(props)]")

            switch char.uuid {
            case cmdToStrapUUID:
                cmdToStrap = char
                log("  >>> CMD_TO_STRAP found!")

            case cmdFromStrapUUID:
                peripheral.setNotifyValue(true, for: char)
                log("  >>> Subscribed CMD_FROM_STRAP")

            case eventsUUID:
                peripheral.setNotifyValue(true, for: char)
                log("  >>> Subscribed EVENTS")

            case dataUUID:
                peripheral.setNotifyValue(true, for: char)
                log("  >>> Subscribed DATA")

            case memfaultUUID:
                peripheral.setNotifyValue(true, for: char)
                log("  >>> Subscribed MEMFAULT (firmware crash logs)")

            default:
                // Read standard Device Information chars
                let diChars: Set<CBUUID> = [manufacturerUUID, modelNumberUUID, serialNumberUUID,
                                             hardwareRevUUID, firmwareRevUUID, softwareRevUUID, systemIdUUID]
                if diChars.contains(char.uuid) && char.properties.contains(.read) && (!LiveWorkout.isOn || deviceInfo.isEmpty) {
                    peripheral.readValue(for: char)
                    log("  >>> Reading Device Info: \(char.uuid.uuidString)")
                }
                // 2A37 is left out: it never sent one packet here, and beside the WHOOP channels it is reported to
                // drop the link after about 5 s on this firmware (ryanbr/noop#1809).
                if char.properties.contains(.notify), char.uuid != CBUUID(string: "2A37") {
                    peripheral.setNotifyValue(true, for: char)
                }
            }
        }

        if cmdToStrap != nil && !connectionInitiated {
            connectionInitiated = true
            log("All Whoop chars found! Starting protocol...")
            bleQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.runConnectionSequence()
            }
        }
    }

    // MARK: - Signal strength, so a dropped link can be told apart from a weak one

    private func sampleRSSI() {
        guard Date().timeIntervalSince(lastRSSIRead) >= (LiveWorkout.isOn ? 5 : 30), let p = peripheral, p.state == .connected else { return }
        lastRSSIRead = Date()
        p.readRSSI()
    }

    /// Last reading with its age, and the weakest of the last minute.
    private var rssiText: String {
        guard let last = rssiLog.last else { return "rssi=none" }
        let minute = rssiLog.filter { Date().timeIntervalSince($0.at) <= 60 }.map { $0.dbm }.min() ?? last.dbm
        return "rssi=\(last.dbm) rssi_age=\(Int(Date().timeIntervalSince(last.at))) rssi_min60=\(minute)"
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil, RSSI.intValue < 0 else { return }
        rssiLog.append((Date(), RSSI.intValue))
        if rssiLog.count > 30 { rssiLog.removeFirst(rssiLog.count - 30) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let err = error {
            log("Notify ERROR for \(characteristic.uuid.uuidString.prefix(8)): \(err.localizedDescription)")
        } else {
            log("Notify ON for \(characteristic.uuid.uuidString.prefix(8))")
        }
    }

    /// v115: the standard Heart Rate characteristic (0x2A37). The strap exposes it and the app subscribes,
    /// but the frame assembler threw its bytes away. While a history download has the WHOOP realtime
    /// stream off it is the only live heart rate, so it is stored; outside downloads it is only logged once.
    private func handleStandardHR(_ d: Data) {
        let s = d.startIndex
        guard d.count >= 2 else { return }
        let flags = d[s]
        let wide = flags & 0x01 != 0
        guard d.count >= (wide ? 3 : 2) else { return }
        let bpm = wide ? Int(d[s + 1]) | (Int(d[s + 2]) << 8) : Int(d[s + 1])
        var idx = s + (wide ? 3 : 2)
        if flags & 0x08 != 0 { idx += 2 }
        var rr: [UInt16] = []
        if flags & 0x10 != 0 {
            while idx + 1 < d.endIndex {
                let raw1024 = UInt16(d[idx]) | (UInt16(d[idx + 1]) << 8)
                rr.append(UInt16((Double(raw1024) * 1000.0 / 1024.0).rounded()))
                idx += 2
            }
        }
        if !stdHRSeen {
            stdHRSeen = true
            supabase.pushWhoopEvent(type: "std_hr_seen",
                                    data: ["bpm": "\(bpm)", "rr": "\(rr.count)", "during_history": "\(isDownloadingHistory)"])
        }
        guard isDownloadingHistory, (25...220).contains(bpm),
              Date().timeIntervalSince(lastDataReceived) > 5 else { return }   // WHOOP live data still flowing
        StrapWatchdog.shared.fed()
        DispatchQueue.main.async { self.heartRate = bpm }
        // Backfill path: stored with its own timestamp as whoop_ble_backfill, so it cannot read as a fresh
        // live row and make the next reconnect skip its download.
        carriedHistory.append(HRReading(timestamp: UInt32(Date().timeIntervalSince1970),
                                        heartRate: UInt8(bpm), rrIntervals: rr))
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let err = error {
            log("Read ERROR on \(characteristic.uuid.uuidString.prefix(8)): \(err.localizedDescription)")
            return
        }
        guard let raw = characteristic.value else { return }

        if characteristic.uuid == CBUUID(string: "2A37") {
            handleStandardHR(raw)
            return
        }

        // Handle Device Information Service reads (standard BLE 0x180A)
        let diChars: [CBUUID: String] = [
            manufacturerUUID: "manufacturer", modelNumberUUID: "model",
            serialNumberUUID: "serial", hardwareRevUUID: "hardware_rev",
            firmwareRevUUID: "firmware_rev", softwareRevUUID: "software_rev"
        ]
        if let key = diChars[characteristic.uuid] {
            if let value = String(data: raw, encoding: .utf8) {
                DispatchQueue.main.async { self.deviceInfo[key] = value }
                log("DEVICE INFO: \(key) = \(value)")
            } else {
                let hex = raw.map { String(format: "%02X", $0) }.joined(separator: " ")
                DispatchQueue.main.async { self.deviceInfo[key] = hex }
                log("DEVICE INFO: \(key) = [hex] \(hex)")
            }
            // Upload device info once we have serial
            if key == "serial" {
                uploadDeviceInfo()
            }
            return
        }
        if characteristic.uuid == systemIdUUID {
            let hex = raw.map { String(format: "%02X", $0) }.joined(separator: ":")
            DispatchQueue.main.async { self.deviceInfo["system_id"] = hex }
            log("DEVICE INFO: system_id = \(hex)")
            return
        }

        // v104 — fast path first. v101 routed every notification through the
        // reassembler, so a single stale residue byte desynced the whole stream.
        // A notification that is already a complete frame is parsed as one, exactly
        // as it was before v101; the buffer is only for genuine fragments.
        let rawDeclaredTotal: Int? = raw.count >= 4
            ? 4 + Int(UInt16(raw[raw.startIndex + 1]) | (UInt16(raw[raw.startIndex + 2]) << 8))
            : nil
        if rawDeclaredTotal == raw.count, let whole = WhoopProtocol.parsePacket(raw) {
            rxAssembly[characteristic.uuid] = Data()   // any residue was junk
            routePacket(whole, from: characteristic, raw: raw)
            return
        }

        // v101 — multi-notification reassembly. The old one-notification-one-packet
        // parse dropped every fragment of a large frame as "unparseable", so even a
        // correctly enabled raw stream (type-43, ~1.9 KB frames) was thrown away at
        // the door. Buffer per characteristic and cut complete frames off the front.
        var buf = rxAssembly[characteristic.uuid] ?? Data()
        buf.append(raw)
        var parsedPackets: [(WhoopPacket, Data)] = []
        while !buf.isEmpty {
            if buf[buf.startIndex] != 0xAA {
                if let sof = buf.firstIndex(of: 0xAA) {
                    buf = Data(buf[sof...])
                } else {
                    buf.removeAll()
                    break
                }
            }
            guard buf.count >= 4 else { break }
            let len = UInt16(buf[buf.startIndex + 1]) | (UInt16(buf[buf.startIndex + 2]) << 8)
            if len < 7 || len > 8192 {
                // Implausible header — this SOF byte was payload noise. Resync.
                buf.removeFirst(1)
                continue
            }
            let total = 4 + Int(len)
            guard buf.count >= total else { break }   // incomplete — wait for the next notification
            let frame = Data(buf.prefix(total))
            buf.removeFirst(total)
            if let p = WhoopProtocol.parsePacket(frame) {
                parsedPackets.append((p, frame))
            } else if debugPacketCapture && debugPacketsThisSession < maxHexSamplesPerSession {
                // v107 — same 80-row session cap as the parsed path. A desynced
                // stream produces an unparseable frame per notification, and the old
                // 15000 cap would have written exactly the flood the June gate was
                // put there to stop.
                debugPacketsThisSession += 1
                let hex = frame.prefix(1024).map { String(format: "%02x", $0) }.joined()
                supabase.pushPacketDebug(
                    sessionId: reSessionId,
                    characteristic: characteristicName(characteristic.uuid),
                    packetType: -1,
                    packetCmd: -1,
                    packetLength: frame.count,
                    dataHex: String(hex),
                    note: "unparseable"
                )
            }
        }
        // A desynced stream must not grow the residue unbounded.
        rxAssembly[characteristic.uuid] = buf.count > 16384 ? Data() : buf

        // v104 — route each packet with the bytes it actually came from, not the
        // whole notification. Downstream handlers hex-log and store `raw`.
        for (packet, frame) in parsedPackets {
            routePacket(packet, from: characteristic, raw: frame)
        }
    }

    /// v101 — per-packet routing, extracted from didUpdateValueFor so the
    /// reassembler can hand over several packets from one notification.
    private func routePacket(_ packet: WhoopPacket, from characteristic: CBCharacteristic, raw: Data) {
        // v68 — log every parsed packet during debug sessions. Lets us hunt unknown
        // packet types that might carry PPG / SpO2 / skin temp / respiration.
        // v105 — count everything (free), upload hex for the first frames of a kind
        // we have not seen this session (bounded). The v68 version uploaded a row per
        // packet, which is why the whole path was gated off behind a UserDefault that
        // has been false since June — the counter kept incrementing and nothing was
        // ever written, so every IMU hunt since has been run blind.
        let kind = "t\(packet.type)/c\(packet.cmd)"
        packetKindCounts[kind, default: 0] += 1
        if debugPacketCapture,
           debugPacketsThisSession < maxHexSamplesPerSession,
           hexSampledCounts[kind, default: 0] < maxHexSamplesPerKind {
            debugPacketsThisSession += 1
            hexSampledCounts[kind, default: 0] += 1
            let charName = characteristicName(characteristic.uuid)
            let hex = packet.data.prefix(1024).map { String(format: "%02x", $0) }.joined()
            supabase.pushPacketDebug(
                sessionId: reSessionId,
                characteristic: charName,
                packetType: Int(packet.type),
                packetCmd: Int(packet.cmd),
                packetLength: packet.data.count,
                dataHex: String(hex)
            )
        }

        switch characteristic.uuid {
        case cmdFromStrapUUID:
            handleCommandResponse(packet)
        case eventsUUID:
            handleEvent(packet)
        case dataUUID:
            handleData(packet)
        case memfaultUUID:
            // Firmware fault/crash log stream — push raw bytes. Rare event, always log + push.
            let hex = raw.map { String(format: "%02X", $0) }.joined(separator: " ")
            log("MEMFAULT: \(hex.prefix(200))")
            supabase.pushWhoopEvent(
                type: "memfault_crash",
                data: ["length": raw.count, "hex_preview": String(hex.prefix(200))],
                rawBytes: raw
            )
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let err = error {
            log("Write ERROR on \(characteristic.uuid.uuidString.prefix(8)): \(err.localizedDescription)")
        }
    }

    // MARK: - Helper

    private func describeProperties(_ props: CBCharacteristicProperties) -> String {
        var parts: [String] = []
        if props.contains(.read) { parts.append("R") }
        if props.contains(.write) { parts.append("W") }
        if props.contains(.writeWithoutResponse) { parts.append("WnR") }
        if props.contains(.notify) { parts.append("N") }
        if props.contains(.indicate) { parts.append("I") }
        return parts.joined(separator: ",")
    }

    /// Map a BLE characteristic UUID to a short human name for debug logging.
    internal func characteristicName(_ uuid: CBUUID) -> String {
        switch uuid {
        case cmdFromStrapUUID: return "cmd_from_strap"
        case cmdToStrapUUID:   return "cmd_to_strap"
        case eventsUUID:       return "events"
        case dataUUID:         return "data"
        case memfaultUUID:     return "memfault"
        default:               return uuid.uuidString.lowercased()
        }
    }

    // MARK: - CMD Sweep (v68 — reverse-engineering)
    //
    // Probes a curated list of untested CMD opcodes to see which ones the strap
    // responds to. Response status codes come back on cmd_from_strap and land in
    // whoop_events via handleCommandResponse's default branch (unknown_cmd_response_<n>).
    //
    // Targets picked from:
    //   - Gaps in the known WhoopCommand enum (1-255)
    //   - Neighbors of known working CMDs (suggests feature groupings)
    //   - Opcodes other wearables use for SpO2 / skin-temp / respiration
    //
    // Pacing: 0.8s between probes, 50 probes per session max → ~40s of sweep activity.
    // Sweep kicks off 15s after HR streaming starts so the normal handshake doesn't
    // collide with our probe commands.
    internal func runCommandSweep() {
        guard cmdSweepEnabled else { return }

        // Curated probe list — prioritised by likelihood of unlocking something useful.
        // Updated from 2026-04-21 deep RE research (whoomp packet.js + bWanShiTong NOTES.md).
        let cmdsToTry: [UInt8] = [
            // 🔥 Highest-priority untested CMDs from community RE:
            63,   // SEND_R10_R11_REALTIME — possible raw optical R10/R11 channels
            105,  // TOGGLE_IMU_MODE_HISTORICAL — alternative path to IMU data
            131,  // SET_RESEARCH_PACKET — may unlock research mode
            145,  // GET_HELLO (newer variant) — may expose additional status
            39,   // SET_LED_DRIVE — PPG LED current control
            40,   // GET_LED_DRIVE
            41,   // SET_TIA_GAIN — AFE transimpedance amp
            42,   // GET_TIA_GAIN
            115,  // START_DEVICE_CONFIG_KEY_EXCHANGE — may unlock privileged mode
            14,   // TOGGLE_GENERIC_HR_PROFILE — BLE HR profile toggle
            16,   // TOGGLE_R7_DATA_COLLECTION — unknown data toggle
            96,   // ENTER_HIGH_FREQ_SYNC — may unlock faster data
            97,   // EXIT_HIGH_FREQ_SYNC
            140,  // SET_ADVERTISING_NAME — confirmed working
            141,  // GET_ADVERTISING_NAME
            // SpO2 / pulse-ox territory
            100, 101, 102, 103, 104,
            // Optical mode neighbours (beyond what we already probe)
            109, 110, 111, 112,
            // Raw-optical neighbours (CMD 81 works, test adjacent opcodes)
            83, 85, 86, 87, 88,
            // Battery / power-mgmt neighbours
            // ⚠️ SKIPPED: 25 = FORCE_TRIM (deletes all data), 29 = REBOOT_STRAP
            24, 27, 28,
            // Research-packet neighbours (133-138 still untested)
            133, 134, 135, 136, 137, 138,
            // Labrador neighbours (124/139 return status 3, but range is unmapped)
            // ⚠️ SKIPPED: 142 = START_FIRMWARE_LOAD_NEW (enters DFU — bricks device)
            143,
            // Historical data neighbours
            // ⚠️ SKIPPED: 45 = ENTER_BLE_DFU (enters Nordic DFU mode)
            44, 46,
            // Large unexplored swath
            50, 60, 70, 90, 150, 160, 170, 180, 200, 220
        ]

        log("v68: CMD sweep starting — \(cmdsToTry.count) opcodes, 1 per 0.8s")

        for (i, cmd) in cmdsToTry.enumerated() {
            let delay = 15.0 + Double(i) * 0.8
            bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self,
                      let p = self.peripheral,
                      let c = self.cmdToStrap else { return }

                let packet = WhoopProtocol.buildRawCommandPacket(cmd: cmd)
                p.writeValue(packet, for: c, type: .withResponse)
                self.supabase.pushWhoopEvent(
                    type: "sweep_sent_cmd_\(cmd)",
                    data: ["idx": i, "total": cmdsToTry.count]
                )
            }
        }

        // Final checkpoint — reports how many new packet types + unknown CMD responses
        // landed during the sweep window. Makes it easy to spot the wins.
        let finalDelay = 15.0 + Double(cmdsToTry.count) * 0.8 + 10.0
        bleQueue.asyncAfter(deadline: .now() + finalDelay) { [weak self] in
            guard let self else { return }
            self.supabase.pushWhoopEvent(
                type: "cmd_sweep_complete",
                data: [
                    "re_session_id": self.reSessionId,
                    "opcodes_tried": cmdsToTry.count,
                    "debug_packets_captured": self.debugPacketsThisSession,
                    "imu_samples": self.imuSampleCount
                ]
            )
        }
    }

    // MARK: - Payload Variant Scan (v69)
    //
    // Three CMDs that returned STATUS 0 (success) on prior session are re-probed
    // with a range of payload values to see which (if any) unlock new behaviour:
    //   - CMD 131 (SET_RESEARCH_PACKET) — may enable research-mode data channels
    //   - CMD 107 (ENABLE_OPTICAL_DATA) — wrong value on first try might have blocked PPG
    //   - CMD 41  (SET_TIA_GAIN) — AFE gain sweep to surface LED-dependent data
    //   - CMD 39  (SET_LED_DRIVE) — LED current sweep to force a visible AFE change
    //
    // Staggered 1.0s apart starting at 60s after connect. Each write logs a
    // `variant_sent_cmd_<n>_val_<v>` event; responses land in whoop_events via
    // the default `unknown_cmd_response_<n>` path.
    internal func runPayloadVariantScan() {
        guard cmdSweepEnabled else { return }

        // (cmd, value, label) tuples.
        let variants: [(UInt8, UInt8, String)] = [
            // Research-packet mode scan
            (131, 0x01, "research_mode_1"),
            (131, 0x02, "research_mode_2"),
            (131, 0x03, "research_mode_3"),
            (131, 0xff, "research_mode_ff"),
            // Enable-optical payload sweep
            (107, 0x02, "optical_enable_2"),
            (107, 0x03, "optical_enable_3"),
            (107, 0xff, "optical_enable_ff"),
            // TIA gain sweep (PPG amplifier sensitivity)
            (41, 0x00, "tia_gain_min"),
            (41, 0x02, "tia_gain_low"),
            (41, 0x04, "tia_gain_mid"),
            (41, 0x07, "tia_gain_high"),
            (41, 0x0f, "tia_gain_max"),
            // LED drive sweep
            (39, 0x20, "led_drive_low"),
            (39, 0x80, "led_drive_mid"),
            (39, 0xff, "led_drive_max")
        ]

        log("v69: payload-variant scan — \(variants.count) combos starting at 60s")

        for (i, variant) in variants.enumerated() {
            let (cmd, value, label) = variant
            let delay = 60.0 + Double(i) * 1.0
            bleQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self,
                      let p = self.peripheral,
                      let c = self.cmdToStrap else { return }

                let packet: Data
                switch cmd {
                case 131: packet = WhoopProtocol.setResearchPacket(value)
                case 107: packet = WhoopProtocol.enableOpticalDataRaw(value)
                case 41:  packet = WhoopProtocol.setTiaGain(value)
                case 39:  packet = WhoopProtocol.setLedDrive(value)
                default:  packet = WhoopProtocol.buildRawCommandPacket(cmd: cmd, data: Data([value]))
                }
                p.writeValue(packet, for: c, type: .withResponse)
                self.supabase.pushWhoopEvent(
                    type: "variant_sent_cmd_\(cmd)_val_\(value)",
                    data: ["cmd": Int(cmd), "value": Int(value), "label": label, "idx": i]
                )
            }
        }

        // Post-scan checkpoint — surfaces how many new packet types were seen.
        let endDelay = 60.0 + Double(variants.count) * 1.0 + 15.0
        bleQueue.asyncAfter(deadline: .now() + endDelay) { [weak self] in
            guard let self else { return }
            self.supabase.pushWhoopEvent(
                type: "variant_scan_complete",
                data: [
                    "re_session_id": self.reSessionId,
                    "combos_tried": variants.count,
                    "debug_packets_total": self.debugPacketsThisSession,
                    "imu_samples": self.imuSampleCount
                ]
            )
        }
    }

    // MARK: - Packet Handlers

    private func handleCommandResponse(_ packet: WhoopPacket) {
        let cmd = packet.cmd

        // v66 — capture firmware version, extended battery, body location responses.
        if cmd == WhoopCommand.reportVersionInfo.rawValue {
            // v68 — response format confirmed by jogolden/whoomp parseVersionData:
            //   [3 status bytes] + [16 × uint32 LE]
            //   fields[0..3] = Harvard (MAX32652 MCU) version — the "user" firmware
            //   fields[4..7] = Boylston (nRF52840 BLE chip) version
            //   fields[8..15] = build metadata (unknown)
            let d = packet.data
            let hex = d.map { String(format: "%02x", $0) }.joined()
            log("Firmware version raw: \(hex)")

            var payload: [String: Any] = ["hex": hex]
            if let decoded = WhoopProtocol.decodeFirmwareVersion(from: d) {
                payload["harvard_version"] = decoded.harvard
                payload["boylston_version"] = decoded.boylston
                payload["build_meta"] = decoded.meta.map { Int($0) }
                log("Firmware — Harvard (MCU): \(decoded.harvard) · Boylston (BLE): \(decoded.boylston)")
            }

            // Keep the raw u32 field dump as a fallback (older-firmware compat).
            var fields: [UInt32] = []
            var i = d.startIndex
            while i + 4 <= d.endIndex {
                let v = UInt32(d[i]) | (UInt32(d[i+1]) << 8) | (UInt32(d[i+2]) << 16) | (UInt32(d[i+3]) << 24)
                fields.append(v)
                i += 4
            }
            payload["u32_fields"] = fields.map { Int($0) }

            supabase.pushWhoopEvent(
                type: "firmware_version",
                data: payload,
                rawBytes: packet.data
            )
            return
        }
        if cmd == WhoopCommand.getExtendedBatteryInfo.rawValue {
            let parsed = WhoopProtocol.parseExtendedBattery(packet.data)
            var ed: [String: Any] = [:]
            if let v = parsed.voltageMv { ed["voltage_mv"] = v }
            if let s = parsed.socPct { ed["soc_pct"] = s }
            if let c = parsed.cycleCount { ed["cycle_count"] = c }
            if let h = parsed.stateOfHealthPct { ed["state_of_health_pct"] = h }
            if let cur = parsed.currentMa { ed["current_ma"] = cur }
            if parsed.voltageMv != nil || parsed.stateOfHealthPct != nil {
                DispatchQueue.main.async {
                    if let v = parsed.voltageMv { self.strapVoltageMv = v }
                    if let h = parsed.stateOfHealthPct { self.strapStateOfHealthPct = h }
                }
            }
            if !ed.isEmpty {
                log("Extended battery (MAX77818): \(ed)")
            }
            supabase.pushWhoopEvent(
                type: "extended_battery",
                data: ed.isEmpty ? nil : ed,
                rawBytes: packet.data
            )
            return
        }
        if cmd == WhoopCommand.getBodyLocationAndStatus.rawValue {
            let hex = packet.data.map { String(format: "%02X", $0) }.joined(separator: " ")
            log("Body location response: \(hex)")
            supabase.pushWhoopEvent(
                type: "body_location",
                data: ["bytes_hex": hex, "length": packet.data.count],
                rawBytes: packet.data
            )
            return
        }

        if cmd == WhoopCommand.getBatteryLevel.rawValue {
            if let level = WhoopProtocol.parseBattery(packet.data) {
                hasBatteryReading = true
                DispatchQueue.main.async {
                    self.battery = level
                    self.healthEngine.addBatteryReading(level)
                    self.batteryPrediction = self.healthEngine.estimatedChargeTime
                }
                log("Battery: \(String(format: "%.1f", level))%")
                updateBatteryPrediction()

                // 20% battery push notification — once per depletion cycle
                // Gives Fabi time to charge before bed, preventing overnight data gaps
                // Don't ping while he's asleep — a battery warning he can't act
                // on (can't charge while sleeping) but that wakes him is worse
                // than the data gap. Flag stays unset so it fires once he's up.
                if level <= 20 && level > 0 && !self.batteryAlertSent && !self.healthEngine.sleepDetected {
                    self.batteryAlertSent = true
                    self.sendLowBatteryNotification(level)
                } else if level > 50 {
                    self.batteryAlertSent = false  // Reset flag when charged back up
                    self.lowBatteryBuzzSent = false  // Reset strap buzz flag too
                }

                // Low-battery STRAP buzz removed (Fabi 2026-06-06): a wrist
                // vibration that can run long during BLE reconnect churn is more
                // annoying than helpful. The single phone notification above is
                // the alert — "two beeps, I look at my phone." The strap now only
                // ever buzzes for the actual wake alarm.
            }
        } else if cmd == WhoopCommand.getClock.rawValue {
            if let date = WhoopProtocol.parseClock(packet.data) {
                DispatchQueue.main.async { self.deviceClock = date }
                let fmt = DateFormatter()
                fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"

                // Compute clock offset: how far behind is the strap?
                let realNow = Date()
                let offset = Int64(realNow.timeIntervalSince(date))
                strapClockOffset = offset
                let offsetDays = offset / 86400
                log("Clock: \(fmt.string(from: date)) (offset: \(offsetDays) days behind)")
                clockReadsThisConnection += 1
                if clockReadsThisConnection <= 2 {
                    supabase.pushDebugLog(
                        key: "strap_clock",
                        value: "read=\(clockReadsThisConnection == 1 ? "before_set" : "after_set") strap_unix=\(Int(date.timeIntervalSince1970)) offset_s=\(offset)"
                    )
                }
                if abs(offset) > 90 && clockReadsThisConnection == 1, let p = self.peripheral, let c = self.cmdToStrap {
                    log("Auto-healing strap clock drift (\(offset)s)")
                    for pkt in WhoopProtocol.setClockPackets(now: realNow) {
                        p.writeValue(pkt, for: c, type: .withResponse)
                    }
                    bleQueue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        guard let self, let p2 = self.peripheral, let c2 = self.cmdToStrap else { return }
                        p2.writeValue(WhoopProtocol.clockPacket(), for: c2, type: .withResponse)
                    }
                    supabase.pushDebugLog(key: "strap_clock_auto_healed", value: "prior_offset_s=\(offset)")
                }
            }
        } else if cmd == WhoopCommand.getHelloHarvard.rawValue && packet.data.count > 116 {
            let d = packet.data
            let s = d.startIndex
            let charging = d[s + 7] != 0
            let worn = d[s + 116] != 0
            DispatchQueue.main.async {
                self.isCharging = charging
                self.isWorn = worn
            }
            // Extract serial number (offset 16, null-terminated ASCII)
            var serial = ""
            if d.count > 26 {
                let serialBytes = d[d.startIndex + 16..<d.startIndex + 26]
                serial = String(data: serialBytes, encoding: .utf8)?.replacingOccurrences(of: "\0", with: "") ?? ""
            }

            // Extract device hash (offset 26, 54 hex chars)
            var deviceHash = ""
            if d.count > 80 {
                let hashBytes = d[d.startIndex + 26..<d.startIndex + 80]
                deviceHash = String(data: hashBytes, encoding: .utf8) ?? ""
            }

            // Battery raw (bytes 12-13 uint16 LE)
            var batteryRaw: UInt16 = 0
            if d.count > 14 {
                batteryRaw = UInt16(d[d.startIndex + 12]) | (UInt16(d[d.startIndex + 13]) << 8)
            }

            // Hardware/firmware from header bytes
            let hwRev = d[d.startIndex]
            let fwMajor = d[d.startIndex + 1]
            let fwMinor = d[d.startIndex + 2]
            let protocolVer = d[d.startIndex + 3]

            DispatchQueue.main.async {
                self.deviceInfo["serial"] = serial
                self.deviceInfo["hardware_rev"] = "0x\(String(format: "%02X", hwRev))"
                self.deviceInfo["firmware"] = "\(fwMajor).\(fwMinor)"
                self.deviceInfo["protocol"] = "0x\(String(format: "%02X", protocolVer))"
                self.deviceInfo["battery_raw"] = String(batteryRaw)
            }

            log("Worn: \(worn), Charging: \(charging), Serial: \(serial), FW: \(fwMajor).\(fwMinor), HW: 0x\(String(format: "%02X", hwRev))")
        } else if cmd == WhoopCommand.getAllHapticsPattern.rawValue {
            let count = WhoopProtocol.parseHapticPresetCount(packet.data)
            let hex = packet.data.map { String(format: "%02x", $0) }.joined()
            let patterns = count.map { (0..<$0).map { UInt8($0) } } ?? []
            DispatchQueue.main.async {
                self.availablePatterns = patterns
                self.lastHapticResult = count.map { "The strap has \($0) presets" } ?? "Unreadable preset reply \(hex)"
            }
            log("Haptic presets: \(count.map(String.init) ?? "?") raw=\(hex)")
            supabase.pushDebugLog(key: "haptic_patterns", value: "count=\(count.map(String.init) ?? "?") raw=\(hex)")
        } else if cmd == WhoopCommand.runHapticsPattern.rawValue {
            DispatchQueue.main.async {
                self.lastHapticResult = "Pattern running!"
            }
            log("Haptic pattern started!")
        } else if cmd == WhoopCommand.stopHaptics.rawValue {
            DispatchQueue.main.async {
                self.lastHapticResult = "Haptics stopped"
            }
            log("Haptics stopped")
        } else if cmd == WhoopCommand.toggleOpticalMode.rawValue {
            let hex = packet.data.map { String(format: "%02x", $0) }.joined(separator: " ")
            DispatchQueue.main.async {
                self.ledTestResult = "Optical CMD 108 resp: \(hex)"
            }
            log("Optical mode response: \(hex)")
            // Also capture as optical packet — response bytes may encode SpO2 format
            captureOpticalPacket(type: packet.type, cmd: packet.cmd, data: packet.data)
        } else if cmd == WhoopCommand.toggleIMU.rawValue {
            let hex = packet.data.map { String(format: "%02x", $0) }.joined(separator: " ")
            log("IMU response: \(hex)")
        } else if cmd == WhoopCommand.historyAck.rawValue {
            log("History ACK confirmed by strap (cmd=23)")
        } else if cmd == WhoopCommand.sendHistoricalData.rawValue {
            log("History request ACK by strap (cmd=22) — data incoming...")
        } else {
            // Unknown command response — push to whoop_events so we catch probes (CMD 132/124/139 etc)
            let hex = packet.data.map { String(format: "%02x", $0) }.joined()
            log("CMD resp (unknown): cmd=\(cmd) len=\(packet.data.count) hex=\(hex.prefix(80))")
            supabase.pushWhoopEvent(
                type: "unknown_cmd_response_\(cmd)",
                data: ["cmd": Int(cmd), "length": packet.data.count, "hex": hex],
                rawBytes: packet.data
            )
            captureOpticalPacket(type: packet.type, cmd: packet.cmd, data: packet.data)
        }
    }

    private func handleEvent(_ packet: WhoopPacket) {
        let eventName: String
        switch packet.cmd {
        case WhoopEvent.battery.rawValue:
            // Event 3 — autonomous battery status report (separate from CMD 26 request).
            eventName = "BATTERY_EVENT"
            supabase.pushWhoopEvent(type: "battery_event", rawBytes: packet.data)
        case WhoopEvent.wristOn.rawValue:
            eventName = "WRIST_ON"
            DispatchQueue.main.async { self.isWorn = true }
            healthEngine.onWristOn()
            // Wear state is ground truth for sleep staging and data-quality
            // gates server-side; until v185 it never left the phone.
            supabase.pushWhoopEvent(type: "wrist_on", rawBytes: packet.data)
        case WhoopEvent.wristOff.rawValue:
            eventName = "WRIST_OFF"
            DispatchQueue.main.async { self.isWorn = false }
            healthEngine.onWristOff()
            // Taking the strap off during the alarm is not ambiguous.
            stopAlarmIfRinging(reason: "wrist_off")
            supabase.pushWhoopEvent(type: "wrist_off", rawBytes: packet.data)
        case WhoopEvent.chargingOn.rawValue:
            eventName = "CHARGING_ON"
            DispatchQueue.main.async { self.isCharging = true }
            // Strap went on the charger mid-alarm: he is up and done with it.
            stopAlarmIfRinging(reason: "charger")
            supabase.pushWhoopEvent(type: "charging_on", rawBytes: packet.data)
        case WhoopEvent.chargingOff.rawValue:
            eventName = "CHARGING_OFF"
            DispatchQueue.main.async { self.isCharging = false }
            supabase.pushWhoopEvent(type: "charging_off", rawBytes: packet.data)
        case WhoopEvent.temperatureLevel.rawValue:
            eventName = "TEMPERATURE"
            handleTemperatureEvent(packet)
        case WhoopEvent.realtimeHROn.rawValue:
            eventName = "HR_STREAM_ON"
        case WhoopEvent.realtimeHROff.rawValue:
            eventName = "HR_STREAM_OFF"
        case WhoopEvent.doubleTap.rawValue:
            eventName = "DOUBLE_TAP"
            handleDoubleTap(packet)

        // v66 — newly captured events, all pushed to whoop_events
        case WhoopEvent.strapCondition.rawValue:
            eventName = "STRAP_CONDITION"
            supabase.pushWhoopEvent(type: "strap_condition", rawBytes: packet.data)
        case WhoopEvent.afeReset.rawValue:
            eventName = "AFE_RESET"
            supabase.pushWhoopEvent(type: "afe_reset", rawBytes: packet.data)
        case WhoopEvent.ch1Saturation.rawValue:
            eventName = "CH1_SATURATION"
            supabase.pushWhoopEvent(type: "ch1_saturation", rawBytes: packet.data)
        case WhoopEvent.ch2Saturation.rawValue:
            eventName = "CH2_SATURATION"
            supabase.pushWhoopEvent(type: "ch2_saturation", rawBytes: packet.data)
        case WhoopEvent.accelSaturation.rawValue:
            eventName = "ACCEL_SATURATION"
            supabase.pushWhoopEvent(type: "accel_saturation", rawBytes: packet.data)
        case WhoopEvent.rawDataOn.rawValue:
            eventName = "RAW_DATA_ON"
            rawDataOnAt = Date()
            supabase.pushWhoopEvent(type: "raw_data_on", rawBytes: packet.data)
        case WhoopEvent.rawDataOff.rawValue:
            eventName = "RAW_DATA_OFF"
            supabase.pushWhoopEvent(type: "raw_data_off", rawBytes: packet.data)
        case WhoopEvent.hapticsFired.rawValue:
            eventName = "HAPTICS_FIRED"
            noteBuzzStarted(packet.data)
        case WhoopEvent.hapticsTerminated.rawValue:
            eventName = "HAPTICS_TERMINATED"
            supabase.pushWhoopEvent(type: "haptics_terminated", rawBytes: packet.data, at: LoopBuzzWatch.rowTime(packet.data, now: Date()))
            noteBuzzEnded(packet.data)
        case WhoopEvent.extendedBattery.rawValue:
            eventName = "EXTENDED_BATTERY"
            let parsed = WhoopProtocol.parseExtendedBattery(packet.data)
            var ed: [String: Any] = [:]
            if let v = parsed.voltageMv { ed["voltage_mv"] = v }
            if let sc = parsed.socPct { ed["soc_pct"] = sc }
            if let c = parsed.cycleCount { ed["cycle_count"] = c }
            if let s = parsed.stateOfHealthPct { ed["state_of_health_pct"] = s }
            if let cur = parsed.currentMa { ed["current_ma"] = cur }
            if parsed.voltageMv != nil || parsed.stateOfHealthPct != nil {
                DispatchQueue.main.async {
                    if let v = parsed.voltageMv { self.strapVoltageMv = v }
                    if let h = parsed.stateOfHealthPct { self.strapStateOfHealthPct = h }
                }
            }
            supabase.pushWhoopEvent(type: "extended_battery", data: ed.isEmpty ? nil : ed, rawBytes: packet.data)

        default:
            eventName = "EVENT_\(packet.cmd)"
            // Log unknown event data for future decoding — AND push it so we can
            // mine unknown events for patterns later.
            let hex = packet.data.map { String(format: "%02X", $0) }.joined(separator: " ")
            if packet.data.count > 0 {
                log("  Unknown event data: \(hex)")
            }
            supabase.pushWhoopEvent(
                type: "unknown_event_\(packet.cmd)",
                data: ["event_code": Int(packet.cmd), "data_hex": hex],
                rawBytes: packet.data
            )
        }
        log("Event: \(eventName)")
    }

    private func handleTemperatureEvent(_ packet: WhoopPacket) {
        // Log raw bytes for debugging (format not fully documented)
        let hex = packet.data.map { String(format: "%02X", $0) }.joined(separator: " ")
        LucidLog.log("BLE", "TEMP event raw: \(hex) (\(packet.data.count) bytes)")

        // Update diagnostic surface — visible in Settings → Skin Temp diagnostics
        DispatchQueue.main.async {
            self.lastTempEventAt = Date()
            self.lastTempRawHex = hex
            self.lastTempEventSource = "TEMPERATURE event"
            self.totalTempEventsReceived += 1
        }

        if let temp = WhoopProtocol.parseTemperature(packet.data) {
            // v152 — reject physiologically-impossible / stuck-glitch readings before
            // they cache. Only accepted values enter skinTemperature + history + push,
            // so a bad decode never becomes the baseline and the last good value holds.
            guard acceptSkinTemp(temp) else { return }
            DispatchQueue.main.async {
                self.skinTemperature = temp
            }
            skinTempHistory.append((temp: temp, time: Date()))
            // Keep last 24h
            let cutoff = Date().addingTimeInterval(-86400)
            skinTempHistory.removeAll { $0.time < cutoff }

            // Event-17 temps only ever lived in app memory; the server got just
            // the sparser type-49 path. Persist both so temp coverage improves.
            supabase.pushWhoopEvent(type: "skin_temp_celsius",
                                    data: ["celsius": temp, "via": "event17"],
                                    rawBytes: packet.data)

            LucidLog.log("BLE", "Skin temp parsed: \(String(format: "%.1f", temp))°C")
        } else {
            LucidLog.log("BLE", "TEMP: could not decode \(packet.data.count) bytes")
        }
    }

    /// v152 — Skin-temp sanity guard (mirrors server migration v152). Two layers:
    /// (1) physiological gate: worn-wrist skin temp lives in [28, 39]°C; anything
    ///     outside is a bad decode (e.g. the 41.5°C garbage seen Jul 3).
    /// (2) slew-rate: skin temp cannot jump ≥2°C within an hour of the last accepted
    ///     reading — that is a sensor glitch, not physiology. Because only accepted
    ///     values are recorded in skinTempHistory, a stuck bad value keeps failing
    ///     against the held-good baseline instead of poisoning it.
    private func acceptSkinTemp(_ temp: Double) -> Bool {
        guard temp >= 28.0 && temp <= 39.0 else {
            LucidLog.log("BLE", "Skin temp \(String(format: "%.1f", temp))°C rejected: out of physiological range")
            return false
        }
        let hourAgo = Date().addingTimeInterval(-3600)
        if let last = skinTempHistory.last(where: { $0.time >= hourAgo }),
           abs(temp - last.temp) > 2.0 {
            LucidLog.log("BLE", "Skin temp \(String(format: "%.1f", temp))°C rejected: slew \(String(format: "%.1f", abs(temp - last.temp)))°C from \(String(format: "%.1f", last.temp))°C in <1h")
            return false
        }
        return true
    }

    // MARK: - Double Tap Handler (Raw Event Passthrough Only)

    private func handleDoubleTap(_ packet: WhoopPacket) {
        let now = Date()
        switch DoubleTapRouter.route(
            isDownloadingHistory: isDownloadingHistory,
            isAlarmRinging: isAlarmRinging,
            lastAlarmSilenceAt: doubleTapDebounce == .distantPast ? nil : doubleTapDebounce,
            tickQuietUntil: tickQuietUntil,
            lastTapUnix: lastTapUnix,
            rawData: packet.data,
            now: now
        ) {
        case .dropHistoryReplay:
            log("Double tap ignored — history sync in progress (replayed event)")
            let age = Int(now.timeIntervalSince1970) - Int(WhoopProtocol.parseDoubleTapTimestamp(packet.data, fallback: now))
            if abs(age) < 60 { evt("tap_tick", "held=history_download age=\(age) saved=false") }
            return
        case .silenceRingingAlarm:
            stopAlarm(reason: "double_tap")
            doubleTapDebounce = now
            lastTapUnix = WhoopProtocol.parseDoubleTapTimestamp(packet.data, fallback: now)
            return
        case .dropIgnoredTap(let ignoreReason):
            log("Double tap ignored — \(ignoreReason)")
            evt("tap_tick", ignoreReason == "same_tap" ? "held=same_tap" : "held=\(ignoreReason) saved=false")
            return
        case .emitRawOnly(let strapUnix):
            let tapDate = Date(timeIntervalSince1970: TimeInterval(strapUnix))
            log("RAW DOUBLE_TAP received (strap_unix=\(strapUnix))")
            lastTapUnix = strapUnix
            // His answer came while her heart still buzzed: the second half is dropped, or it would read as a new heart.
            if let until = partnerMotorQuietUntilSnapshot(), now < until {
                partnerTouchLock.lock()
                let buzzAt = loopBuzzWatch.lastStartAt
                partnerTouchLock.unlock()
                cancelPartnerTouchSequence(stopMotor: false)
                let ms = LoopBuzzWatch.strapTime(packet.data).flatMap { tap in buzzAt.map { Int(((tap - $0) * 1000).rounded()) } }
                evt("partner_touch_answered", "during=true ms_after_buzz=\(ms.map { String($0) } ?? "unknown")")
            }
            // Writes the tap to disk before it returns, so the buzz never confirms a tap that a crash could still lose.
            supabase.pushWhoopEvent(
                type: "double_tap",
                data: ["strap_unix": Int(strapUnix), "hr": heartRate, "is_worn": isWorn],
                rawBytes: packet.data
            )
            confirmTap(strapUnix: strapUnix, strapAt: LoopBuzzWatch.strapTime(packet.data), now: now)
            let rawCopy = packet.data
            let hrSnap = heartRate
            let wornSnap = isWorn
            DispatchQueue.main.async {
                self.lastDoubleTap = tapDate
                self.onRawDoubleTap?(tapDate, strapUnix, rawCopy)
                NotificationCenter.default.post(
                    name: .whoopDoubleTapReceived,
                    object: self,
                    userInfo: [
                        "timestamp": tapDate,
                        "strap_unix": Int(strapUnix),
                        "raw_bytes": rawCopy,
                        "hr": hrSnap,
                        "is_worn": wornSnap
                    ]
                )
            }
        }
    }

    /// One short buzz: the tap was registered and saved. It says nothing about who saw it.
    private func confirmTap(strapUnix: UInt32, strapAt: Double?, now: Date) {
        let preset = Self.activeTapTickPreset
        let sleep = wristSleep.state(at: now)
        let age = now.timeIntervalSince1970 - Double(strapUnix)
        if let held = TapTick.heldReason(
            preset: preset,
            tapAge: age,
            gate: evaluateLocalPartnerTouchGate(now: now, downloading: isDownloadingHistory),
            sleep: sleep,
            sinceLastTick: lastTapTickAt.map { now.timeIntervalSince($0) }
        ) {
            evt("tap_tick", "held=\(held) sleep=\(sleep.rawValue) age=\(Int(age)) saved=true")
            return
        }
        guard let preset else { return }
        tickQuietUntil = now.addingTimeInterval(TapTick.quietSec)
        tickTapAt = strapAt
        guard sendLoopBuzz(patternId: preset, loops: TapTick.loops, reason: .tapConfirm) else {
            tickQuietUntil = .distantPast
            evt("tap_tick", "held=not_written sleep=\(sleep.rawValue) saved=true")
            return
        }
        lastTapTickAt = now
        evt("tap_tick", "sent preset=\(preset) sleep=\(sleep.rawValue) saved=true")
    }

    private static var activeTapTickPreset: UInt8? {
        let d = UserDefaults.standard
        guard d.string(forKey: tapTickTooLongKey) != appBuild else { return nil }
        return UInt8(exactly: d.object(forKey: tapTickPresetKey) as? Int ?? Int(TapTick.firstPreset))
    }

    private func sendLoopBuzz(patternId: UInt8, loops: UInt8, reason: StrapHapticReason) -> Bool {
        partnerTouchLock.lock()
        let id = loopBuzzWatch.noteSent(reason: reason, patternId: patternId, loops: loops, at: Date())
        partnerTouchLock.unlock()
        guard writeStrapHaptic(patternId: patternId, loops: loops, reason: reason, explicitlyAllowed: true) else {
            partnerTouchLock.lock()
            loopBuzzWatch.reset()
            partnerTouchLock.unlock()
            return false
        }
        // A net, not the way a buzz ends: one loop of preset 1 runs for about 8 s, and a strap that ignores the loop
        // count would run 11 s. An alarm that starts meanwhile cancels it.
        let net = DispatchWorkItem { [weak self] in
            guard let self, !self.isAlarmRinging else { return }
            self.partnerTouchLock.lock()
            let running = self.loopBuzzWatch.waitsForEnd(of: id)
            if running { self.heartPlayer = nil }
            self.partnerTouchLock.unlock()
            if running { self.forceStopHaptics() }
        }
        partnerTouchLock.lock()
        partnerTouchWorkItems.append(net)
        partnerTouchLock.unlock()
        bleQueue.asyncAfter(wallDeadline: .now() + HeartRhythm.netSec(loops: loops), execute: net)
        return true
    }

    private func noteBuzzStarted(_ data: Data) {
        partnerTouchLock.lock()
        let row = loopBuzzWatch.rowData(data, tapAt: tickTapAt)
        let more = loopBuzzWatch.fired(data)
        partnerTouchLock.unlock()
        supabase.pushWhoopEvent(type: "haptic_fired", data: row, rawBytes: data, at: LoopBuzzWatch.rowTime(data, now: Date()))
        guard let more else { return }
        if !more.reason.isHeart { tickQuietUntil = max(tickQuietUntil, Date().addingTimeInterval(TapTick.quietIfLongSec)) }
        evt("loop_buzz_wrong", "reason=\(more.reason.rawValue) strap_loops=\(more.loops)")
        guard more.reason.isHeart else { return }
        partnerTouchLock.lock()
        heartPlayer = nil
        partnerTouchLock.unlock()
        forceStopHaptics()
    }

    private func noteBuzzEnded(_ data: Data) {
        partnerTouchLock.lock()
        let length = loopBuzzWatch.ended(data)
        partnerTouchLock.unlock()
        guard let length else { return }
        if !length.reason.isHeart { tickQuietUntil = Date().addingTimeInterval(TapTick.afterEndSec) }
        let sec = String(format: "%.2f", length.seconds)
        evt("loop_buzz_end", "reason=\(length.reason.rawValue) preset=\(length.patternId) loops=\(length.loops) seconds=\(sec) stopped=\(length.stopped)")
        if length.reason.isHeart { playNextBurst(stopped: length.stopped) }
        let tooLong = length.seconds > TapTick.tooLongSec
        if length.reason == .tapConfirm {
            if longTickRun.ended(preset: length.patternId, seconds: length.seconds) {
                tapTickTooLong(preset: length.patternId, seconds: sec)
            } else if tooLong {
                evt("tap_tick_long", "preset=\(length.patternId) seconds=\(sec) in_a_row=\(longTickRun.count)")
            }
        }
        guard length.reason == .presetTest else { return }
        let id = Int(length.patternId)
        let label = tooLong && length.stopped ? "over 3 s" : String(format: "%.1f s", length.seconds)
        DispatchQueue.main.async {
            self.tapPresetLengths[id] = label
            guard tooLong, self.tapTickPreset == id else { return }
            self.saveTapPreset(self.presetBeforeTest == id ? 0 : self.presetBeforeTest)
            self.tapTickNote = "Preset \(id) is too long for a tap. Your buzz is \(self.tapTickPreset < 0 ? "off" : "preset \(self.tapTickPreset)") again."
        }
    }

    private func tapTickTooLong(preset: UInt8, seconds: String) {
        guard preset != TapTick.safePreset else {
            switchTapTickOff(why: "the strap buzzed \(seconds) s")
            return
        }
        evt("tap_tick_shorter", "preset=\(preset) seconds=\(seconds) now=\(TapTick.safePreset)")
        DispatchQueue.main.async {
            self.saveTapPreset(Int(TapTick.safePreset))
            self.tapTickNote = "Preset \(preset) buzzed \(seconds) s, too long for a tap. Your buzz is preset \(TapTick.safePreset) now."
        }
    }

    /// What became of his last double tap, for the card.
    func lastTapFate() -> SupabaseClient.DoubleTapFate? {
        lastDoubleTap.map { supabase.doubleTapFate(strapUnix: UInt32($0.timeIntervalSince1970)) }
    }

    /// The same tap, seen from her side. Asks a few times, the tap needs a moment to get there.
    func lastTapAtHers() async -> String? {
        guard let at = lastDoubleTap else { return nil }
        for _ in 0..<6 {
            if let fate = await supabase.partnerTapFate(strapUnix: UInt32(at.timeIntervalSince1970)) { return fate }
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if Task.isCancelled { return nil }
        }
        return nil
    }

    private func switchTapTickOff(why: String) {
        UserDefaults.standard.set(Self.appBuild, forKey: Self.tapTickTooLongKey)
        evt("tap_tick_off", why)
        DispatchQueue.main.async {
            self.tapTickPreset = -1
            self.tapTickNote = "Switched off: \(why)."
        }
    }

    private func saveTapPreset(_ id: Int) {
        UserDefaults.standard.set(id, forKey: Self.tapTickPresetKey)
        UserDefaults.standard.removeObject(forKey: Self.tapTickTooLongKey)
        tapTickPreset = id
    }

    /// From the card: play one preset once and make it the buzz after a double tap. -1 switches it off.
    func pickTapPreset(_ id: Int) {
        if tapTickPreset != id { presetBeforeTest = tapTickPreset }
        saveTapPreset(id)
        tapTickNote = ""
        evt("tap_tick_choice", "preset=\(id)")
        guard let preset = UInt8(exactly: id), TapTick.presets.contains(preset) else { return }
        bleQueue.async { [weak self] in self?.playTapPreset(preset) }
    }

    private func playTapPreset(_ preset: UInt8) {
        let now = Date()
        let gate = evaluateLocalPartnerTouchGate(now: now, downloading: isDownloadingHistory)
        guard gate == .allowed, partnerMotorQuietUntilSnapshot().map({ now >= $0 }) ?? true else {
            let why = Self.presetHeldText(gate)
            evt("preset_test_held", gate.rawValue)
            DispatchQueue.main.async { self.tapTickNote = why }
            return
        }
        tickQuietUntil = now.addingTimeInterval(4)
        guard sendLoopBuzz(patternId: preset, loops: TapTick.loops, reason: .presetTest) else {
            tickQuietUntil = .distantPast
            return
        }
    }

    private static func presetHeldText(_ gate: PartnerTouchBlockReason) -> String {
        switch gate {
        case .notStreaming:        return "Not played, the strap isn't connected."
        case .strapOffWrist:       return "Not played, put the strap on first."
        case .historySyncing:      return "Not played, the strap is sending old data. Try again in a minute."
        case .alarmRinging:        return "Not played while an alarm rings."
        case .napActive:           return "Not played while a nap runs."
        case .workoutActive:       return "Not played during a workout."
        case .missingOrStalePulse: return "Not played, no live pulse yet. Try again in a moment."
        default:                   return "Not played, the strap is busy. Try again."
        }
    }

    func logDoubleTapEvent(type: String, category: String = "marker", displayName: String? = nil) {
        pendingTapTimestamp = nil
        log("Double-tap logging disabled — ignoring \(type)")
        DispatchQueue.main.async { self.showDoubleTapSheet = false }
    }

    static func arousalLabel(for type: String) -> (state: String, value: Double)? {
        switch type {
        case "stress_spike", "anxiety": return ("high_arousal", 8)
        case "hyperfocus":              return ("elevated", 7)
        case "good_mood":               return ("neutral", 5)
        case "low_mood":                return ("relaxed", 3)
        default:                        return nil
        }
    }

    func logCustomEvent(note: String) {
        pendingTapTimestamp = nil
        log("Double-tap custom logging disabled — ignoring custom note")
        DispatchQueue.main.async { self.showDoubleTapSheet = false }
    }

    /// Mirror intake events into food_entries so they show up in the Food tab.
    /// Type drives default kcal/NOVA/flags. Freeform name is preserved verbatim
    /// — the server canonicalizes.
    private func mirrorIntakeToFoodEntries(name: String, at: Date, type: String) async {
        let isAlcohol = (type == "alcohol")
        let isSupplement = (type == "supplement")
        let isDrink = (type == "water" || type == "caffeine" || type == "alcohol")

        // Default kcal estimates — user can edit later
        let baseKcal: Int = {
            switch type {
            case "water": return 0
            case "supplement": return 0
            case "caffeine": return 5     // espresso ballpark; user edits if cappuccino etc
            case "alcohol": return 100    // beer/wine ballpark
            case "meal": return 0         // unknown, marker only
            default: return 0
            }
        }()
        // "double"/"doppel"/"2x" doubles the estimate (mirrors server estimate_meal_from_text).
        let lname = name.lowercased()
        let kcal = (baseKcal > 0 && (lname.contains("double") || lname.contains("doppel") || lname.hasPrefix("2 ") || lname.contains("x2"))) ? baseKcal * 2 : baseKcal

        let novaClass: Int = {
            switch type {
            case "supplement": return 4   // ultra-processed
            case "alcohol": return 4
            case "caffeine": return 1     // black coffee/espresso = NOVA 1
            default: return 1
            }
        }()

        let mindTags: [String] = {
            var tags: [String] = []
            if isAlcohol { tags.append("alcohol") }
            return tags
        }()

        let item = DetectedItem(
            name: name,
            grams: 0,
            kcal: kcal,
            novaClass: novaClass,
            mindTags: mindTags,
            isDrink: isDrink,
            isAlcohol: isAlcohol,
            isSupplement: isSupplement
        )

        let entry = FoodEntry(
            id: nil,
            userId: supabase.userId,
            capturedAt: at,
            photoUrl: nil,
            geminiRawJson: nil,
            items: [item],
            caption: name,
            totalKcal: kcal,
            novaAvg: Double(novaClass),
            mindScore: nil,
            confidence: "quick_tag",
            source: "quick_tag",
            createdAt: nil,
            logQuality: FoodEntry.computeLogQuality(source: "quick_tag", confidence: "quick_tag", items: [item])
        )
        do {
            _ = try await supabase.saveFoodEntry(entry)
            log("Mirrored intake → food_entries: \(name)")
        } catch {
            log("Mirror food_entries failed: \(error.localizedDescription)")
        }
    }

    /// Infer event type, category, and emoji from free text
    private func inferEventType(from text: String) -> (type: String, category: String, emoji: String) {
        // Intake / substances
        if text.contains("coffee") || text.contains("caffeine") || text.contains("espresso") || text.contains("latte") {
            return ("caffeine", "intake", "☕")
        }
        if text.contains("creatine") || text.contains("supplement") || text.contains("vitamin") || text.contains("omega") || text.contains("magnesium") || text.contains("zinc") || text.contains("protein shake") || text.contains("pre-workout") {
            return ("supplement", "intake", "💊")
        }
        if text.contains("ate") || text.contains("meal") || text.contains("lunch") || text.contains("dinner") || text.contains("breakfast") || text.contains("food") || text.contains("snack") || text.contains("eaten") {
            return ("meal", "intake", "🍽️")
        }
        if text.contains("water") || text.contains("hydrat") || text.contains("drank") {
            return ("water", "intake", "💧")
        }
        if text.contains("alcohol") || text.contains("beer") || text.contains("wine") || text.contains("drink") || text.contains("shot") || text.contains("cocktail") {
            return ("alcohol", "intake", "🍺")
        }

        // Physical
        if text.contains("workout") || text.contains("gym") || text.contains("exercise") || text.contains("training") || text.contains("lift") || text.contains("run ") || text.contains("running") {
            return ("exercise", "physical", "🏋️")
        }
        if text.contains("walk") || text.contains("outside") || text.contains("fresh air") || text.contains("hike") {
            return ("walk", "physical", "🚶")
        }
        if text.contains("sauna") || text.contains("steam") {
            return ("sauna", "physical", "🧖")
        }
        if text.contains("cold") || text.contains("ice bath") || text.contains("plunge") {
            return ("cold_plunge", "physical", "🥶")
        }
        if text.contains("stretch") || text.contains("yoga") {
            return ("stretching", "physical", "🧘")
        }
        if text.contains("ski") || text.contains("slope") || text.contains("piste") {
            return ("skiing", "physical", "⛷️")
        }
        if text.contains("ride") || text.contains("motorcycle") || text.contains("bike") || text.contains("motorbike") {
            return ("riding", "physical", "🏍️")
        }

        // Mood / emotional
        if text.contains("stress") || text.contains("anxious") || text.contains("anxiety") || text.contains("panic") || text.contains("overwhelm") {
            return ("stress_spike", "mood", "😤")
        }
        if text.contains("argument") || text.contains("fight") || text.contains("angry") || text.contains("frustrat") || text.contains("pissed") {
            return ("conflict", "mood", "😡")
        }
        if text.contains("happy") || text.contains("great") || text.contains("amazing") || text.contains("good mood") || text.contains("excited") {
            return ("positive_mood", "mood", "😊")
        }
        if text.contains("sad") || text.contains("down") || text.contains("depressed") || text.contains("lonely") || text.contains("crying") {
            return ("low_mood", "mood", "😢")
        }
        if text.contains("tired") || text.contains("exhausted") || text.contains("fatigue") || text.contains("sleepy") || text.contains("drained") {
            return ("fatigue", "mood", "😴")
        }

        // Cognitive
        if text.contains("meditat") || text.contains("mindful") || text.contains("breathing") {
            return ("meditation", "cognitive", "🧘")
        }
        if text.contains("focus") || text.contains("deep work") || text.contains("coding") || text.contains("working") || text.contains("productive") {
            return ("deep_work", "cognitive", "🧠")
        }
        if text.contains("idea") || text.contains("thought") || text.contains("insight") || text.contains("realized") {
            return ("brain_dump", "marker", "💡")
        }
        if text.contains("read") || text.contains("book") || text.contains("article") {
            return ("reading", "cognitive", "📖")
        }

        // Social
        if text.contains("meeting") || text.contains("call") || text.contains("chat") || text.contains("talked") {
            return ("social", "social", "👥")
        }
        if text.contains("family") || text.contains("parents") || text.contains("mom") || text.contains("dad") || text.contains("brother") || text.contains("sister") {
            return ("family", "social", "👨‍👩‍👦")
        }

        // Health
        if text.contains("headache") || text.contains("migraine") || text.contains("pain") || text.contains("sick") || text.contains("nausea") {
            return ("symptom", "health", "🤒")
        }
        if text.contains("medicine") || text.contains("ibuprofen") || text.contains("tylenol") || text.contains("pill") || text.contains("medication") {
            return ("medication", "health", "💉")
        }

        // Sleep
        if text.contains("nap") || text.contains("slept") || text.contains("woke up") || text.contains("sleep") {
            return ("nap", "sleep", "😴")
        }

        // Default — generic marker with the note preserved
        return ("note", "marker", "📝")
    }

    // MARK: - Widget + Live Activity Sync

    /// Push current health data to App Groups for widget display.
    /// IMPORTANT: load existing struct so we preserve mode/state fields owned
    /// by ContentView (appMode, recoveryOverlay, dayState). Otherwise the widget
    /// face would flicker back to defaults every 60s while BLE is streaming.
    func syncSharedHealthData() {
        var data = SharedHealthData.load()
        data.recoveryScore = healthEngine.recoveryScore
        data.sleepScore = healthEngine.sleepScore
        data.strainScore = healthEngine.strainScore
        data.bodyBattery = healthEngine.bodyBattery
        data.trainingLoadRatio = healthEngine.trainingLoadRatio
        data.trainingLoadStatus = healthEngine.trainingLoadStatus
        data.sleepConsistencyScore = healthEngine.sleepConsistencyScore
        data.heartRate = heartRate
        data.currentRMSSD = healthEngine.currentRMSSD
        data.currentHRZone = healthEngine.currentHRZone
        data.respiratoryRate = healthEngine.respiratoryRate
        data.isConnected = connectionState == .streaming || connectionState == .connected
        data.strapBattery = battery
        data.sleepDetected = healthEngine.sleepDetected
        data.sleepStage = healthEngine.currentSleepStage.rawValue
        data.sleepDurationHours = healthEngine.sleepDurationHours
        data.readiness = healthEngine.readiness.rawValue.lowercased()
        data.cognitiveCapacity = healthEngine.cognitiveCapacity
        data.cognitiveLabel = healthEngine.cognitiveLabel
        data.sdnn = healthEngine.sdnn
        data.pnn50 = healthEngine.pnn50
        data.dfaAlpha1 = healthEngine.dfaAlpha1
        data.illnessAlert = healthEngine.illnessAlert
        data.illnessRisk = healthEngine.illnessRisk
        data.trainingMonotony = healthEngine.trainingMonotony
        data.trainingStrain = healthEngine.trainingStrain
        data.activeActivityType = manualActivityType ?? activityDetector.activeDetections.first?.type
        data.activeActivityStart = manualActivityStart ?? activityDetector.activeDetections.first?.startTime
        data.lastUpdated = Date()
        SharedHealthData.save(data)

        // Tell widgets to refresh
        WidgetCenter.shared.reloadAllTimelines()
    }

    // MARK: - Bridge Live Activity (always-on while BLE streams)
    //
    // Distinct from manual workout activities (sauna, cold_plunge, exercise).
    // Activity type "bridge" → continuous lock-screen face showing live HR.
    // Auto-managed by the connectionState sink in init():
    //   .streaming    → startBridgeActivityIfNeeded() (only if no manual one)
    //   .disconnected → stopBridgeActivityIfActive()  (only if it's the bridge)
    // updateLiveActivity() ticks per BLE reading (~5-10s), giving true live HR.
    static let bridgeActivityType = "bridge"

    /// Start the always-on bridge Live Activity, but only if no other activity
    /// is running (we never replace a user's manual workout/sauna).
    private func startBridgeActivityIfNeeded() {
        if let current = currentLiveActivity,
           current.attributes.activityType != Self.bridgeActivityType {
            log("Skipping bridge activity start — manual activity (\(current.attributes.activityType)) is running")
            return
        }
        if currentLiveActivity?.attributes.activityType == Self.bridgeActivityType {
            // Already running — connectionState may oscillate connected ↔ streaming
            // briefly during reconnects. Keep the activity alive across that.
            return
        }
        startLiveActivity(type: Self.bridgeActivityType)
    }

    /// Stop the bridge activity ONLY — never touches a manual workout activity.
    private func stopBridgeActivityIfActive() {
        guard let current = currentLiveActivity,
              current.attributes.activityType == Self.bridgeActivityType else {
            return
        }
        stopLiveActivity()
    }

    /// Start a Live Activity for an active health event (Spotify-style lock screen bar)
    func startLiveActivity(type: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            log("Live Activities not enabled")
            return
        }

        // End any existing live activity first
        stopLiveActivity()

        let attributes = LucidActivityAttributes(
            activityType: type,
            startTime: Date()
        )

        let state = LucidActivityAttributes.ContentState(
            heartRate: heartRate,
            duration: 0,
            strainAccumulated: healthEngine.strainScore,
            currentHRZone: healthEngine.currentHRZone,
            bodyBattery: healthEngine.bodyBattery,
            emoji: activityEmoji(type),
            currentRMSSD: healthEngine.currentRMSSD
        )

        do {
            let activity = try Activity.request(
                attributes: attributes,
                content: .init(state: state, staleDate: Date().addingTimeInterval(30)),
                pushType: nil
            )
            currentLiveActivity = activity
            liveActivityStartTime = Date()
            lastLiveActivityState = state
            lastLiveActivityUpdate = Date()
            log("Live Activity started: \(type)")
        } catch {
            log("Live Activity failed: \(error.localizedDescription)")
        }
    }

    /// Update the Live Activity with current vitals.
    /// Throttled to ≥0.9s between updates AND deduped against last state —
    /// iOS silently drops updates faster than ~1 Hz, and identical states
    /// just burn budget. (See smart-alarm-research.md → Live Activity rate-matching.)
    func updateLiveActivity() {
        guard let activity = currentLiveActivity,
              let startTime = liveActivityStartTime else { return }

        let now = Date()
        if let last = lastLiveActivityUpdate, now.timeIntervalSince(last) < 0.9 {
            return  // throttle: iOS caps at ~1 Hz
        }

        let state = LucidActivityAttributes.ContentState(
            heartRate: heartRate,
            duration: now.timeIntervalSince(startTime),
            strainAccumulated: healthEngine.strainScore,
            currentHRZone: healthEngine.currentHRZone,
            bodyBattery: healthEngine.bodyBattery,
            emoji: activityEmoji(activity.attributes.activityType),
            currentRMSSD: healthEngine.currentRMSSD
        )

        // Dedupe — only the duration drift matters if HR/HRV/zone/battery are unchanged,
        // and duration is a TimelineView responsibility on the lock face anyway.
        if let prev = lastLiveActivityState,
           prev.heartRate == state.heartRate,
           prev.currentHRZone == state.currentHRZone,
           Int(prev.bodyBattery) == Int(state.bodyBattery),
           Int(prev.currentRMSSD) == Int(state.currentRMSSD) {
            return
        }

        lastLiveActivityState = state
        lastLiveActivityUpdate = now

        // staleDate = now + 30s so DI greys out if BLE drops, instead of stale numbers.
        let stale = now.addingTimeInterval(30)
        Task {
            await activity.update(.init(state: state, staleDate: stale))
        }
    }

    /// End the current Live Activity
    func stopLiveActivity() {
        guard let activity = currentLiveActivity else { return }

        let finalState = LucidActivityAttributes.ContentState(
            heartRate: heartRate,
            duration: Date().timeIntervalSince(liveActivityStartTime ?? Date()),
            strainAccumulated: healthEngine.strainScore,
            currentHRZone: 0,
            bodyBattery: healthEngine.bodyBattery,
            emoji: activityEmoji(activity.attributes.activityType),
            currentRMSSD: healthEngine.currentRMSSD
        )

        // bridge mode dismisses immediately (ambient — no "lingering" state).
        // Workout sessions linger 60s so the user sees the final HR/strain frozen.
        let policy: ActivityUIDismissalPolicy = (activity.attributes.activityType == "bridge")
            ? .immediate
            : .after(.now + 60)

        Task {
            await activity.end(.init(state: finalState, staleDate: nil), dismissalPolicy: policy)
        }

        currentLiveActivity = nil
        liveActivityStartTime = nil
        lastLiveActivityState = nil
        lastLiveActivityUpdate = nil
        log("Live Activity ended")
    }

    private func activityEmoji(_ type: String) -> String {
        switch type {
        case "sauna": return "🧖"
        case "cold_plunge": return "🥶"
        case "exercise", "workout": return "🏋️"
        case "skiing": return "⛷️"
        case "nap": return "😴"
        case "anxiety": return "😰"
        case "deep_work": return "🧠"
        case "meditation": return "🧘"
        default: return "🎯"
        }
    }

    /// Called by auto-detection engine when an activity is detected
    /// NO HAPTICS — auto-detection buzzing was too aggressive and wouldn't stop.
    /// Activities still get logged to Supabase silently.
    func markAutoDetectedActivity(type: String = "activity", isSleep: Bool = false) {
        lastAutoDetectedActivity = Date()
        autoDetectStartTime = Date()
        log("Auto-detect: \(type) started (silent)")

        // Start Live Activity for non-sleep activities
        if !isSleep {
            startLiveActivity(type: type)
        }

        DispatchQueue.main.async {
            self.doubleTapMessage = "\(type) detected"
        }
    }

    /// Called when an auto-detected activity ends — NO HAPTICS
    func markAutoDetectedActivityEnd(type: String = "activity", isSleep: Bool = false, metadata: [String: Any]? = nil) {
        log("Auto-detect: \(type) ended (silent)")

        let startTime = autoDetectStartTime ?? Date().addingTimeInterval(-300)
        let avgHR = healthEngine.recentHR.isEmpty ? 0 :
            Int(healthEngine.recentHR.suffix(30).reduce(0, +) / Double(min(healthEngine.recentHR.count, 30)))
        let peakHR = healthEngine.recentHR.isEmpty ? 0 : Int(healthEngine.recentHR.suffix(30).max() ?? 0)

        supabase.pushActivity(
            type: type,
            source: "auto",
            startedAt: startTime,
            endedAt: Date(),
            hrAvg: avgHR,
            hrPeak: peakHR,
            hrvAvg: healthEngine.currentRMSSD,
            category: "physical",
            metadata: metadata
        )
        autoDetectStartTime = nil

        // End Live Activity
        stopLiveActivity()

        // v112 (2026-05-30) — auto-detected-exercise → "🧠 Peak Focus Window"
        // alert disabled. Auto-detection itself is dead since v110 but this
        // call would still have fired on a manually-ended auto session.
        // Manual exercise path below (line ~3387) preserves the alert because
        // it's user-initiated (double-tap mark, not algorithm detection).
        // if type == "exercise" {
        //     let duration = Date().timeIntervalSince(startTime)
        //     if duration >= 10 * 60 {
        //         scheduleExerciseCognitiveAlert()
        //     }
        // }

        DispatchQueue.main.async {
            self.doubleTapMessage = "\(type) ended"
        }
    }

    /// Schedule push notification 2 min after exercise for ADHD cognitive window
    private func scheduleExerciseCognitiveAlert() {
        let content = UNMutableNotificationContent()
        content.title = "🧠 Peak Focus Window Open"
        content.body = "Your brain is sharpest right now — the next 10-15 min are prime for your hardest task."
        content.sound = .default
        content.categoryIdentifier = "COGNITIVE_WINDOW"

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 120, repeats: false)
        let request = UNNotificationRequest(identifier: "cognitive-window-\(Date().timeIntervalSince1970)", content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { error in
            if let e = error { self.log("Cognitive window notif error: \(e)") }
            else { self.log("Cognitive window alert scheduled (2 min)") }
        }
    }

    // MARK: - Manual Activity Tagging

    private var manualActivityTypeKey: String { "lucid_manual_activity_type" }
    private var manualActivityStartKey: String { "lucid_manual_activity_start" }

    /// Restore any in-flight manual activity that survived a force-quit.
    /// Call this once after BLE connects so we can complete orphaned sessions.
    func restoreOrphanedManualActivity() {
        guard manualActivityType == nil,
              let savedType = UserDefaults.standard.string(forKey: manualActivityTypeKey),
              let savedEpoch = UserDefaults.standard.object(forKey: manualActivityStartKey) as? Double else { return }
        let savedStart = Date(timeIntervalSince1970: savedEpoch)
        let elapsed = Date().timeIntervalSince(savedStart)
        // Only restore if started <6h ago — older orphans are likely stale
        guard elapsed < 6 * 3600 else {
            UserDefaults.standard.removeObject(forKey: manualActivityTypeKey)
            UserDefaults.standard.removeObject(forKey: manualActivityStartKey)
            return
        }
        manualActivityType = savedType
        manualActivityStart = savedStart
        log("MANUAL ACTIVITY: Restored orphaned \(savedType) from \(Int(elapsed/60))min ago")
    }

    /// Start a manual activity (Deep Work, Exercise, Meditation, etc.)
    /// This teaches the algorithm what different activities look like in HR/HRV data.
    func startManualActivity(type: String) {
        if let current = manualActivityType {
            // End the previous one first
            endManualActivity()
        }
        manualActivityType = type
        manualActivityStart = Date()
        // Persist so the session survives a force-quit or app termination
        UserDefaults.standard.set(type, forKey: manualActivityTypeKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: manualActivityStartKey)
        startLiveActivity(type: type)
        log("MANUAL ACTIVITY: \(type) started")
    }

    /// End the current manual activity and push to Supabase
    func endManualActivity() {
        guard let type = manualActivityType, let start = manualActivityStart else { return }
        // Clear persistence first so a crash during pushActivity doesn't re-create on next launch
        UserDefaults.standard.removeObject(forKey: manualActivityTypeKey)
        UserDefaults.standard.removeObject(forKey: manualActivityStartKey)

        let avgHR = healthEngine.recentHR.isEmpty ? 0 :
            Int(healthEngine.recentHR.suffix(30).reduce(0, +) / Double(min(healthEngine.recentHR.count, 30)))
        let peakHR = healthEngine.recentHR.isEmpty ? 0 : Int(healthEngine.recentHR.suffix(30).max() ?? 0)
        let duration = Date().timeIntervalSince(start)

        supabase.pushActivity(
            type: type,
            source: "manual",
            startedAt: start,
            endedAt: Date(),
            hrAvg: avgHR,
            hrPeak: peakHR,
            hrvAvg: healthEngine.currentRMSSD,
            notes: "Manual: \(type) (\(Int(duration / 60))min)",
            category: type == "exercise" || type == "workout" ? "physical" : "cognitive"
        )

        log("MANUAL ACTIVITY: \(type) ended (\(Int(duration / 60))min, avg HR \(avgHR))")

        // Post-exercise cognitive window for manual exercise/workout
        if (type == "exercise" || type == "workout") && duration >= 10 * 60 {
            scheduleExerciseCognitiveAlert()
        }

        // Heart Rate Recovery tracking (HRR1 at 60s, HRR2 at 120s post-exercise)
        if peakHR > 100 && duration >= 5 * 60 {
            healthEngine.markExerciseEnd(peakHR: peakHR)
            healthEngine.updateMaxHR(sessionMaxHR: peakHR)
            // Schedule HRR1 check at 60s
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self = self else { return }
                self.healthEngine.computeHRR1(currentHR: self.heartRate)
            }
            // Schedule HRR2 check at 120s
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
                guard let self = self else { return }
                self.healthEngine.computeHRR2(currentHR: self.heartRate)
                self.log("HRR: peak \(peakHR) → 1min \(self.healthEngine.lastHRR1)bpm drop, 2min \(self.healthEngine.lastHRR2)bpm drop (\(self.healthEngine.hrrStatus))")
            }
        }

        manualActivityType = nil
        manualActivityStart = nil
        stopLiveActivity()
    }

    // MARK: - Strain Limit Notification

    func checkStrainLimit(currentStrain: Double) {
        guard currentStrain >= strainThreshold && !strainAlertSent else { return }
        strainAlertSent = true
        log("STRAIN LIMIT HIT (\(String(format: "%.1f", currentStrain)) ≥ \(strainThreshold)) — logged (no haptic)")
        // NO HAPTIC — auto-buzzing was too aggressive. Just log it.
    }

    func resetDailyAlerts() {
        strainAlertSent = false
    }

    // MARK: - Fallback Alarm (iOS Notification — works even if phone dies or BLE disconnects)

    /// Schedule a fallback alarm notification at the END of the smart alarm window.
    /// If the smart alarm fires earlier (detected light sleep + strap buzz), this gets cancelled.
    /// If the phone dies or BLE disconnects, iOS still delivers the notification.
    func scheduleFallbackAlarm() {
        let d = UserDefaults.standard
        let alcohol = d.bool(forKey: "lucid_alcohol_active")
        // v-fix: legacy lucid_alarm_enabled has no writer left; a stale true
        // could still arm this. Single source of truth now lives on HealthEngine.
        let alarmEnabled = healthEngine.alarmEnabled
        guard alarmEnabled else {
            cancelFallbackAlarm()
            return
        }

        // Alcohol night: backstop at the humane noon time, never the user's
        // normal (earlier) end — that early force-wake is the bug we're fixing.
        let endMinutes = alcohol
            ? (d.integer(forKey: "lucid_alcohol_end") > 0 ? d.integer(forKey: "lucid_alcohol_end") : 12 * 60)
            : d.integer(forKey: "lucid_alarm_end")
        guard endMinutes > 0 else { return }

        let endHour = endMinutes / 60
        let endMin = endMinutes % 60

        // Cancel any existing fallback chain before re-scheduling.
        cancelFallbackAlarm()

        // v108: SINGLE fallback alarm (was 15 chained — Fabi feedback 2026-05-25:
        // "30 notifications is the dumbest thing"). One UNCalendarNotificationTrigger
        // with defaultCritical sound + .timeSensitive bypasses silent/DND. If the
        // first pulse doesn't wake him, the spam-chain wouldn't have helped anyway
        // (and only frustrates after he's already up).
        let center = UNUserNotificationCenter.current()
        let calendar = Calendar.current
        let now = Date()
        var baseComponents = calendar.dateComponents([.year, .month, .day], from: now)
        baseComponents.hour = endHour
        baseComponents.minute = endMin
        baseComponents.second = 0
        var baseDate = calendar.date(from: baseComponents) ?? now
        // If end-time is in the past for today, push to tomorrow.
        if baseDate < now {
            baseDate = calendar.date(byAdding: .day, value: 1, to: baseDate) ?? baseDate
        }

        // v108: single pulse (was for i in 0..<15)
        let comps = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: baseDate
        )
        let content = UNMutableNotificationContent()
        content.title = alcohol ? "\u{1F305} Morning — no rush" : "\u{23F0} Wake Up"
        content.body = alcohol
            ? "Recovery backstop. You slept in to clear last night — get up when you're ready."
            : "Smart alarm fallback. Time to get up!"
        content.sound = UNNotificationSound.defaultCritical
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = fallbackAlarmId
        content.categoryIdentifier = "LUCID_ALARM"
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(
            identifier: "\(fallbackAlarmId)_0",
            content: content,
            trigger: trigger
        )
        center.add(request) { [weak self] error in
            if let error = error {
                self?.log("Fallback alarm schedule FAILED: \(error.localizedDescription)")
            }
        }
        log("Fallback alarm scheduled at \(endHour):\(String(format: "%02d", endMin)) (single pulse)")
    }

    /// Cancel the fallback alarm (called when smart alarm fires successfully).
    /// Removes the pulse + any legacy chained ids from older installs (0..<15).
    func cancelFallbackAlarm() {
        let center = UNUserNotificationCenter.current()
        // Clear current single-pulse id + legacy 15-chain ids + bare-id form
        let ids = (0..<15).map { "\(fallbackAlarmId)_\($0)" }
        center.removePendingNotificationRequests(withIdentifiers: ids + [fallbackAlarmId])
        log("Fallback alarm cancelled")
    }

    // MARK: - Go-Back-To-Sleep wake (in-window coach)

    /// Arm a one-off gentle wake at a specific time — used by the "go back to
    /// sleep?" coach when Fabi chooses to grab one more cycle. Uses its OWN id so
    /// it never clobbers the nightly fallback alarm. Re-arming replaces it.
    func armGoBackWake(at date: Date) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: ["lucid_goback_wake"])
        let now = Date()
        guard date > now else { return }

        let calendar = Calendar.current
        let comps = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )
        let content = UNMutableNotificationContent()
        content.title = "\u{2600}\u{FE0F} Time to get up"
        content.body = "Your extra cycle's done — easy does it."
        content.sound = UNNotificationSound.defaultCritical
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = fallbackAlarmId
        content.categoryIdentifier = "LUCID_ALARM"
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let request = UNNotificationRequest(
            identifier: "lucid_goback_wake", content: content, trigger: trigger
        )
        center.add(request) { [weak self] error in
            if let error = error {
                self?.log("Go-back wake schedule FAILED: \(error.localizedDescription)")
            }
        }
        let h = calendar.component(.hour, from: date)
        let m = calendar.component(.minute, from: date)
        log("Go-back wake armed at \(h):\(String(format: "%02d", m))")
    }

    // MARK: - Tonight Plan Sync (Smart Alarm Module 7)

    /// Pull tonight's plan from the server and apply it. Safe to call on app
    /// foreground, on the wind-down transition, and after toggling drinking.
    func syncTonightPlan() async {
        guard let plan = await supabase.fetchTonightPlan() else { return }
        applyTonightPlan(plan)
    }

    /// Write the plan into local alarm state. Alcohol nights set the override
    /// keys read by HealthEngine.alarmWindow* + scheduleFallbackAlarm; otherwise
    /// the override is cleared and the user's own window is used.
    func applyTonightPlan(_ plan: TonightPlan) {
        let d = UserDefaults.standard
        if plan.isAlcohol {
            d.set(true, forKey: "lucid_alcohol_active")
            d.set(plan.windowStartMinutes > 0 ? plan.windowStartMinutes : 9 * 60, forKey: "lucid_alcohol_start")
            d.set(plan.windowEndMinutes > 0 ? plan.windowEndMinutes : 12 * 60, forKey: "lucid_alcohol_end")
        } else {
            d.set(false, forKey: "lucid_alcohol_active")
        }
        DispatchQueue.main.async {
            self.tonightPlanMode = plan.mode
            self.tonightPlanNote = plan.note
            self.tonightWindowStart = plan.windowStartMinutes
            self.tonightWindowEnd = plan.windowEndMinutes
        }
        scheduleFallbackAlarm()
        log("Applied tonight plan: mode=\(plan.mode) window=\(plan.windowStartMinutes)-\(plan.windowEndMinutes)")
        evt("plan_applied", "mode=\(plan.mode) window=\(plan.windowStartMinutes)-\(plan.windowEndMinutes)")
    }

    // MARK: - v154 Smart Wake (server-driven actuator + arm/cancel/status)

    /// True if a wake actuator fired within the dedup window — used to prevent
    /// the server nudge + local light-sleep detection from double-buzzing.
    private func recentlyActuated() -> Bool {
        guard let at = lastActuatorFireAt else { return false }
        return Date().timeIntervalSince(at) < actuatorDedupWindow
    }

    /// Record an actuator fire for idempotency. Single source of truth for both
    /// the server-nudge path and the local light-sleep path.
    private func markActuatorFired(sessionId: String?) {
        lastActuatorFireAt = Date()
        if let sessionId = sessionId { lastActuatedSessionId = sessionId }
    }

    /// "Is the alarm bothering him right now?" - the predicate every kill
    /// gesture is gated on. True while the ~80s ramp still has pending steps,
    /// and for 5 min after it started: past the buzzing itself there are still
    /// scheduled fallback + backup notifications that a "stop" must cancel too.
    ///
    /// NOT healthEngine.smartAlarmTriggered: that flag stays true from the
    /// trigger until stopAlarm() or the next day's reset, so gating on it would
    /// turn every double tap for the rest of the morning into an alarm-stop and
    /// eat the quick-tag sheet.
    var isAlarmRinging: Bool {
        if isNapAlarmRinging { return true }
        if !wakeRampWorkItems.isEmpty { return true }
        if let at = lastAlarmFireAt, Date().timeIntervalSince(at) < 300 { return true }
        return false
    }

    /// stopAlarm(), but a no-op when nothing is firing. For the ambient kill
    /// gestures (wrist off, charger, app opened) where the same action means
    /// something entirely different outside an alarm and must not log or buzz.
    func stopAlarmIfRinging(reason: String) {
        guard isAlarmRinging else { return }
        stopAlarm(reason: reason)
    }

    /// "I'm awake": closes the night without buzzing, blocks late wake nudges, and cancels pending server/local alarms.
    func imAwake() {
        recordImAwakeTap()
        setSmartWakeArmed(false)
        healthEngine.manualWakeUp(postStopNotification: false)
        stopAlarm(reason: "im_awake")
        Task { [weak self] in
            _ = await self?.supabase.cancelSmartWake()
            await self?.refreshSmartWakeStatus()
        }
    }

    func fireWakeHapticRamp(reasonLabel: String, hapticReason: StrapHapticReason = .smartAlarm) {
        guard StrapHapticGate.decide(reason: hapticReason, allowNapWake: Self.napWakeHapticEnabled) else {
            evt("haptic_blocked", "reason=\(hapticReason.rawValue) label=\(reasonLabel)")
            return
        }
        cancelPartnerTouchSequence(stopMotor: false)
        dropWaitingStops()
        lastAlarmFireAt = Date()
        let canBuzz = self.peripheral != nil && self.cmdToStrap != nil
        self.evt("alarm_fired", "\(reasonLabel) canBuzz=\(canBuzz) hr=\(self.heartRate) batt=\(Int(self.battery))%")
        func escalateIfAsleep(_ pattern: UInt8) {
            if self.healthEngine.isLikelyAwakeNow {
                self.evt("alarm_pulse_skip", "pattern=\(pattern) reason=already-awake hr=\(self.heartRate)")
                self.forceStopHaptics(); return
            }
            self.evt("alarm_pulse", "pattern=\(pattern) canBuzz=\(self.peripheral != nil && self.cmdToStrap != nil)")
            self.sendHapticRaw(pattern, reason: hapticReason)
        }
        wakeRampWorkItems.forEach { $0.cancel() }
        wakeRampWorkItems.removeAll()
        func schedule(after seconds: Double, _ block: @escaping () -> Void) {
            let item = DispatchWorkItem(block: block)
            wakeRampWorkItems.append(item)
            self.bleQueue.asyncAfter(deadline: .now() + seconds, execute: item)
        }
        self.sendHapticRaw(0, reason: hapticReason)
        schedule(after: 0.5) { self.forceStopHaptics() }
        schedule(after: 20.0) { escalateIfAsleep(1) }
        schedule(after: 20.5) { self.forceStopHaptics() }
        schedule(after: 45.0) { escalateIfAsleep(2) }
        schedule(after: 45.5) { self.forceStopHaptics() }
        schedule(after: 75.0) { escalateIfAsleep(2) }
        schedule(after: 75.5) { self.forceStopHaptics() }
        schedule(after: 77.0) { escalateIfAsleep(2) }
        schedule(after: 77.5) { self.forceStopHaptics() }
        schedule(after: 80.0) { self.forceStopHaptics() }
    }

    /// Cancels every pending step of the wake-haptic ramp scheduled by
    /// fireWakeHapticRamp() above and force-stops the strap immediately. Safe
    /// to call even when no ramp is running (empty array = no-op cancel loop).
    func cancelWakeHapticRamp() {
        wakeRampWorkItems.forEach { $0.cancel() }
        wakeRampWorkItems.removeAll()
        forceStopHaptics()
    }

    /// THE kill switch. Call this from anywhere the user says "stop": the
    /// lock-screen "Stop Alarm" action, a future in-app button, tapping the
    /// alarm notification itself. Cancels every actuator that could still be
    /// buzzing or about to buzz — the local haptic ramp (light-sleep path), the
    /// v154 lock-screen buzz chain, the nightly fallback alarm, and the
    /// smart-wake hard-deadline backup. Idempotent — safe to call repeatedly or
    /// when nothing is actually firing.
    func stopAlarm(reason: String) {
        evt("alarm_stopped", "reason=\(reason)")
        let wasNapAlarm = isNapAlarmRinging || napArmed
        lastAlarmFireAt = nil
        isNapAlarmRinging = false
        doubleTapDebounce = Date()
        cancelPartnerTouchSequence(stopMotor: false)
        cancelWakeHapticRamp()
        cancelAlarmBuzzChain(idPrefix: "lucid_nap_alarm")
        cancelNapHardCapBackup()
        if wasNapAlarm {
            Task { [weak self] in await self?.stopSmartNap(reason: reason) }
            log("Nap alarm stopped by user — reason=\(reason)")
            return
        }
        cancelAlarmBuzzChain(idPrefix: "lucid_smart_alarm")
        cancelFallbackAlarm()
        cancelSmartWakeBackup()
        healthEngine.logAlarmStopped(reason: reason)
        DispatchQueue.main.async { self.healthEngine.smartAlarmTriggered = false }
        log("Alarm stopped by user — reason=\(reason)")
    }

    /// v154 server-driven wake actuator. Runs the SAME strap-buzz ramp as the
    /// local smart alarm plus a lock-screen critical ping. IDEMPOTENT: if any
    /// wake fired in the last ~8 min it skips — so the server nudge, a 30s
    /// re-poll, and the local detector can never stack into a double buzz.
    func runSmartWakeActuator(sessionId: String?, reason: String) {
        if ImAwakeSuppressionGate.shouldSuppressSmartWake(
            now: Date(), lastImAwakeAt: lastImAwakeAt, lastSmartWakeArmedAt: lastSmartWakeArmedAt
        ) {
            evt("smart_wake_skip", "reason=im-awake-confirmed session=\(sessionId?.prefix(8) ?? "?")")
            cancelFallbackAlarm()
            cancelSmartWakeBackup()
            setSmartWakeArmed(false)
            return
        }
        if recentlyActuated() {
            let ago = lastActuatorFireAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
            evt("smart_wake_skip", "reason=recent-fire ago=\(ago)s session=\(sessionId?.prefix(8) ?? "?")")
            return
        }
        markActuatorFired(sessionId: sessionId)
        evt("smart_wake_fire", "reason=\(reason) session=\(sessionId?.prefix(8) ?? "?")")

        fireWakeHapticRamp(reasonLabel: "smart_wake reason=\(reason)", hapticReason: .smartAlarm)
        // Lock-screen critical ping — reuse the existing tuned buzz chain.
        scheduleAlarmBuzzChain(
            title: wakeTitle(),
            body: "Smart wake — the right moment to get up.",
            count: 1, spacingSec: 2, firstDelaySec: 0.1,
            idPrefix: "lucid_smart_alarm"
        )
        // The wake fired — cancel the safety-net fallback + deadline backup so he
        // isn't buzzed again later. (The fallback MECHANISM stays for future nights.)
        cancelFallbackAlarm()
        cancelSmartWakeBackup()

        // v154 fired the REAL wake — close the local sleep session the same way
        // the on-device auto-wake path does (healthEngine.onWakeUpDetected above,
        // paired with SleepEngine's morning-wake block that calls it), so every
        // "keep sleeping / wake at X" surface (WakeCoachCard, ModeBanner,
        // AppModeStore's .morning window) sees it. Without this, sleepEndTime
        // stays nil and the dashboard keeps offering to go back to sleep until
        // wall-clock 10:00 or a manual "I'm awake" tap.
        DispatchQueue.main.async {
            self.healthEngine.sleepDetected = false
            self.healthEngine.currentSleepStage = .awake
            self.healthEngine.wakeUpNotified = true
            self.healthEngine.lastWakeUpNotification = Date()
        }
        self.healthEngine.sleepEndTime = Date()
        var wakeCal = Calendar.current
        wakeCal.timeZone = .current
        if let tonight9pm = wakeCal.date(bySettingHour: 21, minute: 0, second: 0, of: Date()) {
            self.healthEngine.wakeUpLockUntil = tonight9pm
        }
        self.supabase.notifyWakeUp { success in
            self.log("v154 wake-up notification to Lucid: \(success ? "OK" : "FAILED")")
        }
        Task { [weak self] in
            guard let self = self else { return }
            if let result = await self.supabase.recomputeHealthMetrics() {
                await MainActor.run {
                    self.healthEngine.applyServerRecompute(result)
                }
            }
        }

        // Clear the local "armed" flag now that the session actually completed —
        // otherwise SmartWakeControl on WindDownView still reads smartWakeArmed
        // == true tonight even though this session is over.
        setSmartWakeArmed(false)
        Task { [weak self] in
            await self?.refreshSmartWakeStatus()
        }
    }

    /// Persist + publish the armed flag. Thread-safe from any queue.
    private func setSmartWakeArmed(_ armed: Bool) {
        UserDefaults.standard.set(armed, forKey: Self.smartWakeArmedKey)
        DispatchQueue.main.async { self.smartWakeArmed = armed }
    }

    /// Arm the v154 engine for tonight. Sets the local ownership flag (so the UI +
    /// local detector defer to the server), keeps the fallback net active, and —
    /// when a hard "up by" deadline is given — schedules an independent critical
    /// backup at that time so he wakes even if BOTH the nudge and buzz fail.
    @discardableResult
    func armSmartWake(latestWake: Date? = nil, prepMin: Int = 30) async -> SmartWakePlan? {
        let plan = await supabase.armSmartWake(latestWake: latestWake, prepMin: prepMin)
        guard let plan = plan else {
            evt("smart_wake_arm_failed", "")
            return nil
        }
        setSmartWakeArmed(true)
        recordSmartWakeArmed()
        DispatchQueue.main.async { self.smartWakePlan = plan }
        evt("smart_wake_armed", "target=\(plan.targetH)h floor=\(plan.safetyFloorH)h deadline=\(plan.latestWakeLabel ?? "none") belowFloor=\(plan.deadlineBelowFloor)")
        // Keep the ultimate safety net active for tonight (uses the user's own
        // alarm settings; never removed — do NOT rely on it as the primary wake).
        scheduleFallbackAlarm()
        // Hard critical backup at the requested deadline (esp. below-floor case).
        if let dl = latestWake {
            scheduleSmartWakeBackup(at: dl)
        } else {
            // No deadline: scheduleFallbackAlarm() above no-ops unless the user's
            // own alarm toggle (or alcohol mode) is on. Guarantee an OS-level
            // backstop that fires even from a KILLED app — the nudge→strap path
            // needs the app alive, this doesn't. ~10.5h out is later than the
            // server's onset+9.5h humane cap (onset > arm-time), so it never
            // pre-empts the real wake — it only catches total-failure oversleep.
            let fallbackWillFire = healthEngine.alarmEnabled
            if !fallbackWillFire {
                scheduleSmartWakeBackup(at: Date(timeIntervalSinceNow: 10.5 * 3600))
            }
        }
        await refreshSmartWakeStatus()
        return plan
    }

    /// Cancel tonight's smart-wake session and clear all local ownership state.
    func cancelSmartWake() async {
        _ = await supabase.cancelSmartWake()
        setSmartWakeArmed(false)
        DispatchQueue.main.async { self.smartWakePlan = nil }
        cancelSmartWakeBackup()
        evt("smart_wake_cancelled", "")
        await refreshSmartWakeStatus()
    }

    /// Pull the live status and reconcile the local armed flag with server truth.
    /// Once the server session completes (post-wake / next day) the status goes
    /// idle → we clear the local flag, re-enabling the local light-sleep detector.
    func refreshSmartWakeStatus() async {
        let st = await supabase.fetchSmartWakeStatus()
        DispatchQueue.main.async { self.smartWakeStatus = st }
        if let st = st, st.armed != self.smartWakeArmed {
            setSmartWakeArmed(st.armed)
        }
        await refreshNapStatus()
    }

    // MARK: - v260 Smart Nap (onset + N3-precursor wake + unconditional local backstop)

    private static let napBackstopIds = ["lucid_nap_backstop_0", "lucid_nap_backstop_1", "lucid_nap_backstop_2"]

    private func setNapArmed(_ armed: Bool) {
        UserDefaults.standard.set(armed, forKey: Self.napArmedKey)
        DispatchQueue.main.async { self.napArmed = armed }
    }

    @discardableResult
    func startSmartNap(mode: String = "power", lightsOff: Bool = true) async -> SupabaseClient.NapStatus? {
        let hardCapMin = mode == "cycle90" ? 115 : 38
        // Unconditional OS-level critical backstop scheduled immediately at tap so phone offline/BLE drop never oversleeps.
        scheduleNapHardCapBackup(at: Date().addingTimeInterval(Double(hardCapMin) * 60.0), mode: mode)
        LiveWorkout.begin(startedAt: Date())
        setNapArmed(true)
        guard let st = await supabase.napStart(mode: mode, lightsOff: lightsOff) else {
            let localFallback = SupabaseClient.NapStatus(
                active: true, sessionId: nil, status: "armed", mode: mode,
                targetAsleepMin: mode == "cycle90" ? 90 : 18, hardCapMin: hardCapMin,
                hardCapAt: Date().addingTimeInterval(Double(hardCapMin) * 60.0),
                hardCapLabel: nil, remainingCapSec: hardCapMin * 60, onsetLabel: nil,
                asleepMin: 0, lightsOffOnSleep: lightsOff, lightsOffSent: false,
                strapStreaming: connectionState == .streaming, wakeReason: nil,
                note: "Local hard backstop armed (\(hardCapMin) min)"
            )
            DispatchQueue.main.async { self.activeNap = localFallback }
            evt("nap_started_offline_backstop", "mode=\(mode) capMin=\(hardCapMin)")
            return localFallback
        }
        if let capAt = st.hardCapAt {
            scheduleNapHardCapBackup(at: capAt, mode: st.mode)
        }
        DispatchQueue.main.async { self.activeNap = st }
        evt("nap_started", "mode=\(st.mode) target=\(st.targetAsleepMin)m cap=\(st.hardCapMin)m")
        return st
    }

    func stopSmartNap(reason: String = "stopped_by_you") async {
        isNapAlarmRinging = false
        doubleTapDebounce = Date()
        cancelWakeHapticRamp()
        cancelAlarmBuzzChain(idPrefix: "lucid_nap_alarm")
        cancelNapHardCapBackup()
        LiveWorkout.end()
        setNapArmed(false)
        _ = await supabase.napStop(reason: reason)
        DispatchQueue.main.async { self.activeNap = nil }
        evt("nap_stopped", "reason=\(reason)")
    }

    func refreshNapStatus() async {
        guard let st = await supabase.fetchNapStatus() else { return }
        DispatchQueue.main.async { self.activeNap = st.active ? st : nil }
        if st.active != napArmed { setNapArmed(st.active) }
        if st.status == "fired" {
            await MainActor.run {
                self.runNapWakeActuator(sessionId: st.sessionId, reason: st.wakeReason ?? "nap_fired")
            }
        } else if !st.active {
            cancelNapHardCapBackup()
        }
    }

    func runNapWakeActuator(sessionId: String?, reason: String) {
        if recentlyActuated() { return }
        markActuatorFired(sessionId: sessionId)
        isNapAlarmRinging = true
        evt("nap_wake_fire", "reason=\(reason) session=\(sessionId?.prefix(8) ?? "?")")
        fireWakeHapticRamp(reasonLabel: "nap_wake reason=\(reason)", hapticReason: .napWake)
        scheduleAlarmBuzzChain(
            title: "Nap complete",
            body: reason == "nap_n3_precursor"
                ? "Waking right before deep slow-wave sleep — zero grogginess."
                : "Clean wake window reached.",
            count: 2, spacingSec: 8, firstDelaySec: 0.1,
            idPrefix: "lucid_nap_alarm"
        )
        cancelNapHardCapBackup()
    }

    private func scheduleNapHardCapBackup(at capDate: Date, mode: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: Self.napBackstopIds)
        let baseDelay = max(10.0, capDate.timeIntervalSinceNow)
        let offsets: [TimeInterval] = [0, 20, 45]
        for (idx, off) in offsets.enumerated() {
            let content = UNMutableNotificationContent()
            content.title = "Nap limit reached"
            content.body = mode == "cycle90" ? "Full-cycle nap backstop — time to get up." : "Anti-groggy nap backstop — get up before deep crash."
            content.sound = .defaultCritical
            content.interruptionLevel = .critical
            content.categoryIdentifier = "LUCID_ALARM"
            content.userInfo = ["source": "lucid-nap-backstop", "reason": "nap_hard_cap"]
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: baseDelay + off, repeats: false)
            center.add(UNNotificationRequest(identifier: Self.napBackstopIds[idx], content: content, trigger: trigger))
        }
    }

    private func cancelNapHardCapBackup() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: Self.napBackstopIds)
    }

    private func pollActiveNapIfNeeded() {
        guard napArmed, Date().timeIntervalSince(lastNapPollAt) >= 20 else { return }
        lastNapPollAt = Date()
        Task { [weak self] in await self?.refreshNapStatus() }
    }

    /// downloading: a tick only has to wait for the download itself, a heart also for the upload behind it.
    private func evaluateLocalPartnerTouchGate(now: Date = Date(), downloading: Bool? = nil) -> PartnerTouchBlockReason {
        let manualOrOptical = manualActivityType != nil || opticalModeActive
        return PartnerTouchGate.evaluateLocalPreconditions(
            isStreaming: connectionState == .streaming,
            hasWritableStrap: peripheral != nil && cmdToStrap != nil,
            isWorn: isWorn,
            heartRate: lastLivePulseBpm,
            lastPulseAt: lastLivePulseAt,
            isDownloadingHistory: downloading ?? (isDownloadingHistory || isHistorySyncing || historyUploadInFlight),
            isAlarmRinging: isAlarmRinging || isNapAlarmRinging,
            isNapActive: napArmed || activeNap != nil || isNapAlarmRinging,
            isWorkoutActive: LiveWorkout.isOn || manualOrOptical,
            now: now
        )
    }

    private func partnerMotorQuietUntilSnapshot() -> Date? {
        partnerTouchLock.lock()
        defer { partnerTouchLock.unlock() }
        return partnerMotorQuietUntil == .distantPast ? nil : partnerMotorQuietUntil
    }

    private func cancelPartnerTouchSequence(stopMotor: Bool) {
        partnerTouchLock.lock()
        let items = partnerTouchWorkItems
        partnerTouchWorkItems.removeAll()
        partnerMotorQuietUntil = .distantPast
        loopBuzzWatch.reset()
        heartPlayer = nil
        partnerTouchLock.unlock()
        items.forEach { $0.cancel() }
        if stopMotor { forceStopHaptics() }
    }

    private func deliveredPartnerTouchSnapshot() -> Set<String> {
        partnerTouchLock.lock()
        defer { partnerTouchLock.unlock() }
        return Set(deliveredPartnerTouchOrder)
    }

    private func recordDeliveredPartnerTouch(_ id: String) {
        partnerTouchLock.lock()
        var snapshotToSave: [String]? = nil
        if !deliveredPartnerTouchOrder.contains(id) {
            deliveredPartnerTouchOrder.append(id)
            if deliveredPartnerTouchOrder.count > 64 {
                deliveredPartnerTouchOrder.removeFirst(deliveredPartnerTouchOrder.count - 64)
            }
            snapshotToSave = deliveredPartnerTouchOrder
        }
        partnerTouchLock.unlock()
        if let snapshotToSave {
            UserDefaults.standard.set(snapshotToSave, forKey: Self.deliveredPartnerTouchIdsKey)
        }
    }

    private func acknowledgePartnerTouchDelivered(id: String) async {
        let delays: [UInt64] = [0, 2_000_000_000, 6_000_000_000]
        for d in delays {
            if d > 0 { try? await Task.sleep(nanoseconds: d) }
            if await supabase.markPartnerTouchDelivered(id: id) { return }
        }
    }

    private func pollPartnerTouchIfNeeded() {
        supabase.flushPendingDoubleTapsIfNeeded()
        let now = Date()
        guard !partnerTouchPollInFlight,
              now.timeIntervalSince(lastPartnerTouchPollAt) >= 6.0,
              evaluateLocalPartnerTouchGate(now: now) == .allowed else { return }
        lastPartnerTouchPollAt = now
        partnerTouchPollInFlight = true
        Task { [weak self] in
            let next = await self?.supabase.fetchPartnerNextTouch()
            self?.bleQueue.async { [weak self] in
                guard let self else { return }
                self.partnerTouchPollInFlight = false
                guard let touch = next else { return }
                self.deliverPartnerTouchIfEligible(touch)
            }
        }
    }

    private func deliverPartnerTouchIfEligible(_ touch: SupabaseClient.PartnerNextTouch) {
        let now = Date()
        let manualOrOptical = manualActivityType != nil || opticalModeActive
        let verdict = PartnerTouchGate.evaluateDelivery(
            touchId: touch.id,
            requestedAt: touch.requestedAt,
            alreadyDeliveredIds: deliveredPartnerTouchSnapshot(),
            isStreaming: connectionState == .streaming,
            hasWritableStrap: peripheral != nil && cmdToStrap != nil,
            isWorn: isWorn,
            heartRate: lastLivePulseBpm,
            lastPulseAt: lastLivePulseAt,
            isDownloadingHistory: isDownloadingHistory || isHistorySyncing || historyUploadInFlight,
            isAlarmRinging: isAlarmRinging || isNapAlarmRinging,
            isNapActive: napArmed || activeNap != nil || isNapAlarmRinging,
            isWorkoutActive: LiveWorkout.isOn || manualOrOptical,
            now: now
        )
        if verdict == .duplicateTouch {
            Task { [weak self] in await self?.acknowledgePartnerTouchDelivered(id: touch.id) }
            return
        }
        guard verdict == .allowed else {
            evt("partner_touch_suppressed", "reason=\(verdict.rawValue) kind=\(touch.kind.rawValue)")
            return
        }
        // Not acknowledged yet, so the server hands the same heart out again a few seconds later.
        guard now >= tickQuietUntil else {
            evt("partner_touch_suppressed", "reason=tick_motor_active kind=\(touch.kind.rawValue)")
            return
        }
        if let until = partnerMotorQuietUntilSnapshot(), now < until {
            evt("partner_touch_suppressed", "reason=last_heart_still_plays kind=\(touch.kind.rawValue)")
            return
        }
        guard playHeart(touch.rhythm, reason: .partnerTouch, now: now) else { return }
        recordDeliveredPartnerTouch(touch.id)
        evt("partner_touch_buzzed", "kind=\(touch.kind.rawValue) loops=\(touch.rhythm.label) id=\(touch.id.prefix(8))")
        Task { [weak self] in await self?.acknowledgePartnerTouchDelivered(id: touch.id) }
    }

    private func playHeart(_ rhythm: HeartRhythm, reason: StrapHapticReason, now: Date) -> Bool {
        guard let first = rhythm.bursts.first else { return false }
        cancelPartnerTouchSequence(stopMotor: false)
        dropWaitingStops()
        partnerTouchLock.lock()
        partnerMotorQuietUntil = now.addingTimeInterval(rhythm.quietSec)
        heartPlayer = HeartPlayer(rhythm: rhythm, reason: reason, began: now)
        partnerTouchLock.unlock()
        guard sendLoopBuzz(patternId: 0, loops: first.loops, reason: reason) else {
            cancelPartnerTouchSequence(stopMotor: false)
            return false
        }
        return true
    }

    /// The strap reported the end of a buzz of her heart. Only a buzz that ran out lets the next one go.
    private func playNextBurst(stopped: Bool) {
        let now = Date()
        partnerTouchLock.lock()
        let next = heartPlayer?.ended(stopped: stopped, now: now)
        let player = heartPlayer
        if let next {
            partnerMotorQuietUntil = next.quietUntil
        } else {
            heartPlayer = nil
        }
        partnerTouchLock.unlock()
        guard let player else { return }
        guard let next else {
            if !player.isOver { evt("partner_touch_half_dropped", "loops=\(player.rhythm.label) played=\(player.played) why=\(stopped ? "stopped" : "too_long")") }
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.partnerTouchLock.lock()
            let current = self.heartPlayer?.began == player.began
            self.partnerTouchLock.unlock()
            guard current else { return }
            let gate = self.evaluateLocalPartnerTouchGate(now: Date(), downloading: self.isDownloadingHistory)
            let fits = PartnerTouchKind.stillFits(plannedAt: next.at, now: Date())
            guard fits, gate == .allowed else {
                self.evt("partner_touch_half_dropped", "loops=\(player.rhythm.label) played=\(player.played - 1) why=\(fits ? gate.rawValue : "late")")
                self.cancelPartnerTouchSequence(stopMotor: false)
                return
            }
            if !self.sendLoopBuzz(patternId: 0, loops: next.loops, reason: player.reason) { self.cancelPartnerTouchSequence(stopMotor: false) }
        }
        partnerTouchLock.lock()
        partnerTouchWorkItems.append(item)
        partnerTouchLock.unlock()
        // Wall clock: the default clock stands still while the phone sleeps.
        bleQueue.asyncAfter(wallDeadline: .now() + max(0, next.at.timeIntervalSince(now)), execute: item)
    }

    /// From the card: what a short tap, a hold and three taps of hers feel like. Nothing is sent to anyone.
    func playHeartTest(_ test: HeartTest) {
        tapTickNote = ""
        bleQueue.async { [weak self] in
            guard let self, let rhythm = HeartRhythm(presses: test.presses) else { return }
            let now = Date()
            let gate = self.evaluateLocalPartnerTouchGate(now: now, downloading: self.isDownloadingHistory)
            let free = now >= self.tickQuietUntil && (self.partnerMotorQuietUntilSnapshot().map { now >= $0 } ?? true)
            guard gate == .allowed, free, self.playHeart(rhythm, reason: .heartTest, now: now) else {
                let why = Self.presetHeldText(gate)
                self.evt("heart_test_held", "test=\(test.rawValue) gate=\(gate.rawValue) free=\(free)")
                DispatchQueue.main.async { self.tapTickNote = why }
                return
            }
            self.evt("heart_test", "test=\(test.rawValue) loops=\(rhythm.label)")
        }
    }

    /// Independent hard-deadline backup for an armed night — one critical
    /// notification at the user's "up by" time. Own id so it never clobbers the
    /// nightly fallback. Guarantees a wake even if the whole nudge+buzz path
    /// fails (fail toward waking, never toward silence).
    private func scheduleSmartWakeBackup(at date: Date) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [smartWakeBackupId])
        guard date > Date() else { return }
        let comps = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date)
        let content = UNMutableNotificationContent()
        content.title = wakeTitle()
        content.body = "Backup alarm — your set time is here."
        content.sound = UNNotificationSound.defaultCritical
        content.interruptionLevel = .timeSensitive
        content.threadIdentifier = fallbackAlarmId
        content.categoryIdentifier = "LUCID_ALARM"
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        center.add(UNNotificationRequest(identifier: smartWakeBackupId, content: content, trigger: trigger))
        let h = Calendar.current.component(.hour, from: date)
        let m = Calendar.current.component(.minute, from: date)
        log("Smart-wake deadline backup armed at \(h):\(String(format: "%02d", m))")
    }

    private func cancelSmartWakeBackup() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [smartWakeBackupId])
    }

    /// Wind-down nudge with a rendered image attachment (first use of
    /// UNNotificationAttachment in the app). Fired when wind-down mode opens.
    func sendWindDownNotification(note: String) {
        let content = UNMutableNotificationContent()
        content.title = "\u{1F319} Time to wind down"
        content.body = note.isEmpty ? "Slow the body down. Lights low, screens away." : note
        content.sound = .default
        content.interruptionLevel = .active
        content.threadIdentifier = "lucid_winddown"
        if let imgURL = makeNotificationImage(
            title: "Wind down",
            subtitle: "Slow the body down",
            accent: UIColor(red: 0.545, green: 0.486, blue: 0.965, alpha: 1)  // violet
        ), let att = try? UNNotificationAttachment(identifier: "winddown_img", url: imgURL) {
            content.attachments = [att]
        }
        let req = UNNotificationRequest(
            identifier: "lucid_winddown_\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
        log("Wind-down notification sent")
    }

    /// Render a simple gradient card PNG to a temp file for a rich notification.
    /// iOS copies the file into its attachment store, so temp is fine.
    private func makeNotificationImage(title: String, subtitle: String, accent: UIColor) -> URL? {
        let size = CGSize(width: 1000, height: 500)
        let renderer = UIGraphicsImageRenderer(size: size)
        let img = renderer.image { ctx in
            let cg = ctx.cgContext
            let colors = [
                UIColor(red: 0.03, green: 0.03, blue: 0.06, alpha: 1).cgColor,
                accent.withAlphaComponent(0.40).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: colors, locations: [0, 1]) {
                cg.drawLinearGradient(grad, start: .zero,
                                      end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let para = NSMutableParagraphStyle()
            para.alignment = .left
            let titleAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 76, weight: .bold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: para
            ]
            (title as NSString).draw(in: CGRect(x: 64, y: 150, width: 872, height: 110),
                                     withAttributes: titleAttr)
            let subAttr: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 40, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
                .paragraphStyle: para
            ]
            (subtitle as NSString).draw(in: CGRect(x: 64, y: 280, width: 872, height: 150),
                                        withAttributes: subAttr)
        }
        guard let data = img.pngData() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lucid_notif_\(UUID().uuidString).png")
        do { try data.write(to: url); return url } catch { return nil }
    }

    /// Push notification at 20% battery so Fabi can charge before bed (prevents overnight data gaps)
    private func sendLowBatteryNotification(_ level: Double) {
        log("WHOOP battery at \(String(format: "%.0f", level))% — sending low battery push")
        supabase.pushDebugLog(key: "battery_low_notified", value: "level=\(Int(level))")
        let content = UNMutableNotificationContent()
        content.title = "\u{1FAAB} Whoop Battery Low"
        content.body = String(format: "%.0f%% remaining — charge before bed to keep overnight data flowing.", level)
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "lucid_battery_low",
            content: content,
            trigger: nil  // Fire immediately
        )
        UNUserNotificationCenter.current().add(request)
    }

    /// Time-aware wake title — "Good morning" is plain wrong at 1pm.
    private func wakeTitle() -> String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 0..<10:  return "\u{1F305} Good morning"
        case 10..<14: return "\u{23F0} Time to get up"
        default:      return "\u{23F0} Wake up"
        }
    }

    /// Send an immediate notification when smart alarm fires (shows on lock screen).
    /// v108: SINGLE notification (was 20 chained — Fabi feedback 2026-05-25). The
    /// strap haptic ramp at line 356 already provides progressive wrist vibration
    /// for waking; the phone notification just needs to ping once + show on lock
    /// screen. defaultCritical sound + .timeSensitive bypasses silent/DND.
    private func sendAlarmNotification(stage: HealthEngine.SleepStage) {
        evt("alarm_notification", "title=\(wakeTitle()) stage=\(stage.rawValue)")
        scheduleAlarmBuzzChain(
            title: wakeTitle(),
            body: "Smart alarm: waking you from \(stage.rawValue) sleep",
            count: 1,
            spacingSec: 2,
            firstDelaySec: 0.1,
            idPrefix: "lucid_smart_alarm"
        )
    }

    /// Builds a chained sequence of N notifications spaced at intervals so iOS
    /// fires its default critical-alert haptic repeatedly — produces a real
    /// "vibrating alarm" feel instead of a single ping. Cancellable by ID prefix.
    func scheduleAlarmBuzzChain(
        title: String,
        body: String,
        count: Int,
        spacingSec: TimeInterval,
        firstDelaySec: TimeInterval,
        idPrefix: String
    ) {
        let center = UNUserNotificationCenter.current()
        // Cancel any prior chain with this prefix to avoid stacking.
        cancelAlarmBuzzChain(idPrefix: idPrefix)

        for i in 0..<count {
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = UNNotificationSound.defaultCritical
            content.interruptionLevel = .timeSensitive
            content.threadIdentifier = idPrefix
            content.categoryIdentifier = "LUCID_ALARM"
            // Each pulse needs a unique non-zero delay; UNTimeIntervalNotificationTrigger
            // requires interval > 0.
            let interval = max(0.1, firstDelaySec + Double(i) * spacingSec)
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let req = UNNotificationRequest(
                identifier: "\(idPrefix)_\(i)",
                content: content,
                trigger: trigger
            )
            center.add(req)
        }
    }

    /// Cancel a chain — used when user dismisses or app foregrounds during alarm.
    func cancelAlarmBuzzChain(idPrefix: String) {
        let center = UNUserNotificationCenter.current()
        let ids = (0..<30).map { "\(idPrefix)_\($0)" }
        center.removePendingNotificationRequests(withIdentifiers: ids)
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    private func purgeQuickTagNotifications() {
        let center = UNUserNotificationCenter.current()
        center.getPendingNotificationRequests { reqs in
            let ids = reqs.filter { $0.identifier.hasPrefix("lucid-quicktag-") || $0.content.categoryIdentifier == "LUCID_QUICK_TAG" }.map(\.identifier)
            if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
        }
        center.getDeliveredNotifications { notifs in
            let ids = notifs.filter { $0.request.identifier.hasPrefix("lucid-quicktag-") || $0.request.content.categoryIdentifier == "LUCID_QUICK_TAG" }.map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    // MARK: - Battery Prediction

    func updateBatteryPrediction() {
        guard battery > 0 else { return }

        let now = Date()
        batteryHistory.append((date: now, level: battery))

        // Keep last 48 hours of data
        batteryHistory = batteryHistory.filter { now.timeIntervalSince($0.date) < 48 * 3600 }

        guard batteryHistory.count >= 3 else {
            DispatchQueue.main.async {
                self.batteryPrediction = "Collecting data..."
            }
            return
        }

        // Calculate drain rate (% per hour)
        let oldest = batteryHistory.first!
        let newest = batteryHistory.last!
        let hoursDiff = newest.date.timeIntervalSince(oldest.date) / 3600
        guard hoursDiff > 0.5 else { return } // Need at least 30 min of data

        let levelDiff = oldest.level - newest.level
        let drainPerHour = levelDiff / hoursDiff

        if drainPerHour <= 0 {
            // Charging or stable
            DispatchQueue.main.async {
                self.batteryPrediction = self.isCharging ? "⚡ Charging" : "Stable"
            }
            return
        }

        let hoursLeft = battery / drainPerHour
        let chargeTime = now.addingTimeInterval(hoursLeft * 3600)

        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"

        let prediction: String
        if hoursLeft < 1 {
            prediction = "⚠️ ~\(Int(hoursLeft * 60))min left"
        } else if hoursLeft < 24 {
            prediction = "🔋 ~\(Int(hoursLeft))h left (charge by \(fmt.string(from: chargeTime)))"
        } else {
            prediction = "🔋 \(Int(hoursLeft))h+ left"
        }

        DispatchQueue.main.async {
            self.batteryPrediction = prediction
        }
    }

    private func handleData(_ packet: WhoopPacket) {
        // v70 — All-streams diagnostics. Count every packet by type, regardless
        // of whether we have a decoder for it. Surfaces stream activity to
        // SettingsView's "All Streams" card so power-user mode can be verified.
        let pType = Int(packet.type)
        pendingTypeCounts[pType, default: 0] += 1
        if !typeCountsFlushScheduled {
            typeCountsFlushScheduled = true
            bleQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self else { return }
                let counts = self.pendingTypeCounts
                self.pendingTypeCounts.removeAll()
                self.typeCountsFlushScheduled = false
                let seenAt = Date()
                DispatchQueue.main.async {
                    var totals = self.packetTypeCounts
                    var seen = self.packetTypeLastSeen
                    for (t, c) in counts { totals[t, default: 0] += c; seen[t] = seenAt }
                    self.packetTypeCounts = totals
                    self.packetTypeLastSeen = seen
                }
            }
        }

        // Log non-realtime packets for debugging history sync
        if isDownloadingHistory && packet.type != PacketType.realtimeData.rawValue {
            log("SYNC DATA: type=\(packet.type) cmd=\(packet.cmd) len=\(packet.data.count)")
            if packet.type != PacketType.metadata.rawValue && packet.type != PacketType.commandResponse.rawValue {
                historyBatchKinds[packet.type, default: 0] += 1
            }
        }

        if packet.type == PacketType.realtimeData.rawValue {
            guard let reading = WhoopProtocol.parseHRData(cmd: packet.cmd, data: packet.data) else { return }

            if reading.heartRate > 0 {
                lastLivePulseAt = Date()
                lastLivePulseBpm = Int(reading.heartRate)
                StrapWatchdog.shared.fed()
                DispatchQueue.main.async {
                    self.heartRate = Int(reading.heartRate)
                    self.readingsToday += 1
                }

                // Feed HR to health engine (sleep stage + smart alarm + strain + body battery)
                healthEngine.addHRReading(Int(reading.heartRate))
                SteadyZoneCoach.shared.feed(Int(reading.heartRate))
                JogZoneCoach.shared.feed(Int(reading.heartRate))
                GymRestCoach.shared.feed(Int(reading.heartRate))
                pollActiveNapIfNeeded()
                if wristSleep.add(hr: Int(reading.heartRate), hasBeats: !reading.rrIntervals.isEmpty, at: Date()),
                   let d = try? JSONEncoder().encode(wristSleep) {
                    UserDefaults.standard.set(d, forKey: Self.wristSleepKey)
                }
                pollPartnerTouchIfNeeded()
                sampleRSSI()
                healthEngine.updateStrain(hr: Int(reading.heartRate))
                healthEngine.updateBodyBattery(hr: Int(reading.heartRate))

                // EXPERIMENTAL biostate: throttled (5-min) change-check → lockscreen notif
                BiostateNotifier.shared.noteTick()

                // Track daytime HR for nocturnal dip calculation (awake + no exercise)
                if !healthEngine.sleepDetected && manualActivityType == nil {
                    healthEngine.addDaytimeHRReading(Double(reading.heartRate))
                }

                // Recovery is morning-locked (computeRecovery is no-op until next sleep-end).
                // We still call it occasionally so that if (a) wake-up handler missed and
                // (b) it's past 14:00 local, the fallback path kicks in.
                if readingsToday % 30 == 0 {
                    healthEngine.computeRecoveryFallbackIfNeeded()
                }

                for rr in reading.rrIntervals {
                    healthEngine.addRRInterval(Double(rr))
                }

                // Track sleep onset time
                if healthEngine.sleepDetected && lastSleepOnsetTime == nil {
                    lastSleepOnsetTime = Date()
                } else if !healthEngine.sleepDetected && lastSleepOnsetTime != nil {
                    // Will be consumed by wake-up handler, then reset
                }

                // v70 — power-user always-on mode. Previously: IMU auto-disabled
                // 8-22 to save Whoop battery. Per Fabi's spec (2026-05-06):
                // "I don't care if I have to charge every third day, as long as
                // the data is great". Keep IMU streaming continuously. The
                // enable-IMU command (cmd 106) is already sent on every connect
                // in startRealtimeStreaming, so we just stop disabling it here.
                // v115: only when raw capture is opted in. Re-arming here undid the raw-off sent at
                // connect, so the strap recorded 1.9 KB IMU frames into history and downloads crawled.
                if !imuActive && rawCaptureEnabled {
                    enableIMUForSleep()  // misnomer now — also fires when awake
                }

                // Feed to activity detector
                activityDetector.processReading(
                    hr: Int(reading.heartRate),
                    rmssd: healthEngine.currentRMSSD,
                    timestamp: Date()
                )

                // Live Activity ticks on EVERY reading — that's the whole
                // point of moving live HR off widgets. Lock-screen Live
                // Activities can update at packet cadence (5-10s) without
                // hitting any rate limit. Widget sync stays on the 60s
                // interval since iOS rate-limits widget reloads regardless.
                updateLiveActivity()

                sharedDataSyncCounter += 1
                if sharedDataSyncCounter >= 6 {
                    sharedDataSyncCounter = 0
                    syncSharedHealthData()
                }

                pendingReadings.append(reading)
                // v138: do NOT save the last-sync timestamp on every packet. That
                // per-tick write was the clobber that drove gap_min=0 — on reconnect
                // it had already advanced to ~now, so the gap-check saw no gap and
                // skipped backfill. The timestamp is now saved only where it means
                // "we are caught up": history-download completion + clean disconnect.
                lastDataReceived = Date()  // Watchdog: mark data alive

                // v141 — DRAIN ON THE WAKE WINDOW (the real gap fix).
                // The main-runloop pushTimer is FROZEN while the app is suspended,
                // so on a backgrounded phone (evening, pocket, screen off, media
                // playing) it never fires — readings pile up in pendingReadings in
                // RAM and are lost when iOS reclaims the app. That was ~7.7h/day of
                // loss, peaking in active/evening hours. But CoreBluetooth still
                // wakes us per notification (bluetooth-central bg mode), and this
                // callback runs on bleQueue, which is alive during that wake. So we
                // drain here, at the source rate cadence, independent of the timer
                // AND independent of whether the audio keep-alive is still alive.
                // This is the "app as periodic drain" model the BLE architecture
                // research prescribed — stop depending on staying unsuspended.
                if Date().timeIntervalSince(lastFlush) >= pushInterval {
                    flushReadingsOnQueue()
                }

                // v70 — TYPE-40 RAW CAPTURE.
                // On v1.1.41 firmware, type-40 packets are only 17 bytes (abbreviated HR).
                // Data0/data1 fields live in type-47 packets instead (see handleData's
                // type-47 branch below). We still push type-40 packets here for timeline
                // reconstruction — just with empty data0/data1 since those offsets
                // don't exist in the 17-byte format.
                realtimeRawSampleCounter += 1
                if realtimeRawSampleCounter % realtimeRawSampleEvery == 0 {
                    let fullHex = packet.data.map { String(format: "%02x", $0) }.joined()
                    // Extract data0/data1 only when packet is large enough; empty otherwise.
                    let hasDecodeFormat = packet.data.count >= 78
                    let data0Hex = hasDecodeFormat
                        ? packet.data[26..<45].map { String(format: "%02x", $0) }.joined()
                        : ""
                    let data1Hex = hasDecodeFormat
                        ? packet.data[48..<78].map { String(format: "%02x", $0) }.joined()
                        : ""

                    let state: String? = {
                        if healthEngine.sleepDetected { return "sleeping" }
                        if manualActivityType != nil  { return "active" }
                        if heartRate > 0 && heartRate < 80 { return "resting" }
                        return nil
                    }()

                    supabase.pushRealtimeRaw(
                        hr: Int(reading.heartRate),
                        rrIntervals: reading.rrIntervals.map { Int($0) },
                        data0Hex: data0Hex,
                        data1Hex: data1Hex,
                        fullHex: fullHex,
                        activityState: state,
                        packetType: Int(packet.type)
                    )
                }
            }
        } else if packet.type == PacketType.historicalData.rawValue {
            // v70 — Type-47 @ 93 bytes is the "decode_5c" full sensor packet.
            // We observed 131 of these today in history-sync bursts. Bytes [26..85]
            // carry 15 × IEEE-754 floats (accel / gyro / PPG channels likely).
            // Capture decoded form to whoop_realtime_raw before the normal history
            // path runs — two writers, no contention.
            if packet.data.count == 93,
               let decoded = WhoopProtocol.parseType47Packet(packet.data) {
                let fullHex = packet.data.map { String(format: "%02x", $0) }.joined()
                let data0Hex = packet.data[26..<45].map { String(format: "%02x", $0) }.joined()
                let data1Hex = packet.data[48..<78].map { String(format: "%02x", $0) }.joined()
                let state: String? = {
                    if healthEngine.sleepDetected { return "sleeping" }
                    if manualActivityType != nil  { return "active" }
                    if heartRate > 0 && heartRate < 80 { return "resting" }
                    return nil
                }()
                supabase.pushRealtimeRaw(
                    hr: heartRate,                                  // last known HR, not from this packet
                    rrIntervals: [],                                // type-47 doesn't carry RR
                    data0Hex: data0Hex,
                    data1Hex: data1Hex,
                    fullHex: fullHex,
                    activityState: state,
                    packetType: Int(packet.type),
                    seq: Int(decoded.seq),
                    counter: Int(decoded.counter),
                    timestampUnix: Int64(decoded.timestamp),
                    timestampFrac: Int64(decoded.timestampFrac),
                    parsedFloats: decoded.floats
                )
            }
            handleHistoryData(packet)
        } else if packet.type == PacketType.metadata.rawValue {
            // v68 — Type 49 is overloaded: during history sync it's start/end markers,
            // during live streaming it's the "decode_1c subtype 0x31" skin-temperature
            // packet (bytes [4..9] = int48 LE / 100,000 = °C).
            // Source: bWanShiTong/reverse-engineering-whoop misc.py → decode_1c.
            //
            // Prefer temperature decode when not syncing history; if the value lands
            // outside the body-temp range, fall through to the history handler so we
            // don't silently swallow real metadata frames.

            // Diagnostic: count ALL type-49 packets, regardless of state. Lets
            // the Skin Temp diagnostics card distinguish "packets arrive but
            // gated" from "no packets ever".
            DispatchQueue.main.async { self.totalType49PacketsSeen += 1 }

            // v250: cmd 1/2/3 on type-49 are history start/end/complete metadata frames whose
            // bytes [4..9] hold a counter near 0x320000 (~32.77), not skin temperature.
            if !isDownloadingHistory,
               packet.cmd != 1 && packet.cmd != 2 && packet.cmd != 3,
               let tempC = WhoopProtocol.parseRealtimeTemperature(data: packet.data),
               acceptSkinTemp(tempC) {
                let hex = packet.data.map { String(format: "%02X", $0) }.joined(separator: " ")
                LucidLog.log("BLE", "Type-49 temp parsed: \(String(format: "%.2f", tempC))°C from \(packet.data.count) bytes")
                DispatchQueue.main.async {
                    self.skinTemperature = tempC
                    self.skinTempHistory.append((temp: tempC, time: Date()))
                    // Keep last 12 hours only.
                    let cutoff = Date().addingTimeInterval(-12 * 3600)
                    self.skinTempHistory = self.skinTempHistory.filter { $0.time > cutoff }
                    self.lastTempEventAt = Date()
                    self.lastTempRawHex = hex
                    self.lastTempEventSource = "type-49 metadata"
                    self.totalTempEventsReceived += 1
                }
                supabase.pushWhoopEvent(
                    type: "skin_temp_celsius",
                    data: ["temp_c": tempC]
                )
            } else {
                handleHistoryMetadata(packet)
            }
        } else if packet.type == PacketType.event.rawValue {
            handleEvent(packet)
        } else if packet.type == PacketType.imuRealtime.rawValue || packet.type == 51 {
            handleIMUData(packet)
        } else if packet.type == PacketType.consoleLogs.rawValue {
            let printable = packet.data.filter { ($0 >= 0x20 && $0 < 0x7F) || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }
            let logText = String(data: printable, encoding: .ascii) ?? ""
            let lower = logText.lowercased()
            let isImportant = lower.contains("err") || lower.contains("fault") || lower.contains("assert")
                || lower.contains("panic") || lower.contains("afe") || lower.contains("reset")
            let now = Date()
            guard isImportant || (!LiveWorkout.isOn && now.timeIntervalSince(lastRoutineConsolePushAt) >= 300) else { return }
            if !isImportant { lastRoutineConsolePushAt = now }
            let hex = packet.data.prefix(64).map { String(format: "%02x", $0) }.joined(separator: " ")
            if !logText.isEmpty || packet.data.count > 0 {
                supabase.pushWhoopEvent(
                    type: "console_log",
                    data: ["text": logText, "hex_prefix": hex, "length": packet.data.count],
                    rawBytes: packet.data
                )
            }
        } else if packet.type == PacketType.realtimeRawData.rawValue {
            // v101 — type-43 cmd-41 is the IMU on this firmware: ~1917-byte frame,
            // 100 samples/axis at ~100 Hz, s16 LE arrays (wearable RE doc, on-device
            // verified). Route it into the same ingest pipeline as type-51.
            if packet.cmd == 41 {
                let imuFrames = WhoopProtocol.parseIMUArrayFrame(data: packet.data)
                if !imuFrames.isEmpty {
                    imuSampleCount += 1
                    ingestIMUFrames(imuFrames)
                    if imuSampleCount <= 5 {
                        supabase.pushDebugLog(key: "imu43_frame_\(imuSampleCount)",
                                              value: "len=\(packet.data.count) frames=\(imuFrames.count)")
                    }
                } else {
                    supabase.pushWhoopEvent(
                        type: "raw_imu_frame_unparsed",
                        data: ["length": packet.data.count],
                        rawBytes: packet.data.prefix(256)
                    )
                }
                return
            }
            // Raw optical (PPG) — MAX86171 FIFO format decoded per datasheet.
            let samples = WhoopProtocol.parsePPGPacket(cmd: packet.cmd, data: packet.data)
            if !samples.isEmpty {
                // Group by channel so one row carries one sample-tick's 5 channel values
                // when possible. For now push one row per sample (simpler, small volume).
                let now = Date()
                let rows: [[String: Any]] = samples.map { s in
                    var row: [String: Any] = [
                        "recorded_at": ISO8601DateFormatter().string(from: now)
                    ]
                    switch s.channel {
                    case .green1, .green2, .green3: row["ppg_green1"] = Int(s.adc)
                    case .red: row["ppg_red"] = Int(s.adc)
                    case .infrared: row["ppg_ir"] = Int(s.adc)
                    case .unknown: break
                    }
                    return row
                }
                supabase.pushWhoopOpticalBatch(rows)
            } else {
                // Fallback — decoder didn't produce samples, keep raw bytes for later.
                supabase.pushWhoopEvent(
                    type: "raw_optical_frame_unparsed",
                    data: ["length": packet.data.count],
                    rawBytes: packet.data
                )
            }
        } else if packet.type == PacketType.imuHistorical.rawValue {
            // Historical IMU — push raw for now, fold into whoop_imu once format confirmed.
            supabase.pushWhoopEvent(
                type: "imu_historical_frame",
                data: ["length": packet.data.count],
                rawBytes: packet.data
            )
        } else {
            // Log unknown packet types (may reveal IMU if type isn't 51)
            if !isDownloadingHistory {
                log("DATA: type=\(packet.type) cmd=\(packet.cmd) len=\(packet.data.count)")
                // Log first few bytes for unknown types to help decode
                if packet.data.count > 0 {
                    let hex = packet.data.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
                    log("  HEX: \(hex)")
                }
            } else if historyRawCaptureCount < 40 {
                // v113 — during history sync we previously dropped non-47/49 packets
                // SILENTLY. If firmware 41.x routes HR history through a different
                // packet type, that's exactly the byte stream we need — capture it
                // (bounded, shared budget) instead of swallowing it.
                historyRawCaptureCount += 1
                let hex = packet.data.prefix(96).map { String(format: "%02x", $0) }.joined()
                supabase.pushDebugLog(
                    key: "history_misc_packet",
                    value: "n=\(historyRawCaptureCount) type=\(packet.type) seq=\(packet.seq) cmd=\(packet.cmd) len=\(packet.data.count) hex=\(hex)"
                )
            }
            // Capture unknown packets when optical mode is active — may contain SpO2 data
            captureOpticalPacket(type: packet.type, cmd: packet.cmd, data: packet.data)
        }
    }

    // MARK: - IMU Data Handling

    /// v70 — always-on IMU streaming. Was gated to 22:00-08:00 sleep window
    /// for Whoop battery; per Fabi's power-user spec, drop the gate so we
    /// stream continuously. Battery cost ~3-5%/hr per BatteryDiagnosticsCard.
    func enableIMUForSleep() {
        if !imuActive {
            testIMU(true)
            DispatchQueue.main.async { self.imuActive = true }
            log("[IMU] Enabled (power-user always-on mode)")
        }
    }

    /// Disable IMU when not needed (saves battery)
    func disableIMU() {
        if imuActive {
            testIMU(false)
            DispatchQueue.main.async { self.imuActive = false }
            log("[IMU] Disabled")
        }
    }

    // Its own typed function: written inline, the slower Intel build machine gives up on the types.
    private static func vectorLength(_ x: Double, _ y: Double, _ z: Double) -> Double {
        let sum: Double = x * x + y * y + z * z
        return sum.squareRoot()
    }

    private func handleIMUData(_ packet: WhoopPacket) {
        imuSampleCount += 1
        let d = packet.data

        // Try the v66 multi-frame parser first — handles batched 52 Hz frames with timestamp header.
        let frames = WhoopProtocol.parseIMUPacket(cmd: packet.cmd, data: d)

        if !frames.isEmpty {
            ingestIMUFrames(frames)
        } else if d.count >= 12 {
            // Legacy fallback: first 12 bytes as a single frame (no timestamp header).
            let accelX = Int16(d[0]) | (Int16(d[1]) << 8)
            let accelY = Int16(d[2]) | (Int16(d[3]) << 8)
            let accelZ = Int16(d[4]) | (Int16(d[5]) << 8)
            let gyroX  = Int16(d[6]) | (Int16(d[7]) << 8)
            let gyroY  = Int16(d[8]) | (Int16(d[9]) << 8)
            let gyroZ  = Int16(d[10]) | (Int16(d[11]) << 8)

            let accelMag = Self.vectorLength(Double(accelX), Double(accelY), Double(accelZ))
            let gyroMag = Self.vectorLength(Double(gyroX), Double(gyroY), Double(gyroZ))
            healthEngine.addIMUReading(accelMagnitude: accelMag, gyroMagnitude: gyroMag)
            // v98 — same legacy path: cache the single-frame value so realtime_health
            // gets at least something rather than NULL when only the legacy parser fires.
            // Convert raw int16 magnitude back to ~mg-equivalent for column consistency.
            lastAccelMagMg = Int(accelMag / 8.192)
            lastMovementScore = min(1.0, abs(accelMag / 8.192 - 1000.0) / 2000.0)
            lastImuUpdate = Date()
        }

        // Debug log: first 10 packets + every 60s after that
        let now = Date()
        let shouldLog = imuSampleCount <= 10 || lastIMULog == nil || now.timeIntervalSince(lastIMULog!) > 60
        if shouldLog {
            lastIMULog = now
            let hex = d.prefix(24).map { String(format: "%02x", $0) }.joined(separator: " ")
            log("[IMU] #\(imuSampleCount) type=\(packet.type) cmd=\(packet.cmd) len=\(d.count) frames=\(frames.count) hex=\(hex)")
            if imuSampleCount <= 5 {
                supabase.pushDebugLog(key: "imu_raw_\(imuSampleCount)", value: "type=\(packet.type) cmd=\(packet.cmd) len=\(d.count) hex=\(hex)")
            }
        }
    }

    /// Shared IMU ingest — fed by type-51 batches AND type-43 cmd-41 array frames.
    private func ingestIMUFrames(_ frames: [WhoopProtocol.IMUFrame]) {
        // Feed each frame to the health engine for movement-aware sleep staging.
        for f in frames {
            let accelMag = Double(f.accelMagnitudeMg) * 8.192   // back to int16 magnitude scale
            let gyroMag = Self.vectorLength(Double(f.gyroX), Double(f.gyroY), Double(f.gyroZ))
            healthEngine.addIMUReading(accelMagnitude: accelMag, gyroMagnitude: gyroMag)
        }
        // v98 — cache mean of this batch for the next realtime_health push.
        // Mean over the batch (not last frame) smooths out single-frame jitter.
        let count = Double(frames.count)
        let meanMg = Int(frames.map { Double($0.accelMagnitudeMg) }.reduce(0, +) / count)
        let meanMove = frames.map { $0.movementScore }.reduce(0, +) / count
        lastAccelMagMg = meanMg
        lastMovementScore = meanMove
        lastImuUpdate = Date()

        // Buffer frames for Supabase — decimated flush every 1s or 60 frames.
        imuBuffer.append(contentsOf: frames)
        let now = Date()
        if imuBuffer.count >= imuFlushMaxFrames || now.timeIntervalSince(lastImuFlush) >= imuFlushInterval {
            flushIMUBufferToSupabase()
            lastImuFlush = now
        }
    }

    /// Average the IMU buffer down to a single row and push to whoop_imu.
    /// 52 Hz → ~1 Hz keeps Supabase usage sane while still giving us movement signal.
    private func flushIMUBufferToSupabase() {
        guard !imuBuffer.isEmpty else { return }
        let frames = imuBuffer
        imuBuffer.removeAll(keepingCapacity: true)

        let count = Double(frames.count)
        let meanAx = Int(frames.map { Double($0.accelX) }.reduce(0, +) / count)
        let meanAy = Int(frames.map { Double($0.accelY) }.reduce(0, +) / count)
        let meanAz = Int(frames.map { Double($0.accelZ) }.reduce(0, +) / count)
        let meanGx = Int(frames.map { Double($0.gyroX) }.reduce(0, +) / count)
        let meanGy = Int(frames.map { Double($0.gyroY) }.reduce(0, +) / count)
        let meanGz = Int(frames.map { Double($0.gyroZ) }.reduce(0, +) / count)
        let meanMag = Int(frames.map { Double($0.accelMagnitudeMg) }.reduce(0, +) / count)
        let meanMove = frames.map { $0.movementScore }.reduce(0, +) / count

        let row: [String: Any] = [
            "recorded_at": ISO8601DateFormatter().string(from: Date()),
            "accel_x": meanAx,
            "accel_y": meanAy,
            "accel_z": meanAz,
            "gyro_x": meanGx,
            "gyro_y": meanGy,
            "gyro_z": meanGz,
            "accel_mag_mg": meanMag,
            "movement_score": meanMove,
            "sample_rate_hz": 52
        ]
        supabase.pushWhoopIMUBatch([row])
    }

    // MARK: - Start of private-var storage for IMU buffer is above; nothing new here.
}


// MARK: - v115 strap silence alarm

/// Dead man's switch for the live stream. Every accepted live reading pushes two pending local
/// notifications into the future (10 and 40 min after it). If anything stops the stream (the app
/// crashed or iOS ended it, Bluetooth down, strap off the wrist or empty, live HR paused by a history
/// download) nothing pushes them again and iOS delivers them, even with the app dead. Their text is
/// the last thing the app saw. Between 22:00 and 08:00 they arrive without sound.
final class StrapWatchdog {
    static let shared = StrapWatchdog()
    weak var supabase: SupabaseClient?

    private let lastLiveKey = "strap_last_live_at"
    private static let streaming = "Nothing went wrong before that, so the app itself stopped: a crash, or iOS ended it."
    private let lock = NSLock()
    private var lastArmed = Date.distantPast
    private var lastLive: Date?
    private var state = StrapWatchdog.streaming
    private var explainPending = false
    private var disarmed = false   // a deliberate disconnect: no alarm until the next live reading

    private static let hm: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private init() {}

    /// Every accepted live reading. Re-arms at most once a minute.
    func fed() {
        let now = Date()
        lock.lock()
        let previous = lastLive ?? (UserDefaults.standard.object(forKey: lastLiveKey) as? Date)
        lastLive = now
        let due = now.timeIntervalSince(lastArmed) >= 60 || state != Self.streaming || disarmed
        if due {
            lastArmed = now
            state = Self.streaming
            disarmed = false
        }
        lock.unlock()
        guard due else { return }
        UserDefaults.standard.set(now, forKey: lastLiveKey)
        arm(from: now, lastLive: now, state: Self.streaming)
        if let previous, now.timeIntervalSince(previous) >= 30 * 60 {
            explainSilence()
        }
    }

    /// Something changed the story (disconnect, history download, Bluetooth off): the pending alarm now says so.
    func note(_ newState: String) {
        lock.lock()
        state = newState
        let live = lastLive ?? (UserDefaults.standard.object(forKey: lastLiveKey) as? Date)
        let off = disarmed
        lock.unlock()
        guard let live, !off else { return }
        arm(from: live, lastLive: live, state: newState)
    }

    /// v115: a history batch arrived. The strap is alive even though live heart rate is paused for the
    /// download, so the alarm counts from now. Re-arms at most once a minute.
    func historyAlive() {
        let now = Date()
        lock.lock()
        let due = now.timeIntervalSince(lastArmed) >= 60 && !disarmed
        if due { lastArmed = now }
        let st = state
        let live = lastLive ?? (UserDefaults.standard.object(forKey: lastLiveKey) as? Date) ?? now
        lock.unlock()
        if due { arm(from: now, lastLive: live, state: st) }
    }

    /// v115: the user disconnected on purpose. Drop the pending alarms until the strap streams again.
    func disarm() {
        lock.lock()
        disarmed = true
        lock.unlock()
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ["strap-silent-10", "strap-silent-40"])
    }

    private func arm(from base: Date, lastLive: Date, state: String) {
        let center = UNUserNotificationCenter.current()
        let seen = Self.hm.string(from: lastLive)
        for (id, minutes) in [("strap-silent-10", 10.0), ("strap-silent-40", 40.0)] {
            let fire = base.addingTimeInterval(minutes * 60)
            let wait = fire.timeIntervalSinceNow
            guard wait > 1 else { continue }
            let content = UNMutableNotificationContent()
            content.title = minutes < 30 ? "Strap silent for 10 min" : "Still no strap data after 40 min"
            content.body = "Last heart rate \(seen). \(state) Open Keled Health to reconnect."
            content.threadIdentifier = "strap-watchdog"
            let hour = Calendar.current.component(.hour, from: fire)
            if hour >= 22 || hour < 8 {
                content.sound = nil
                content.interruptionLevel = .passive
            } else {
                content.sound = .default
                content.interruptionLevel = .timeSensitive
            }
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: wait, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    /// After a silence of 30+ min, ask the server why (strap_outage_latest) once its classifier has the
    /// heartbeats from both sides, and say it in one notification.
    private func explainSilence() {
        lock.lock()
        let already = explainPending
        explainPending = true
        lock.unlock()
        guard !already else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 240) { [weak self] in
            Task {
                guard let self else { return }
                let line = await self.supabase?.fetchStrapOutageLine()
                self.lock.lock()
                self.explainPending = false
                self.lock.unlock()
                guard let line, !line.isEmpty else { return }
                let content = UNMutableNotificationContent()
                content.title = "Strap back after a silence"
                content.body = line
                content.threadIdentifier = "strap-watchdog"
                content.sound = nil
                content.interruptionLevel = .active
                try? await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: "strap-explained", content: content, trigger: nil))
            }
        }
    }
}

// MARK: - v115 crash and exit diagnostics

/// Crash reports, hangs and iOS exit reasons reach the server without anyone tapping "Share":
/// MetricKit hands a crash to the app on its next launch, and the daily metric payload counts how
/// often iOS ended the app and why (memory, CPU, watchdog, background task timeout).
final class AppDiagnostics: NSObject, MXMetricManagerSubscriber {
    static let shared = AppDiagnostics()
    private weak var ble: BLEManager?
    private var started = false

    func start(_ ble: BLEManager) {
        guard !started else { return }
        started = true
        self.ble = ble
        MXMetricManager.shared.add(self)
        let past = MXMetricManager.shared.pastDiagnosticPayloads
        if !past.isEmpty { didReceive(past) }
    }

    static func executableBaseHex() -> String {
        guard let hdr = _dyld_get_image_header(0) else { return "unknown" }
        return String(format: "0x%llx", UInt64(UInt(bitPattern: hdr)))
    }

    /// Strips email addresses and raw biometric numbers from crash/diagnostic metadata (App Store 5.1.3 & GDPR).
    static func scrubPII(_ text: String) -> String {
        var out = text
        if let mailRe = try? NSRegularExpression(pattern: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", options: [.caseInsensitive]) {
            out = mailRe.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "[redacted-email]")
        }
        if let bioRe = try? NSRegularExpression(pattern: "\\b(hr|rr|hrv|rmssd|sleep_stage)=[^\\s,\"]+", options: [.caseInsensitive]) {
            out = bioRe.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1=[redacted]")
        }
        return out
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        didReceive(payloads, forceUpload: false)
    }

    func didReceive(_ payloads: [MXDiagnosticPayload], forceUpload: Bool) {
        guard let ble else { return }
        let iso = ISO8601DateFormatter()
        let ud = UserDefaults.standard
        let seenEnd = ud.double(forKey: "mx_diag_last_end")
        let fresh = forceUpload ? Array(payloads.suffix(1)) : payloads.filter { $0.timeStampEnd.timeIntervalSince1970 > seenEnd }
        if !forceUpload, let newest = fresh.map({ $0.timeStampEnd.timeIntervalSince1970 }).max() {
            ud.set(newest, forKey: "mx_diag_last_end")
        }
        let base = Self.executableBaseHex()
        for p in fresh {
            let window = "at=\(iso.string(from: p.timeStampBegin)) end=\(iso.string(from: p.timeStampEnd))"
            for c in p.crashDiagnostics ?? [] {
                let rawLine = "\(window) type=\(c.exceptionType?.stringValue ?? "-") code=\(c.exceptionCode?.stringValue ?? "-")"
                    + " signal=\(c.signal?.stringValue ?? "-") build=\(c.metaData.applicationBuildVersion)"
                    + " commit=\(BuildInfo.commitHash) image_base=\(base)"
                    + " reason=\(c.terminationReason ?? "-")"
                let line = Self.scrubPII(rawLine)
                ble.log("💥 Crash report from an earlier run: \(line)")
                ble.supabase.pushDebugLog(key: "app_crash", value: line)
            }
            for h in p.hangDiagnostics ?? [] {
                let secs = h.hangDuration.converted(to: .seconds).value
                ble.supabase.pushDebugLog(key: "app_hang", value: "\(window) build=\(h.metaData.applicationBuildVersion) commit=\(BuildInfo.commitHash) seconds=\(String(format: "%.1f", secs))")
            }
            if let json = String(data: p.jsonRepresentation(), encoding: .utf8) {
                ble.supabase.pushDebugLog(key: "metrickit_diagnostic", value: Self.scrubPII(String(json.prefix(400_000))))
            }
        }
    }

    func didReceive(_ payloads: [MXMetricPayload]) {
        guard let ble else { return }
        for p in payloads {
            guard let obj = (try? JSONSerialization.jsonObject(with: p.jsonRepresentation())) as? [String: Any] else { continue }
            var out: [String: Any] = [:]
            out["timeStampBegin"] = obj["timeStampBegin"]
            out["timeStampEnd"] = obj["timeStampEnd"]
            out["applicationExitMetrics"] = obj["applicationExitMetrics"]
            out["memoryMetrics"] = obj["memoryMetrics"]
            out["cpuMetrics"] = obj["cpuMetrics"]
            out["applicationTimeMetrics"] = obj["applicationTimeMetrics"]
            if let data = try? JSONSerialization.data(withJSONObject: out),
               let text = String(data: data, encoding: .utf8) {
                ble.supabase.pushDebugLog(key: "metrickit_exits", value: text)
            }
        }
    }
}
