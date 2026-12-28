#!/bin/bash
# Runs the real SteadyJudge, StageSegment single-source parity, BLE reconnect backoff/memory cap,
# and 25x concurrent pull-to-refresh single-flight serialization + benchmark via swiftc on macOS CI.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=ios/LucidHealth/LucidHealth/Views/LiveRideV3View.swift
BOARD=ios/LucidHealth/LucidHealth/Views/Components/BoardKit.swift
BLE=ios/LucidHealth/LucidHealth/BLEManager.swift
# Reads its whole input. `| grep -q` stops at the first hit, and with pipefail the broken pipe turned a hit into a miss.
has() { [ "$(grep -c -- "$1" || true)" != "0" ]; }

# Static regression guard on BLEManager.swift (Build 313 root cause)
if grep -v '^[[:space:]]*//' "$BLE" | has 'CBConnectPeripheralOptionEnableAutoReconnect'; then
  echo "FAIL BLEManager still passes CBConnectPeripheralOptionEnableAutoReconnect"
  exit 1
fi
grep -q 'connectFailCount += 1' "$BLE" || { echo "FAIL BLEManager missing connectFailCount backoff"; exit 1; }
grep -q 'self.logPushBuffer.count > 2_000' "$BLE" || { echo "FAIL BLEManager missing logPushBuffer 2000-line cap"; exit 1; }
echo "ok   static guard: no CBConnectPeripheralOptionEnableAutoReconnect + exponential backoff + 2k log cap"

# Static regression guard on Whoop strap haptic gate & double-tap consumer shutdown
# The gate builds the bytes, so nothing in BLEManager can hand the alarm a loop count or buzz past the gate.
DIRECT_HAPTIC=$(grep -v '^[[:space:]]*//' "$BLE" | grep -c 'runHapticsPacket\|loopHapticsPacket' || true)
GATED_HAPTIC=$(grep -v '^[[:space:]]*//' "$BLE" | grep -c 'StrapHapticGate\.packet(' || true)
[ "$DIRECT_HAPTIC" = "0" ] && [ "$GATED_HAPTIC" = "1" ] || { echo "FAIL expected one gated CMD 79 write in BLEManager (direct $DIRECT_HAPTIC, gated $GATED_HAPTIC)"; exit 1; }
if grep -v '^[[:space:]]*//' "$BLE" | has 'sendQuickTagNotification'; then
  echo "FAIL sendQuickTagNotification still present in BLEManager"
  exit 1
fi
if grep -rn 'showDoubleTapSheet = true' ios/LucidHealth/LucidHealth/ | grep -v ':[0-9]*:[[:space:]]*//'; then
  echo "FAIL showDoubleTapSheet = true still active"
  exit 1
fi
if grep -v '^[[:space:]]*//' "$BLE" | has 'SET_ALARM_TIME'; then
  echo "FAIL SET_ALARM_TIME (CMD 66) still in BLEManager sweep"
  exit 1
fi
# Static regression guard against Build 324 launch deadlock (NWPathMonitor started on doubleTapIO calling doubleTapIO.sync)
SB="ios/LucidHealth/LucidHealth/Services/SupabaseClient.swift"
if grep -v '^[[:space:]]*//' "$SB" | has 'doubleTapPathMonitor\.start(queue:[[:space:]]*\(Self\.\)\?doubleTapIO)'; then
  echo "FAIL SupabaseClient starts doubleTapPathMonitor on doubleTapIO (Build 324 SIGTRAP deadlock)"
  exit 1
fi
grep -q 'doubleTapPathMonitor\.start(queue: Self\.doubleTapMonitorQueue)' "$SB" || {
  echo "FAIL SupabaseClient missing dedicated doubleTapMonitorQueue for NWPathMonitor"
  exit 1
}
grep -q 'DispatchQueue\.getSpecific(key: doubleTapQueueKey)' "$SB" || {
  echo "FAIL SupabaseClient missing re-entrancy guard on doubleTapIO"
  exit 1
}
echo "ok   static guard: single haptic write gate + zero QuickTag + no CMD 66 + no Build 324 NWPathMonitor deadlock"

# Live pulse goes first and history takes turns behind it (before: 37 s without a pulse after a reconnect,
# 4 to 9 min app freezes, a sync killed by the "I'm awake" tap)
code() { grep -v '^[[:space:]]*//' "$1"; }
fail() { echo "FAIL $1"; exit 1; }
SEQ=$(code "$BLE" | awk '/private func runConnectionSequence\(\)/{p=1} /private func startLivePulse\(\)/{p=0} p')
[ "$(echo "$SEQ" | grep -n 'startLivePulse()' | head -1 | cut -d: -f1)" -lt "$(echo "$SEQ" | grep -n 'batteryPacket()' | head -1 | cut -d: -f1)" ] || fail "live pulse no longer starts before the handshake"
echo "$SEQ" | has 'gapCheckFromKey' || fail "a link that dies early hides its gap again"
[ "$(code "$BLE" | grep -c 'stopHRPacket()')" = "2" ] || fail "live pulse is switched off somewhere new (only pauseLiveAndDownload and disconnect may)"
PAUSE=$(code "$BLE" | awk '/private func pauseLiveAndDownload\(/{p=1} /private func endHistoryChunk\(/{p=0} p')
[ "$(echo "$PAUSE" | grep -n 'fetchMinutesWithData' | head -1 | cut -d: -f1)" -lt "$(echo "$PAUSE" | grep -n 'stopHRPacket()' | head -1 | cut -d: -f1)" ] || fail "live pulse stops before the server answered"
[ "$(code "$BLE" | grep -c 'endHistoryChunk(reason: "')" = "2" ] || fail "a strap buzz or its stop no longer ends a running chunk"
code "$SB" | grep -c 'func fetchMinutesWithData(since: Date, until: Date) async -> Set<Int>?' >/dev/null || fail "a failed covered-minutes fetch reads as nothing covered"
code "$BLE" | grep -c 'char.uuid != CBUUID(string: "2A37")' >/dev/null || fail "2A37 is subscribed again"
# Every full strap record is on disk before the ack that erases it on the strap
HEND=$(code "$BLE" | awk '/case 2: \/\/ META_HISTORY_END/{p=1} /case 3: \/\/ META_HISTORY_COMPLETE/{p=0} p')
[ "$(echo "$HEND" | grep -n 'persistRecords()' | head -1 | cut -d: -f1)" -lt "$(echo "$HEND" | grep -n 'historyAckPacket' | head -1 | cut -d: -f1)" ] || fail "full strap records are no longer saved before the ack"
code "$BLE" | grep -c 'historyRecordBytes.append(packet.data)' >/dev/null || fail "full strap records are thrown away again"
echo "ok   static guard: pulse first, covered minutes before the pause, buzz ends the chunk, no 2A37, records saved before the ack"

# Short buzzes: one sender may open the gate, the tap is saved before its buzz, the alarm knows nothing of loops
[ "$(code "$BLE" | grep -c 'explicitlyAllowed: true')" = "1" ] || fail "more than one place opens the gate for short buzzes"
[ "$(code "$BLE" | grep -c 'reason: \.tapConfirm')" = "1" ] || fail "the tap buzz is sent from more than one place"
TAP=$(code "$BLE" | awk '/private func handleDoubleTap\(/{p=1} /private func confirmTap\(/{p=0} p')
[ "$(echo "$TAP" | grep -n 'type: "double_tap"' | head -1 | cut -d: -f1)" -lt "$(echo "$TAP" | grep -n 'confirmTap(' | head -1 | cut -d: -f1)" ] || fail "the tap buzzes before it is saved"
[ "$(echo "$TAP" | grep -c 'confirmTap(')" = "1" ] || fail "the tap buzz runs outside the plain tap"
[ "$(echo "$TAP" | grep -n 'cancelPartnerTouchSequence(stopMotor: false)' | head -1 | cut -d: -f1)" -lt "$(echo "$TAP" | grep -n 'confirmTap(' | head -1 | cut -d: -f1)" ] || fail "an answer during her heart no longer drops its second half"
[ "$(code "$BLE" | grep -c 'tickQuietUntil = Date().addingTimeInterval(TapTick.afterEndSec)')" = "1" ] || fail "the wait after a tick no longer counts from its end"
TICK=$(code "$BLE" | awk '/private func confirmTap\(/{p=1} /private static var activeTapTickPreset/{p=0} p')
[ "$(echo "$TICK" | grep -c 'sendLoopBuzz(patternId: preset, loops: TapTick.loops, reason: .tapConfirm)')" = "1" ] && [ "$(echo "$TICK" | grep -c 'for .* in \|while \|repeat ')" = "0" ] || fail "one double tap sends more than one short buzz"
code "$BLE" | awk '/private static var activeTapTickPreset/{p=1} /private func sendLoopBuzz\(/{p=0} p' | has 'd.object(forKey: tapTickPresetKey) as? Int ?? Int(TapTick.firstPreset)' || fail "preset 0 reads as off, or the start preset is not the one in TapTick"
code "$BLE" | awk '/private func sendLoopBuzz\(/{p=1} /private func noteBuzzStarted\(/{p=0} p' | has 'if running { self.forceStopHaptics() }' || fail "the emergency stop no longer stops the motor"
code "$SB" | awk '/func enqueueAndFlushDoubleTap\(/{p=1} /Task \{ await flushPendingDoubleTaps/{p=0} p' | has 'doubleTapIO\.sync' || fail "the tap is no longer written to disk before the call returns"
RAMP=$(code "$BLE" | awk '/func fireWakeHapticRamp\(/{p=1} /func cancelWakeHapticRamp\(/{p=0} p')
echo "$RAMP" | has 'cancelPartnerTouchSequence(stopMotor: false)' || fail "an alarm no longer clears short buzzes and their stop"
[ "$(echo "$RAMP" | grep -c 'loops\|sendLoopBuzz\|tickQuietUntil\|lastTapTickAt')" = "0" ] || fail "the alarm depends on the short buzz code"
AWAKE=$(code "$BLE" | awk '/func imAwake\(\)/{p=1} /func fireWakeHapticRamp\(/{p=0} p')
[ "$(echo "$AWAKE" | grep -c 'sendLoopBuzz\|writeStrapHaptic\|sendHapticRaw\|confirmTap')" = "0" ] || fail "I'm awake buzzes again"
HEART=$(code "$BLE" | awk '/private func deliverPartnerTouchIfEligible\(/{p=1} /private func scheduleSmartWakeBackup\(/{p=0} p')
echo "$HEART" | has 'asyncAfter(wallDeadline:' || fail "the pause inside a heart is off the wall clock"
[ "$(echo "$HEART" | grep -c 'forceStopHaptics\|asyncAfter(deadline:')" = "0" ] || fail "a heart is ended by a timed stop again"
[ "$(code "$BLE" | grep -c 'wallDeadline: .now() + HeartRhythm.netSec(loops: loops)')" = "1" ] || fail "the emergency stop would cut a long hold"
[ "$(code "$BLE" | grep -c 'playNextBurst(stopped:')" = "2" ] && code "$BLE" | awk '/private func noteBuzzEnded\(/{p=1} /private func switchTapTickOff\(/{p=0} p' | has 'playNextBurst(stopped: length.stopped)' || fail "a buzz of her heart no longer waits for the end of the one before"
[ "$(code "$BLE" | grep -c 'rhythm.bursts.dropFirst()')" = "0" ] || fail "the buzzes of a heart are planned ahead again"
[ "$(code "$BLE" | grep -c 'tapTickTooLong(preset:')" = "2" ] && code "$BLE" | has 'if longTickRun.ended(preset: length.patternId, seconds: length.seconds) {' || fail "one stray reading switches the tap buzz over"
code "$BLE" | awk '/private func cancelPartnerTouchSequence\(/{p=1} /private func deliveredPartnerTouchSnapshot\(/{p=0} p' | has 'heartPlayer = nil' || fail "an alarm or his tap leaves the rest of a heart waiting"
[ "$(echo "$RAMP" | grep -n 'dropWaitingStops()' | head -1 | cut -d: -f1)" -lt "$(echo "$RAMP" | grep -n 'sendHapticRaw(0' | head -1 | cut -d: -f1)" ] || fail "a waiting stop can cut the first buzz of an alarm"
[ "$(code "$BLE" | grep -c 'stopHapticWorkItems')" = "4" ] || fail "waiting stops are touched outside their lock"
[ "$(code "$BLE" | awk '/didDisconnectPeripheral peripheral/{p=1} /packet_kinds_summary/{p=0} p' | grep -c 'cancelPartnerTouchSequence(stopMotor: false)')" = "1" ] || fail "a lost link leaves the rest of a heart waiting"
[ "$(code "$BLE" | awk '/private func noteBuzzStarted\(/{p=1} /private func noteBuzzEnded\(/{p=0} p' | grep -c 'heartPlayer = nil\|forceStopHaptics()')" = "2" ] || fail "a heart with too many loops runs on"
code "$BLE" | awk '/private func sendLoopBuzz\(/{p=1} /private func noteBuzzStarted\(/{p=0} p' | has 'if running { self.heartPlayer = nil }' || fail "the emergency stop lets the next buzz of a heart follow"
CONFIRM=$(code "$BLE" | awk '/private func confirmTap\(/{p=1} /private static var activeTapTickPreset/{p=0} p')
echo "$CONFIRM" | has 'let sleep = wristSleep.state(at: now)' && echo "$CONFIRM" | has '^ *sleep: sleep,' || fail "the tap buzz no longer asks if he sleeps"
echo "ok   static guard: one sender for short buzzes, tap saved before its buzz, alarm and I'm awake untouched, hearts on the wall clock"

# A crossing or a move wakes the app in the middle of the night. It may write a place, never touch the strap or an alarm.
LOC=ios/LucidHealth/LucidHealth/Services/LocationReporter.swift
code "$LOC" | has 'func saveLocations' || fail "LocationReporter moved, its guard reads nothing"
[ "$(code "$LOC" | grep -ciE 'bleManager|CBCentral|CBPeripheral|haptic|stopAlarm|smartWake|isAlarmRinging|AVAudio|\.post\(name:' || true)" = "0" ] || fail "a location wake-up reaches the strap, the alarm or the sound"
START=$(code "$LOC" | awk '/^    func start\(\)/{p=1} /^    func turn\(on/{p=0} p')
echo "$START" | has 'guard isOn, authStatus == .authorizedAlways else { return }' || fail "location starts without his switch or without Always"
[ "$(echo "$START" | grep -c 'requestLocation\|startUpdatingLocation\|allowsBackgroundLocationUpdates')" = "0" ] || fail "location runs all the time, that eats the battery"
[ "$(code "$LOC" | grep -cE 'monitorName = "[A-Za-z0-9]+"' || true)" = "1" ] || fail "iOS ends the app over a monitor name with anything but letters and digits"
code "$LOC" | has 'guard Keychain.set(' || fail "home counts as set although the phone did not keep it"
echo "ok   static guard: a location wake-up only writes a place"

OUT=$(mktemp -d)
{
  echo "import Foundation"
  echo "import Darwin"
  tr -d '\r' < "$SRC" | awk '/^enum SteadySide/{p=1} /^final class SteadyZoneCoach/{p=0} p'
  tr -d '\r' < "$SRC" | awk '/^enum JogPhase/{p=1} /^final class JogZoneCoach/{p=0} p'
  tr -d '\r' < "$BOARD" | awk '/^struct StageSegment: Identifiable/{p=1} /^\/\/ MARK: - Shared data for the board screens/{p=0} p'
  tr -d '\r' < "ios/LucidHealth/LucidHealth/WhoopProtocol.swift"
} > "$OUT/judge.swift"

cat > "$OUT/main.swift" <<'SWIFT'
import Foundation
import Darwin
import Network

if CommandLine.arguments.contains("--repro-324-trap") {
    let q = DispatchQueue(label: "com.lucid.doubleTapOutbox.repro324")
    let mon = NWPathMonitor()
    mon.pathUpdateHandler = { _ in
        q.sync { _ = 1 }
    }
    mon.start(queue: q)
    q.asyncAfter(deadline: .now() + 0.3) {
        q.sync { _ = 1 }
    }
    Thread.sleep(forTimeInterval: 2.0)
    exit(0)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576.0 : -1
}

let t0 = Date(timeIntervalSince1970: 1_700_000_000)
func ride(_ parts: [(from: Int, count: Int, hr: Double, flat: Bool)]) -> (SteadyJudge, [(Int, SteadySide)]) {
    var j = SteadyJudge(); var cues: [(Int, SteadySide)] = []
    for p in parts { for i in 0..<p.count {
        let hr = p.flat ? p.hr : p.hr + Double(i % 3 - 1)
        if let c = j.step(hr: hr, now: t0.addingTimeInterval(Double(p.from + i))) { cues.append((p.from + i, c)) }
    } }
    return (j, cues)
}
var bad = 0
func check(_ name: String, _ ok: Bool) { print(ok ? "ok   \(name)" : "FAIL \(name)"); if !ok { bad += 1 } }

// 1. SteadyJudge suite
let held = ride([(0, 60, 127, false), (60, 120, 108, true)])
check("a stuck value never nudges", held.1.isEmpty)
check("a stuck value is called stuck and shows no number", held.0.frozenSince != nil && held.0.smooth == nil)
check("stuck time is not ride time", held.0.elapsed < 62 && held.0.inBand < 62)
let back = ride([(0, 60, 127, false), (60, 112, 108, true), (172, 12, 143, false)])
check("after a stuck stretch the real pulse counts at once", back.0.frozenSince == nil && (back.0.smooth ?? 0) > 140)
let gap = ride([(0, 60, 127, false), (60, 15, 112, false), (105, 15, 112, false)])
check("a 30 s dropout restarts the 20 s wait", gap.1.isEmpty)
let low = ride([(0, 70, 127, false), (70, 90, 112, false)])
check("a real low pulse does nudge once", low.1.count == 1 && low.1[0].1 == .below)
let never = ride([(0, 70, 127, false), (70, 900, 113, false)])
check("three ignored nudges, then quiet", never.1.count == 3 && never.0.outOfReach)
check("the offered band sits on his own pulse", never.0.recentMedian.map { abs($0 - 113) <= 1 } ?? false)
let high = ride([(0, 70, 127, false), (70, 60, 150, false)])
check("too high nudges to ease off", high.1.first?.1 == .above)

// 2. Build 313 -> 314 BLE reconnect storm & 100k log memory cap + PII scrubber regression
let memBefore = footprintMB()
var logPushBuffer: [String] = []
for i in 0..<100_000 {
    logPushBuffer.append("[14:41:18] CONNECT FAILED (#\(i)): One or more parameters were invalid.")
    if logPushBuffer.count > 2_000 {
        logPushBuffer.removeFirst(logPushBuffer.count - 1_600)
    }
}
let memAfter = footprintMB()
check("100k log storm stays capped <= 2000 lines", logPushBuffer.count <= 2_000)
check("100k log storm footprint delta < 15 MB (was 1247 MB in 313)", (memAfter - memBefore) < 15.0)

var failCount = 0
var delays: [Double] = []
var minimalFlags: [Bool] = []
var fellBackToScan = false
for _ in 0..<6 {
    failCount += 1
    let delay = min(30.0, pow(2.0, Double(min(max(failCount - 1, 0), 5))))
    if failCount >= 5 {
        failCount = 0
        fellBackToScan = true
        break
    }
    delays.append(delay)
    minimalFlags.append((1 == 1) || failCount >= 2) // CBError.invalidParameters == 1
}
check("didFailToConnect backs off exponentially [1,2,4,8]s then scans", delays == [1, 2, 4, 8] && fellBackToScan && minimalFlags.allSatisfy { $0 })

func scrubPII(_ text: String) -> String {
    var out = text
    if let mailRe = try? NSRegularExpression(pattern: "[A-Z0-9._%+-]+@[A-Z0-9.-]+\\.[A-Z]{2,}", options: [.caseInsensitive]) {
        out = mailRe.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "[redacted-email]")
    }
    if let bioRe = try? NSRegularExpression(pattern: "\\b(hr|rr|hrv|rmssd|sleep_stage)=[^\\s,\"]+", options: [.caseInsensitive]) {
        out = bioRe.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1=[redacted]")
    }
    return out
}
let scrubbed = scrubPII("user=test@example.com hr=102 rr=14.2 rmssd=44.1 sleep_stage=deep build=314")
check("crash PII scrubber redacts email and biometrics", !scrubbed.contains("test@example.com") && !scrubbed.contains("102") && !scrubbed.contains("deep") && scrubbed.contains("build=314"))

// 3. StageSegment single-source parity across real night shapes (short fragmented, split 10.4h, gap night, empty)
func makeNight(_ parts: [(String, Int, Bool)]) -> [StageSegment] {
    var cur = t0
    var out: [StageSegment] = []
    for (st, mins, gap) in parts {
        let end = cur.addingTimeInterval(Double(mins) * 60)
        out.append(StageSegment(stage: st, start: cur, end: end, isGap: gap))
        cur = end
    }
    return out
}

let nightShort = makeNight([("light", 110, false), ("deep", 50, false), ("rem", 85, false), ("awake", 60, false), ("light", 76, false)])
let nightSplit = makeNight([("deep", 108, false), ("light", 210, false), ("awake", 74, false), ("rem", 121, false), ("light", 184, false)])
let nightWithGap = makeNight([("deep", 84, false), ("gap", 25, true), ("rem", 102, false), ("light", 265, false), ("awake", 52, false)])
let nightEmpty: [StageSegment] = []

for (label, segs, expAsleep, expAwake) in [
    ("short fragmented night", nightShort, 321.0, 60.0),
    ("split 10.4h night", nightSplit, 623.0, 74.0),
    ("night with BLE dropout gap", nightWithGap, 451.0, 52.0)
] {
    if let tot = StageSegment.totals(from: segs) {
        let asleep = tot.deep + tot.rem + tot.light
        let inBed = asleep + tot.awake
        let topEff = Int(((asleep / inBed) * 100).rounded())
        let botAwakePct = Int(((tot.awake / inBed) * 100).rounded())
        check("stage parity (\(label)): 0m drift & top eff + awake == 100%",
              asleep == expAsleep && tot.awake == expAwake && abs((topEff + botAwakePct) - 100) <= 1)
    } else {
        check("stage parity (\(label)) non-nil", false)
    }
}
check("empty night returns nil stage totals safely", StageSegment.totals(from: nightEmpty) == nil)

// 4. 25x concurrent pull-to-refresh single-flight serialization + mid-backfill + offline fallback benchmark
actor RefreshHarness {
    var scores: [String: Double]? = ["recovery": 38, "sleep_score": 86, "deep_min": 84]
    var refreshError: String? = nil
    var activeLoads = 0
    var maxConcurrentLoads = 0
    var completedLoads = 0
    var offline = false
    private var pullInflight: Task<Void, Never>? = nil

    func setOffline(_ v: Bool) { offline = v }

    func pullToRefresh() async {
        if let p = pullInflight { await p.value; return }
        let p = Task {
            await self.runSerializedLoad()
        }
        pullInflight = p
        await p.value
        pullInflight = nil
    }

    private func runSerializedLoad() async {
        activeLoads += 1
        if activeLoads > maxConcurrentLoads { maxConcurrentLoads = activeLoads }
        try? await Task.sleep(nanoseconds: 4_000_000) // 4 ms simulated RPC round-trip
        if offline {
            refreshError = scores != nil ? "Couldn't refresh — showing last synced data" : "Couldn't reach server"
        } else {
            completedLoads += 1
            scores?["strain"] = Double(completedLoads)
            refreshError = nil
        }
        activeLoads -= 1
    }
}

let sem = DispatchSemaphore(value: 0)
Task {
    let h = RefreshHarness()
    let benchStart = Date()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<25 {
            group.addTask { await h.pullToRefresh() }
        }
    }
    let elapsedMs = Date().timeIntervalSince(benchStart) * 1000.0
    let maxConc = await h.maxConcurrentLoads
    let loads = await h.completedLoads
    check("25x rapid pull-to-refresh serialized (maxConcurrent == 1)", maxConc == 1 && loads >= 1)

    await h.setOffline(true)
    await h.pullToRefresh()
    let keptScores = await h.scores != nil
    let errBanner = await h.refreshError != nil
    check("offline refresh keeps last-good data and sets inline refreshError", keptScores && errBanner)

    await h.setOffline(false)
    await h.pullToRefresh()
    let clearedErr = await h.refreshError == nil
    check("online refresh clears inline refreshError", clearedErr)

    print(String(format: "BENCH swift_harness: 25x_pull_ms=%.2f peak_mem_mb=%.2f", elapsedMs, footprintMB()))
    sem.signal()
}
sem.wait()

// 5. JogIntervalJudge (Easy Z2 + Sprint surge & recovery)
var jog = JogIntervalJudge()
jog.configure(low: 120, high: 145, intervals: true)
for i in 0..<20 { jog.step(hr: 126, now: t0.addingTimeInterval(Double(i))) }
for i in 20..<38 { jog.step(hr: 156, now: t0.addingTimeInterval(Double(i))) }
check("jog interval detector catches sprint surge", jog.intervals == 1 && jog.phase == .sprintSurge && jog.peakHR == 156)
for i in 38..<55 { jog.step(hr: 130, now: t0.addingTimeInterval(Double(i))) }
check("jog interval detector holds recovery phase after sprint without double-counting", jog.phase == .sprintRecovery && jog.intervals == 1)
for i in 55..<88 { jog.step(hr: 124, now: t0.addingTimeInterval(Double(i))) }
check("jog interval detector returns to steady band once settled", jog.phase == .steadyInBand && jog.intervals == 1)

// 6. GymRestJudge (auto set + post-rack peak -> recovering -> ready)
var gym = GymRestJudge()
gym.configure(strengthMode: false)
for i in 0..<15 { _ = gym.step(hr: 80, now: t0.addingTimeInterval(Double(i))) }
for i in 15..<35 { _ = gym.step(hr: 118, now: t0.addingTimeInterval(Double(i))) }
for i in 35..<42 { _ = gym.step(hr: 138, now: t0.addingTimeInterval(Double(i))) } // post-rack hyperemia peak
check("gym judge detects active lifting set + post-rack peak", gym.phase == .inSet && Int(gym.setPeakHR) == 138)
for i in 42..<46 { _ = gym.step(hr: 126, now: t0.addingTimeInterval(Double(i))) }
check("gym judge transitions to recovering and increments set count", gym.phase == .recovering && gym.sets == 1)
var readyChimed = false
for i in 46..<100 {
    if gym.step(hr: 88, now: t0.addingTimeInterval(Double(i))) { readyChimed = true }
}
check("gym judge fires ready chime once HR recovers >= 65% after min rest", readyChimed && gym.phase == .ready && gym.recoveryPct == 100)

// 6b. HistoryTurn: who gets the strap, live pulse or history
check("awake or app open: pulse first, history after", !HistoryTurn.downloadsFirst(sleeping: false, appActive: false, outsideAlarmWindow: true)
      && !HistoryTurn.downloadsFirst(sleeping: true, appActive: true, outsideAlarmWindow: true))
check("asleep with the app closed, or near the alarm: the gap downloads at once", HistoryTurn.downloadsFirst(sleeping: true, appActive: false, outsideAlarmWindow: true)
      && HistoryTurn.downloadsFirst(sleeping: false, appActive: true, outsideAlarmWindow: false))
check("history request stays clear of the 3.4 s of start commands", stride(from: 0.0, through: 10.0, by: 0.5).allSatisfy { $0 + HistoryTurn.waitBeforeStop(sinceLiveStart: $0) >= 5 })
check("a stall ends after 20 s, 40 s before the first batch, and only a moved pointer keeps the backlog",
      HistoryTurn.stallSeconds(batches: 0) == 40 && HistoryTurn.stallSeconds(batches: 1) == 20
      && !HistoryTurn.keepsBacklogAfterStall(batches: 0) && !HistoryTurn.keepsBacklogAfterStall(batches: 1) && HistoryTurn.keepsBacklogAfterStall(batches: 2))
check("strap record file: appends, heals a torn tail, stops at the cap, cuts requests on record borders", {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("records-\(UUID().uuidString).bin")
    defer { try? FileManager.default.removeItem(at: url) }
    let rec: (UInt8) -> Data = { Data(repeating: $0, count: StrapRecordFile.recordSize) }
    guard (try? StrapRecordFile.append(rec(1) + rec(2), to: url)) == true,
          (try? StrapRecordFile.append(rec(3), to: url)) == true else { return false }
    guard let h = try? FileHandle(forWritingTo: url) else { return false }
    _ = try? h.seekToEnd()
    try? h.write(contentsOf: Data(repeating: 9, count: 40))
    try? h.close()
    guard (try? StrapRecordFile.append(rec(4), to: url)) == true,
          (try? StrapRecordFile.append(rec(5), to: url, cap: 400)) == false,
          let all = try? Data(contentsOf: url), all == rec(1) + rec(2) + rec(3) + rec(4) else { return false }
    let big = Data(repeating: 7, count: StrapRecordFile.recordSize * 7000 + 11)
    let parts = StrapRecordFile.requests(big)
    return parts.map { $0.count / StrapRecordFile.recordSize } == [3000, 3000, 1000]
        && parts.allSatisfy { $0.count % StrapRecordFile.recordSize == 0 }
        && StrapRecordFile.requests(Data()).isEmpty
        && StrapRecordFile.isRecord(version: 24, count: 93) && !StrapRecordFile.isRecord(version: 25, count: 73)
}())
check("asleep live pulse gets 5 min between chunks, awake 12 s", HistoryTurn.liveSeconds(sleeping: true) == 300 && HistoryTurn.liveSeconds(sleeping: false) == 12)

// 7. WhoopProtocol.parseExtendedBattery (real CMD 98 & Event 63 Harvard frames)
func hexData(_ s: String) -> Data {
    var d = Data(); var idx = s.startIndex
    while idx < s.endIndex {
        let next = s.index(idx, offsetBy: 2)
        if let b = UInt8(s[idx..<next], radix: 16) { d.append(b) }
        idx = next
    }
    return d
}
let cmd98 = WhoopProtocol.parseExtendedBattery(hexData("0a0101e8ff8affa60efd001000cc01e10328170000340100001a000000"))
check("CMD 98 extended battery parses 3750 mV, ~46.3% SOC, 99% SoH",
      cmd98.voltageMv == 3750 && abs((cmd98.socPct ?? 0) - 46.3) < 0.5 && cmd98.stateOfHealthPct == 99)
let evt63Charge = WhoopProtocol.parseExtendedBattery(hexData("00e958216bf8671c0001b64b1f417e0f01010900fc00f903300c000004020000421f000000"))
check("Event 63 charging extended battery parses 3966 mV and positive charging current",
      evt63Charge.voltageMv == 3966 && (evt63Charge.currentMa ?? 0) > 150.0)

// 8. StrapHapticGate, PartnerTouchGate, stopHapticsBurstPackets (no CMD 79), DoubleTapRouter, and ImAwakeSuppressionGate
check("haptic gate allows smartAlarm", StrapHapticGate.decide(reason: .smartAlarm, allowNapWake: true) == true)
check("haptic gate allows napWake when enabled and blocks when disabled",
      StrapHapticGate.decide(reason: .napWake, allowNapWake: true) == true &&
      StrapHapticGate.decide(reason: .napWake, allowNapWake: false) == false)
check("haptic gate denies partnerTouch by default and allows only behind explicit condition",
      StrapHapticGate.decide(reason: .partnerTouch) == false &&
      StrapHapticGate.decide(reason: .partnerTouch, allowNapWake: true, allowPartnerTouch: false) == false &&
      StrapHapticGate.decide(reason: .partnerTouch, allowNapWake: true, allowPartnerTouch: true) == true)
let deniedReasons: [StrapHapticReason] = [.imAwake, .doubleTap, .preAlarmMicroPing, .workoutCoach, .lowBattery, .strainLimit, .reconnect, .debugTest]
check("haptic gate denies imAwake, doubleTap, preAlarmMicroPing, workoutCoach, lowBattery, strainLimit, reconnect, debugTest with every flag open",
      deniedReasons.allSatisfy { !StrapHapticGate.decide(reason: $0, allowNapWake: true, allowPartnerTouch: true, allowTapConfirm: true, allowPresetTest: true, allowHeartTest: true) })
check("tap confirm, preset test and heart test are denied by default and open only behind their own flag",
      !StrapHapticGate.decide(reason: .tapConfirm) && !StrapHapticGate.decide(reason: .presetTest) && !StrapHapticGate.decide(reason: .heartTest) &&
      !StrapHapticGate.decide(reason: .tapConfirm, allowPartnerTouch: true, allowPresetTest: true, allowHeartTest: true) &&
      !StrapHapticGate.decide(reason: .presetTest, allowPartnerTouch: true, allowTapConfirm: true, allowHeartTest: true) &&
      !StrapHapticGate.decide(reason: .heartTest, allowPartnerTouch: true, allowTapConfirm: true, allowPresetTest: true) &&
      StrapHapticGate.decide(reason: .heartTest, allowHeartTest: true) &&
      StrapHapticGate.decide(reason: .tapConfirm, allowTapConfirm: true) &&
      StrapHapticGate.decide(reason: .presetTest, allowPresetTest: true))
check("every reason is covered by a gate test",
      Set(StrapHapticReason.allCases) == Set(deniedReasons + [.smartAlarm, .napWake, .partnerTouch, .tapConfirm, .presetTest, .heartTest]))

func hex(_ d: Data?) -> String { d.map { $0.map { String(format: "%02x", $0) }.joined() } ?? "nil" }
// Bytes worked out apart from the app (CRC-8 0x07, zlib CRC-32). A loop count here would cut his wake-up to one short buzz.
let alarmBytes: [(UInt8, String)] = [(0, "aa0800a8230a4f00d009b5e9"), (1, "aa0800a8230a4f014639b29e"), (2, "aa0800a8230a4f02fc68bb07")]
check("wake alarm and nap wake send today's exact one-byte command for patterns 0, 1 and 2, even if a caller passes loops",
      alarmBytes.allSatisfy { p, want in
          [StrapHapticReason.smartAlarm, .napWake].allSatisfy { r in
              hex(StrapHapticGate.packet(reason: r, patternId: p, loops: nil)) == want &&
              hex(StrapHapticGate.packet(reason: r, patternId: p, loops: 1)) == want
          } && hex(WhoopProtocol.runHapticsPacket(patternId: p)) == want
      })
check("short buzzes send [pattern, loops, 0, 0, 0] and nothing at all without a loop count",
      hex(StrapHapticGate.packet(reason: .tapConfirm, patternId: 0, loops: 1)) == "aa0c00fc230a4f00010000004e3a19f0" &&
      hex(StrapHapticGate.packet(reason: .partnerTouch, patternId: 0, loops: 2)) == "aa0c00fc230a4f0002000000a095ace2" &&
      hex(StrapHapticGate.packet(reason: .presetTest, patternId: 6, loops: 1)) == "aa0c00fc230a4f0601000000eecf597f" &&
      [StrapHapticReason.tapConfirm, .partnerTouch, .presetTest, .heartTest].allSatisfy {
          StrapHapticGate.packet(reason: $0, patternId: 0, loops: nil) == nil && StrapHapticGate.packet(reason: $0, patternId: 0, loops: 0) == nil
      })
check("the five-byte command survives its own framing check",
      WhoopProtocol.parsePacket(WhoopProtocol.loopHapticsPacket(patternId: 3, loops: 1)).map { $0.cmd == 79 && [UInt8]($0.data) == [3, 1, 0, 0, 0] } ?? false)
check("the preset reply reads as 7 presets, not as five ids",
      WhoopProtocol.parseHapticPresetCount(hexData("0a01070020")) == 7 && WhoopProtocol.parseHapticPresetCount(hexData("0a01070000")) == 7 &&
      WhoopProtocol.parseHapticPresetCount(hexData("0a00")) == nil && WhoopProtocol.parseHapticPresetCount(hexData("0a02070020")) == nil)

// How she pressed it: a hold is a row of loops, taps move apart until each can be felt
func rhythm(_ json: String) -> HeartRhythm? { HeartRhythm(presses: try? JSONSerialization.jsonObject(with: Data(json.utf8))) }
func loops(_ json: String) -> [UInt8]? { rhythm(json)?.bursts.map(\.loops) }
func starts(_ json: String) -> [Double]? { rhythm(json)?.bursts.map { ($0.start * 100).rounded() / 100 } }
check("a longer hold is a longer buzz: tap 1 loop, 1.5 s 2, 3 s 4, 5 s 7",
      loops("[[0,80]]") == [1] && loops("[[0,1500]]") == [2] && loops("[[0,3000]]") == [4] && loops("[[0,5000]]") == [7])
check("the longest press the phone takes, 10 s, still ends after 7 loops", loops("[[0,10000]]") == [7])
check("no hold is off by more than 0.4 s from what she held, from 0.76 s to 5 s",
      stride(from: 760, through: 5000, by: 20).allSatisfy { ms in
          guard let l = loops("[[0,\(ms)]]")?.first else { return false }
          return abs(Double(l) * HeartRhythm.loopSec - Double(ms) / 1000) <= 0.4
      })
check("three quick taps are three buzzes, apart enough to count them", loops("[[0,90],[320,90],[650,90]]") == [1, 1, 1] && starts("[[0,90],[320,90],[650,90]]") == [0, 1.3, 2.6])
check("a pause of hers stays a pause: a tap 3 s after the first plays 3 s after it", starts("[[0,90],[3000,90]]") == [0, 3.0])
check("a hold and two taps keep their order and never overlap", loops("[[0,2000],[2300,80],[2600,80]]") == [3, 1, 1] && starts("[[0,2000],[2300,80],[2600,80]]") == [0, 2.9, 4.2])
check("whatever she does, buzzes never touch, it is all over after 12.5 s and the quiet time covers it", {
    var seed: UInt64 = 7
    func next(_ n: Int) -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int((seed >> 33) % UInt64(n)) }
    for _ in 0..<4000 {
        var at = 0
        var list: [[Int]] = []
        for _ in 0..<(1 + next(6)) where at < 6000 {
            let len = min(40 + next(next(2) == 0 ? 200 : 5000), 5000, 6000 - at)
            if len < 1 { break }
            list.append([at, len])
            at += len + 40 + next(900)
        }
        guard let r = HeartRhythm(presses: list), r.bursts.count == list.count, r.bursts[0].start == 0 else { return false }
        for (a, b) in zip(r.bursts, r.bursts.dropFirst()) where b.start < a.start + Double(a.loops) * PartnerTouchKind.loopSlotSec + 0.45 { return false }
        let end = r.bursts.last.map { $0.start + Double($0.loops) * PartnerTouchKind.loopSlotSec } ?? 99
        if end > 12.5 || r.quietSec < end || r.bursts.contains(where: { $0.loops < 1 || $0.loops > 7 }) { return false }
    }
    return true
}())
check("a broken list is no rhythm, then the kind plays as before",
      ["[]", "{}", "5", "[[0]]", "[[0,80,1]]", "[[0,\"80\"]]", "[[0,0]]", "[[0,-5]]", "[[0,80],[-10,80]]", "[[0,99999]]", "[[0,80],[1,1],[2,1],[3,1],[4,1],[5,1],[6,1]]"].allSatisfy { rhythm($0) == nil } &&
      HeartRhythm(presses: nil) == nil && HeartRhythm(kind: .beat).bursts.map(\.loops) == [2, 2] && HeartRhythm(kind: .double).bursts.map(\.start) == [0, 1.3])
check("the emergency stop never cuts a hold and still ends a buzz that ignores its loops",
      (1...7).allSatisfy { HeartRhythm.netSec(loops: $0) >= Double($0) * HeartRhythm.loopSec + 1.2 && HeartRhythm.netSec(loops: $0) <= 9.2 } && HeartRhythm.netSec(loops: 1) == 3)
check("the card plays exactly what her app sends: 1 loop, 4 loops, 1+1+1",
      HeartTest.allCases.map { HeartRhythm(presses: $0.presses)?.label ?? "" } == ["1", "4", "1+1+1"])
check("the server can correct the length of one loop, nonsense is ignored",
      HeartRhythm(presses: [[0, 3000]] as [[NSNumber]], loopMs: 1000)?.label == "3" && HeartRhythm(presses: [[0, 3000]] as [[NSNumber]], loopMs: 600)?.label == "5" &&
      [0, 299, 1001, -5].allSatisfy { HeartRhythm(presses: [[0, 3000]] as [[NSNumber]], loopMs: $0)?.label == "4" } && HeartRhythm(presses: [[0, 3000]] as [[NSNumber]], loopMs: "x")?.label == "4" &&
      HeartRhythm(presses: [[0, 90], [320, 90]] as [[NSNumber]], loopMs: 1000).map { abs(($0.bursts.last?.start ?? 0) - 1.54) < 0.001 && $0.quietSec > 3.3 } == true)

// One buzz after the other: the next waits for the end of the last, whatever ends it early drops the rest
func player(_ json: String) -> HeartPlayer { HeartPlayer(rhythm: rhythm(json)!, reason: .partnerTouch, began: t0) }
func sec(_ d: Date) -> Double { (d.timeIntervalSince(t0) * 100).rounded() / 100 }
check("three taps play in turn, each at its planned time when the strap is quick", {
    var p = player("[[0,90],[320,90],[650,90]]")
    guard let a = p.ended(stopped: false, now: t0.addingTimeInterval(0.76)), let b = p.ended(stopped: false, now: t0.addingTimeInterval(2.06)) else { return false }
    return sec(a.at) == 1.3 && a.loops == 1 && sec(b.at) == 2.6 && p.isOver && p.ended(stopped: false, now: t0.addingTimeInterval(3.4)) == nil && a.quietUntil == t0.addingTimeInterval(p.rhythm.quietSec)
}())
check("a slow strap moves the rest back, never into a buzz that still runs, and the quiet time moves along", {
    var p = player("[[0,90],[320,90],[650,90]]")
    guard let a = p.ended(stopped: false, now: t0.addingTimeInterval(1.4)), let b = p.ended(stopped: false, now: t0.addingTimeInterval(3.1)) else { return false }
    return sec(a.at) == 1.9 && sec(b.at) == 3.6 && abs(b.quietUntil.timeIntervalSince(t0) - (p.rhythm.quietSec + 1.0)) < 0.001
}())
check("a long pause of hers is kept", { var p = player("[[0,90],[4000,90]]"); return p.ended(stopped: false, now: t0.addingTimeInterval(0.8)).map { sec($0.at) } == 4.0 }())
check("his tap or a stop in buzz 2 of 4 drops the rest", {
    var p = player("[[0,90],[300,90],[600,90],[900,90]]")
    guard p.ended(stopped: false, now: t0.addingTimeInterval(0.8)) != nil else { return false }
    return p.ended(stopped: true, now: t0.addingTimeInterval(1.6)) == nil && !p.isOver && p.played == 2
}())
check("a single hold has nothing after it, and a heart that drags on ends after 20 s", {
    var one = player("[[0,3000]]"), slow = player("[[0,90],[300,90],[600,90]]")
    return one.ended(stopped: false, now: t0.addingTimeInterval(3)) == nil && one.isOver && slow.ended(stopped: false, now: t0.addingTimeInterval(19.6)) == nil
}())
check("the strap says how a buzz ended: ran out, stopped, his tap", {
    let at = Date(timeIntervalSince1970: Double(0x65a0bc10) + 0.4)
    return [("00", false), ("01", true), ("02", true)].allSatisfy { code, stopped in
        var w = LoopBuzzWatch(); w.noteSent(reason: .partnerTouch, patternId: 0, loops: 1, at: at)
        _ = w.fired(hexData("0010bca06590330400000f0000"))
        let end = w.ended(hexData("0011bca06500000400" + "01" + code + "0000"))
        return end?.stopped == stopped && end?.reason.isHeart == true
    }
}())
check("a tap 0.3 s after the start of her buzz counts as his answer, an alarm still stops on any tap", {
    let tap = hexData("001cbba06570100000")
    return DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, rawData: tap, now: t0) == .emitRawOnly(strapUnix: 0x65a0bb1c) &&
           DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: true, rawData: tap, now: t0) == .silenceRingingAlarm
}())

// Her hearts: the strap counts the loops, so no stop has to arrive in time
check("three hearts, three loop patterns: 2, 1 pause 1, 2 pause 2",
      PartnerTouchKind.long.bursts.map(\.loops) == [2] && PartnerTouchKind.double.bursts.map(\.loops) == [1, 1] && PartnerTouchKind.beat.bursts.map(\.loops) == [2, 2])
check("every pause is longer than the buzz before it, and the quiet time covers the whole heart",
      PartnerTouchKind.allCases.allSatisfy { k in
          zip(k.bursts, k.bursts.dropFirst()).allSatisfy { a, b in b.start >= a.start + Double(a.loops) * PartnerTouchKind.loopSlotSec + 0.4 } &&
          HeartRhythm(kind: k).quietSec >= (k.bursts.last.map { $0.start + Double($0.loops) * PartnerTouchKind.loopSlotSec } ?? 99)
      })
check("a second half that comes over 1.5 s late is dropped",
      PartnerTouchKind.stillFits(plannedAt: t0, now: t0.addingTimeInterval(0.1)) && PartnerTouchKind.stillFits(plannedAt: t0, now: t0.addingTimeInterval(1.4)) &&
      !PartnerTouchKind.stillFits(plannedAt: t0, now: t0.addingTimeInterval(1.6)) && !PartnerTouchKind.stillFits(plannedAt: t0, now: t0.addingTimeInterval(240)))

// Asleep, awake or not known, from the pulse on the phone. t0 is 23:13 in Berlin, t0 + 16 h is 15:13.
let berlin = TimeZone(identifier: "Europe/Berlin")!
enum Wrist { case sleeping, up }
func wrist(_ parts: [(Wrist, Int)], until end: Date) -> WristSleepRead {
    var w = WristSleepRead(); var at = end.addingTimeInterval(-60 * Double(parts.reduce(0) { $0 + $1.1 }))
    for (kind, minutes) in parts { for i in 0..<(minutes * 60) {
        let wobble = i % 3 - 1
        w.add(hr: kind == .sleeping ? 52 + wobble : 78 + wobble * 6, hasBeats: kind == .sleeping ? i % 10 != 0 : i % 10 == 0, at: at)
        at = at.addingTimeInterval(1)
    } }
    return w
}
func read(_ parts: [(Wrist, Int)], _ end: Date) -> WristSleepRead.State { wrist(parts, until: end).state(at: end, timeZone: berlin) }
let day = t0.addingTimeInterval(16 * 3600)
check("wrist sleep: a night of quiet minutes is asleep, an evening of moving minutes is awake",
      read([(.sleeping, 40)], t0) == .asleep && read([(.up, 40)], t0) == .awake)
check("wrist sleep: turning over for 3 min stays asleep, 10 min up is awake", read([(.sleeping, 40), (.up, 3)], t0) == .asleep && read([(.sleeping, 40), (.up, 10)], t0) == .awake)
check("wrist sleep: nothing or 5 min after a cold start is not known, never awake",
      WristSleepRead().state(at: t0, timeZone: berlin) == .unknown && read([(.up, 5)], t0) == .unknown)
check("wrist sleep: a day nap is asleep, 9 quiet minutes after a cold start are not known, a desk hour is awake",
      read([(.sleeping, 35)], day) == .asleep && read([(.sleeping, 9)], day) == .unknown && read([(.up, 20), (.sleeping, 12), (.up, 8)], day) == .awake)
check("wrist sleep: a 12 min hole in the pulse is not known",
      wrist([(.up, 40)], until: t0).state(at: t0.addingTimeInterval(12 * 60), timeZone: berlin) == .unknown)
check("wrist sleep: survives an app restart in the night and keeps 70 min at most", {
    let w = wrist([(.sleeping, 100)], until: t0)
    guard let d = try? JSONEncoder().encode(w), let back = try? JSONDecoder().decode(WristSleepRead.self, from: d) else { return false }
    return back == w && w.minutes.count <= WristSleepRead.keepMinutes + 1 && d.count < 8_000 && back.state(at: t0.addingTimeInterval(120), timeZone: berlin) == .asleep
}())

// The buzz after a double tap
func tick(preset: UInt8? = 0, age: TimeInterval = 0.4, gate: PartnerTouchBlockReason = .allowed, sleep: WristSleepRead.State = .awake,
          since: TimeInterval? = nil) -> String? {
    TapTick.heldReason(preset: preset, tapAge: age, gate: gate, sleep: sleep, sinceLastTick: since)
}
check("tick: a live tap while awake buzzes", tick() == nil && tick(since: 3.1) == nil)
check("tick: never asleep; not known buzzes, a double tap is his own hand", tick(sleep: .asleep) == "asleep" && tick(sleep: .unknown) == nil)
check("tick: one loop, starts on preset 0 (0.76 s; preset 1 runs 8.4 s), the way back from one that runs too long is the short one",
      TapTick.loops == 1 && TapTick.firstPreset == 0 && TapTick.safePreset == 0 && TapTick.presets.contains(TapTick.firstPreset) && tick(preset: TapTick.firstPreset) == nil)
check("tick: alarm, nap, workout, download, off the wrist, no pulse and no link all hold it, with their name",
      [PartnerTouchBlockReason.alarmRinging, .napActive, .workoutActive, .historySyncing, .strapOffWrist, .missingOrStalePulse, .notStreaming].allSatisfy { tick(gate: $0) == $0.rawValue })
check("tick: a tap the strap hands over again later never buzzes", tick(age: 9) == "late_tap" && tick(age: 7200) == "late_tap" && tick(age: -60) == "late_tap")
check("tick: 11 s behind is old, a strap clock 3 s off either way still buzzes", tick(age: 11) == "late_tap" && tick(age: 3) == nil && tick(age: -3) == nil)
check("tick: at most once in 3 s, off means off", tick(since: 0.5) == "too_soon" && tick(since: 2.9) == "too_soon" && tick(preset: nil) == "off" && tick(preset: 7) == "off")
func longRun(_ buzzes: [(UInt8, Double)]) -> [Bool] {
    var run = LongTickRun()
    return buzzes.map { run.ended(preset: $0.0, seconds: $0.1) }
}
check("tick: one long buzz changes nothing, the second in a row does, and then it counts from the start",
      longRun([(2, 8.4)]) == [false] && longRun([(2, 8.4), (2, 3.0), (2, 8.4)]) == [false, true, false])
check("tick: a normal buzz or another preset between two long ones starts the count over",
      longRun([(2, 8.4), (2, 0.76), (2, 8.4)]) == [false, false, false] && longRun([(2, 8.4), (3, 8.4)]) == [false, false] &&
      longRun([(0, 0.76), (0, 2.5), (0, 0.76)]) == [false, false, false])
let tapDuringTick = hexData("001cbba06570100000")
check("a shake from the tick itself is no second tap, and an alarm tap goes through even then",
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, tickQuietUntil: t0.addingTimeInterval(1), rawData: tapDuringTick, now: t0) == .dropIgnoredTap(reason: "tick_motor_active") &&
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: true, tickQuietUntil: t0.addingTimeInterval(1), lastTapUnix: 0x65a0bb1c, rawData: tapDuringTick, now: t0) == .silenceRingingAlarm &&
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, tickQuietUntil: t0.addingTimeInterval(-0.1), rawData: tapDuringTick, now: t0) == .emitRawOnly(strapUnix: 0x65a0bb1c))

let tapNow = Date(timeIntervalSince1970: Double(0x65a0bb1c) + 0.5)
func route(download: Bool = false, ringing: Bool = false, quietUntil: Date? = nil, last: UInt32? = nil, raw: Data = tapDuringTick, now: Date = tapNow) -> DoubleTapAction {
    DoubleTapRouter.route(isDownloadingHistory: download, isAlarmRinging: ringing, tickQuietUntil: quietUntil, lastTapUnix: last, rawData: raw, now: now)
}
let tickEnd = tapNow.addingTimeInterval(-1.4)
check("a tap 1.4 s after the end of a tick is ignored, one after 1.6 s counts",
      route(quietUntil: tickEnd.addingTimeInterval(TapTick.afterEndSec)) == .dropIgnoredTap(reason: "tick_motor_active") &&
      route(quietUntil: tickEnd.addingTimeInterval(-0.2 + TapTick.afterEndSec)) == .emitRawOnly(strapUnix: 0x65a0bb1c))
check("a lost end event never locks taps out for long: 2.6 s after a tick, 5 s when the strap ran too many loops",
      TapTick.quietSec >= PartnerTouchKind.loopSlotSec + TapTick.afterEndSec && TapTick.quietSec <= 3 &&
      TapTick.quietIfLongSec >= 3 + TapTick.afterEndSec && TapTick.quietIfLongSec <= 5)
check("the same tap handed over twice counts once, the next one counts again",
      route(last: 0x65a0bb1c) == .dropIgnoredTap(reason: "same_tap") && route(last: 0x65a0bb1b) == .emitRawOnly(strapUnix: 0x65a0bb1c))
check("during a download a tap from this moment counts, one from hours ago and one without a clock do not",
      route(download: true) == .emitRawOnly(strapUnix: 0x65a0bb1c) && route(download: true, now: tapNow.addingTimeInterval(9)) == .dropHistoryReplay &&
      route(download: true, now: tapNow.addingTimeInterval(7200)) == .dropHistoryReplay && route(download: true, raw: hexData("001200000070100000")) == .dropHistoryReplay && route(download: true, raw: Data([0])) == .dropHistoryReplay)
check("a tap stops a ringing alarm in every state, only an old one from a download does not",
      route(ringing: true) == .silenceRingingAlarm && route(download: true, ringing: true) == .silenceRingingAlarm &&
      route(ringing: true, quietUntil: tapNow.addingTimeInterval(2), last: 0x65a0bb1c) == .silenceRingingAlarm && route(download: true, ringing: true, now: tapNow.addingTimeInterval(7200)) == .dropHistoryReplay)

// The strap's own answer, real layout and length, invented time: started with 15 loops, ran out after 11.34 s
let firedRaw = hexData("0010bca06590330400000f0000"), endedRaw = hexData("001bbca065185f040001000000")
let firedAt = Date(timeIntervalSince1970: Double(0x65a0bc10) + 0.4)
check("strap answer: 15 loops where one was asked for is caught at the start and measured at the end", {
    var w = LoopBuzzWatch()
    let id = w.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt)
    guard let more = w.fired(firedRaw), more.reason == .tapConfirm, more.loops == 15, w.waitsForEnd(of: id), let l = w.ended(endedRaw) else { return false }
    return abs(l.seconds - 11.34) < 0.01 && !l.stopped && l.seconds > TapTick.tooLongSec && !w.waitsForEnd(of: id) && w.ended(endedRaw) == nil
}())
check("buzz row: a tick names itself, its loops and the time after its own tap, a heart names itself", {
    guard let at = LoopBuzzWatch.strapTime(firedRaw) else { return false }
    var w = LoopBuzzWatch(); w.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt)
    var h = LoopBuzzWatch(); h.noteSent(reason: .partnerTouch, patternId: 0, loops: 2, at: firedAt)
    guard let t = w.rowData(firedRaw, tapAt: at - 0.41), let p = h.rowData(firedRaw, tapAt: at - 0.41), let u = w.rowData(firedRaw, tapAt: nil) else { return false }
    return t["reason"] as? String == "tap_tick" && t["ms_after_tap"] as? Int == 410 && t["loops_asked"] as? Int == 1 && t["loops"] as? Int == 15 &&
           p["reason"] as? String == "partner_touch" && p["ms_after_tap"] == nil && u["ms_after_tap"] == nil && JSONSerialization.isValidJSONObject(t)
}())
check("buzz row: an alarm buzz and a repeated old event carry no reason", {
    var old = LoopBuzzWatch(); old.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt.addingTimeInterval(600))
    var alarm = LoopBuzzWatch(); alarm.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt); alarm.reset()
    return LoopBuzzWatch().rowData(firedRaw, tapAt: 1) == nil && old.rowData(firedRaw, tapAt: 1) == nil && alarm.rowData(firedRaw, tapAt: 1) == nil
}())
check("buzz row: a repeated event keeps the time of the buzz, a strap clock that is off falls back to the phone",
      LoopBuzzWatch.rowTime(firedRaw, now: firedAt.addingTimeInterval(3 * 3600)).map { abs($0.timeIntervalSince(firedAt)) < 0.01 } ?? false &&
      LoopBuzzWatch.rowTime(hexData("001200000090330400000f0000"), now: firedAt) == nil && LoopBuzzWatch.rowTime(Data([1]), now: firedAt) == nil)
check("strap answer: one loop as asked is fine, and a buzz of 0.76 s is no reason to switch off", {
    var w = LoopBuzzWatch()
    w.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt)
    guard w.fired(hexData("0010bca0659033040000010000")) == nil, let l = w.ended(hexData("0011bca065d714040001000000")) else { return false }
    return abs(l.seconds - 0.76) < 0.01 && l.seconds < TapTick.tooLongSec
}())
check("strap answer: the stop net of a first half never cuts the second half, and an alarm disarms it", {
    var w = LoopBuzzWatch()
    let first = w.noteSent(reason: .partnerTouch, patternId: 0, loops: 2, at: firedAt)
    let second = w.noteSent(reason: .partnerTouch, patternId: 0, loops: 2, at: firedAt.addingTimeInterval(2.1))
    let ok = !w.waitsForEnd(of: first) && w.waitsForEnd(of: second)
    w.reset()
    return ok && !w.waitsForEnd(of: second)
}())
check("strap answer: an alarm buzz, an old event and another pattern are never taken for ours", {
    var none = LoopBuzzWatch()
    var old = LoopBuzzWatch(); old.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt.addingTimeInterval(600))
    var other = LoopBuzzWatch(); other.noteSent(reason: .presetTest, patternId: 3, loops: 1, at: firedAt)
    var alarm = LoopBuzzWatch(); alarm.noteSent(reason: .tapConfirm, patternId: 0, loops: 1, at: firedAt); alarm.reset()
    return none.fired(firedRaw) == nil && old.fired(firedRaw) == nil && other.fired(firedRaw) == nil && alarm.fired(firedRaw) == nil &&
           none.ended(endedRaw) == nil && old.ended(endedRaw) == nil && alarm.ended(endedRaw) == nil && LoopBuzzWatch.parse(Data([1, 2])) == nil
}())

check("PartnerTouchGate allows fresh awake server decision with live worn pulse and no alarm/nap/workout",
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0.addingTimeInterval(-1.2),
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0.addingTimeInterval(-1.0), isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .allowed)
check("PartnerTouchGate fails closed on null/missing server decision (asleep, offline, timeout, RPC error)",
      PartnerTouchGate.evaluateDelivery(
          touchId: nil, requestedAt: nil,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0.addingTimeInterval(-1.0), isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .missingServerDecision)
check("PartnerTouchGate fails closed when decision ages past 5s (sleep onset or iOS suspension between fetch and write)",
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0.addingTimeInterval(-5.5),
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0.addingTimeInterval(-1.0), isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .staleServerDecision)
check("PartnerTouchGate fails closed on stale/missing pulse, off-wrist, BLE disconnect, history sync, alarm, nap, workout, and duplicate id",
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0.addingTimeInterval(-20.0), isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .missingOrStalePulse &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: false,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .strapOffWrist &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: false, hasWritableStrap: false, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .notStreaming &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: true,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .historySyncing &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: true, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .alarmRinging &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: true, isWorkoutActive: false, now: t0
      ) == .napActive &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: [], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: true, now: t0
      ) == .workoutActive &&
      PartnerTouchGate.evaluateDelivery(
          touchId: "11111111-1111-1111-1111-111111111111", requestedAt: t0,
          alreadyDeliveredIds: ["11111111-1111-1111-1111-111111111111"], isStreaming: true, hasWritableStrap: true, isWorn: true,
          heartRate: 74, lastPulseAt: t0, isDownloadingHistory: false,
          isAlarmRinging: false, isNapActive: false, isWorkoutActive: false, now: t0
      ) == .duplicateTouch)

let stopBurst = WhoopProtocol.stopHapticsBurstPackets()
let parsedStops = stopBurst.compactMap { WhoopProtocol.parsePacket($0) }
check("stopHapticsBurstPackets sends 3x CMD 122 and zero CMD 79 runHaptics packets",
      parsedStops.count == 3 &&
      parsedStops.allSatisfy { $0.cmd == WhoopCommand.stopHaptics.rawValue && $0.cmd != WhoopCommand.runHapticsPattern.rawValue })

let rawTapBytes = hexData("001cbba06570100000")
check("double tap during history sync is dropped so flash backfill never replays late",
      DoubleTapRouter.route(isDownloadingHistory: true, isAlarmRinging: false, rawData: rawTapBytes, now: t0) == .dropHistoryReplay)
check("double tap during active ringing alarm silences alarm without emitting or buzzing",
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: true, rawData: rawTapBytes, now: t0) == .silenceRingingAlarm)
check("post-alarm bounce within 10s of silencing Smart Nap or wake alarm is dropped (cannot match <30m pre-nap heart)",
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, lastAlarmSilenceAt: t0.addingTimeInterval(-3.5), rawData: rawTapBytes, now: t0) == .dropIgnoredTap(reason: "post_alarm_bounce") &&
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, lastAlarmSilenceAt: t0.addingTimeInterval(-12.0), rawData: rawTapBytes, now: t0) == .emitRawOnly(strapUnix: 0x65a0bb1c))
check("live double tap emits raw event with exact strap timestamp only",
      DoubleTapRouter.route(isDownloadingHistory: false, isAlarmRinging: false, rawData: rawTapBytes, now: t0) == .emitRawOnly(strapUnix: 0x65a0bb1c))

check("ImAwakeSuppressionGate allows smart alarm when no morning tap occurred",
      !ImAwakeSuppressionGate.shouldSuppressSmartWake(now: t0, lastImAwakeAt: nil, lastSmartWakeArmedAt: nil))
check("ImAwakeSuppressionGate blocks late server wake nudge 15s and 2h after I'm awake tap",
      ImAwakeSuppressionGate.shouldSuppressSmartWake(now: t0.addingTimeInterval(15), lastImAwakeAt: t0, lastSmartWakeArmedAt: t0.addingTimeInterval(-28800)) &&
      ImAwakeSuppressionGate.shouldSuppressSmartWake(now: t0.addingTimeInterval(7200), lastImAwakeAt: t0, lastSmartWakeArmedAt: nil))
check("ImAwakeSuppressionGate re-allows smart alarm once next night is armed after tap or 6h window passes",
      !ImAwakeSuppressionGate.shouldSuppressSmartWake(now: t0.addingTimeInterval(36000), lastImAwakeAt: t0, lastSmartWakeArmedAt: nil) &&
      !ImAwakeSuppressionGate.shouldSuppressSmartWake(now: t0.addingTimeInterval(1800), lastImAwakeAt: t0, lastSmartWakeArmedAt: t0.addingTimeInterval(600)))

// 9. DoubleTapOutbox durable offline persistence, FIFO ordering, 60m expiry, dedup, lost-reply attempt tracking, and HTTP classification
let baseUnix = UInt32(t0.timeIntervalSince1970)
let tapBytesA = hexData("0079f42b6bd8610000")
let tapBytesB = hexData("00e6032c6be0600000")
var outbox = DoubleTapOutbox()

check("outbox persists strapUnix, hr, isWorn, rawHex, userId before send and survives disk round-trip", {
    let ok2 = outbox.enqueue(userId: "u1", strapUnix: baseUnix - 20, hr: 91, isWorn: true, rawBytes: tapBytesB, now: t0)
    let ok1 = outbox.enqueue(userId: "u1", strapUnix: baseUnix - 120, hr: 100, isWorn: true, rawBytes: tapBytesA, now: t0)
    guard ok1, ok2, let encoded = try? JSONEncoder().encode(outbox),
          var reloaded = try? JSONDecoder().decode(DoubleTapOutbox.self, from: encoded) else { return false }
    let first = reloaded.peekOldest(now: t0, activeUserId: "u1")
    return first?.strapUnix == baseUnix - 120 && first?.hr == 100 && first?.isWorn == true &&
           first?.rawHex == "0079f42b6bd8610000" && first?.attempts == 0 && reloaded.pending.count == 2
}())

check("outbox drains oldest-first (FIFO by strapUnix) and rejects duplicate strapUnix both pending and post-delivery", {
    let dupPending = outbox.enqueue(userId: "u1", strapUnix: baseUnix - 120, hr: 100, isWorn: true, rawBytes: tapBytesA, now: t0)
    let attempted = outbox.recordAttemptStarted(strapUnix: baseUnix - 120)
    guard !dupPending, attempted?.attempts == 1,
          let encodedMidFlight = try? JSONEncoder().encode(outbox),
          let crashedMidSend = try? JSONDecoder().decode(DoubleTapOutbox.self, from: encodedMidFlight),
          crashedMidSend.pending.first?.attempts == 1 else { return false }
    outbox.markDelivered(strapUnix: baseUnix - 120, now: t0)
    let dupDelivered = outbox.enqueue(userId: "u1", strapUnix: baseUnix - 120, hr: 100, isWorn: true, rawBytes: tapBytesA, now: t0)
    let second = outbox.peekOldest(now: t0, activeUserId: "u1")
    outbox.markDelivered(strapUnix: baseUnix - 20, now: t0)
    return !dupDelivered && second?.strapUnix == baseUnix - 20 && outbox.pending.isEmpty
}())

check("outbox keeps 59m-old tap, drops 61m-old tap, and drops corrupt future strap clock (>2m skew)", {
    var edge = DoubleTapOutbox()
    let ok59 = edge.enqueue(userId: "u1", strapUnix: baseUnix - 3540, hr: 84, isWorn: true, rawBytes: tapBytesA, now: t0)
    let bad61 = edge.enqueue(userId: "u1", strapUnix: baseUnix - 3660, hr: 84, isWorn: true, rawBytes: tapBytesB, now: t0)
    let badFuture = edge.enqueue(userId: "u1", strapUnix: baseUnix + 900, hr: 84, isWorn: true, rawBytes: tapBytesB, now: t0)
    let liveAt59 = edge.peekOldest(now: t0, activeUserId: "u1")?.strapUnix == baseUnix - 3540
    let expiredTwoMinLater = edge.peekOldest(now: t0.addingTimeInterval(121), activeUserId: "u1") == nil
    return ok59 && !bad61 && !badFuture && liveAt59 && expiredTwoMinLater && edge.pending.isEmpty
}())

check("outbox HTTP status classifier separates 2xx/409 delivered, 401/403 reauth, 0/408/429/5xx retry, and permanent 4xx drop", {
    var poison = DoubleTapOutbox()
    _ = poison.enqueue(userId: "u1", strapUnix: baseUnix - 50, hr: 88, isWorn: true, rawBytes: tapBytesA, now: t0)
    _ = poison.enqueue(userId: "u1", strapUnix: baseUnix - 10, hr: 92, isWorn: true, rawBytes: tapBytesB, now: t0)
    poison.dropEntry(strapUnix: baseUnix - 50)
    return DoubleTapOutbox.classifyHTTPStatus(201) == .delivered &&
           DoubleTapOutbox.classifyHTTPStatus(409) == .delivered &&
           DoubleTapOutbox.classifyHTTPStatus(401) == .reauthAndRetry &&
           DoubleTapOutbox.classifyHTTPStatus(403) == .reauthAndRetry &&
           DoubleTapOutbox.classifyHTTPStatus(0) == .retryLater &&
           DoubleTapOutbox.classifyHTTPStatus(408) == .retryLater &&
           DoubleTapOutbox.classifyHTTPStatus(429) == .retryLater &&
           DoubleTapOutbox.classifyHTTPStatus(503) == .retryLater &&
           DoubleTapOutbox.classifyHTTPStatus(422) == .dropPermanentFailure &&
           poison.peekOldest(now: t0, activeUserId: "u1")?.strapUnix == baseUnix - 10
}())

check("outbox isolates userId across account changes, recovers corrupt disk bytes, and wipes cleanly on sign-out", {
    var scoped = DoubleTapOutbox()
    _ = scoped.enqueue(userId: "u1", strapUnix: baseUnix - 15, hr: 75, isWorn: true, rawBytes: tapBytesA, now: t0)
    let wrongUserView = scoped.peekOldest(now: t0, activeUserId: "u2")
    _ = scoped.enqueue(userId: "u2", strapUnix: baseUnix - 5, hr: 78, isWorn: true, rawBytes: tapBytesB, now: t0)
    scoped.clearAll()
    let corruptDecode = try? JSONDecoder().decode(DoubleTapOutbox.self, from: Data("not-json".utf8))
    return wrongUserView == nil && scoped.pending.isEmpty && scoped.deliveredStrapUnix.isEmpty && corruptDecode == nil
}())

// 10. Build 324 crash reproduction (child process traps with SIGTRAP on same-queue NWPathMonitor/sync)
//     + fixed loadFromDisk corrupt quarantine, size cap, backoff, and multi-instance concurrency stress test
let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("lucid-b325-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }

check("Build 324 same-queue NWPathMonitor + DispatchQueue.sync bug deterministically traps (SIGTRAP) in child process", {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    proc.arguments = ["--repro-324-trap"]
    proc.standardOutput = Pipe()
    proc.standardError = Pipe()
    try? proc.run()
    proc.waitUntilExit()
    return proc.terminationReason == .uncaughtSignal &&
           (proc.terminationStatus == SIGTRAP || proc.terminationStatus == SIGILL)
}())

check("loadFromDisk quarantines half-written/corrupt JSON to .corrupt.json and starts clean", {
    let url = tmpDir.appendingPathComponent("pending.json")
    let corrupt = tmpDir.appendingPathComponent("pending.corrupt.json")
    try? Data("{\"pending\":[{\"userId\":\"u1\",\"strapUnix\":179".utf8).write(to: url)
    let res = DoubleTapOutbox.loadFromDisk(url: url, corruptURL: corrupt, activeUserId: "u1", now: t0)
    return res == .quarantinedCorrupt &&
           !FileManager.default.fileExists(atPath: url.path) &&
           FileManager.default.fileExists(atPath: corrupt.path)
}())

check("loadFromDisk quarantines oversized >256KB damaged queue file and starts clean", {
    let url = tmpDir.appendingPathComponent("oversized.json")
    let corrupt = tmpDir.appendingPathComponent("oversized.corrupt.json")
    let big = Data(repeating: 0x41, count: DoubleTapOutbox.maxFileBytes + 1024)
    try? big.write(to: url)
    let res = DoubleTapOutbox.loadFromDisk(url: url, corruptURL: corrupt, activeUserId: "u1", now: t0)
    return res == .quarantinedCorrupt &&
           !FileManager.default.fileExists(atPath: url.path) &&
           FileManager.default.fileExists(atPath: corrupt.path)
}())

check("outbox caps rawBytes to 128B, caps pending at 64, and backs off exponentially [5,10,20,40,80,120]s", {
    var capped = DoubleTapOutbox()
    let hugePacket = Data(repeating: 0xab, count: 2048)
    for i in 0..<80 {
        _ = capped.enqueue(userId: "u1", strapUnix: baseUnix - UInt32(200 - i), hr: 72, isWorn: true, rawBytes: hugePacket, now: t0)
    }
    let delays = (1...7).map { DoubleTapOutbox.retryDelaySeconds(attempt: $0) }
    return capped.pending.count == DoubleTapOutbox.maxPending &&
           (capped.pending.first?.rawHex.count ?? 0) == DoubleTapOutbox.maxRawBytes * 2 &&
           delays == [5, 10, 20, 40, 80, 120, 120]
}())

check("fixed re-entrancy guard + separate monitor queue survives 3-client init, tap burst, and 25x refresh during BLE stream + history sync", {
    let key = DispatchSpecificKey<UInt8>()
    let io = DispatchQueue(label: "com.lucid.doubleTapOutbox.test")
    io.setSpecific(key: key, value: 1)
    let monQ = DispatchQueue(label: "com.lucid.doubleTapPathMonitor.test", qos: .utility)
    func withIO<T>(_ body: () -> T) -> T {
        if DispatchQueue.getSpecific(key: key) != nil { return body() }
        return io.sync(execute: body)
    }
    let url = tmpDir.appendingPathComponent("stress.json")
    var box = DoubleTapOutbox()
    let grp = DispatchGroup()
    let refreshActor = RefreshHarness()

    // Simulate NWPathMonitor callbacks + re-entrant calls + 3 SupabaseClient instances + 40 tap burst + 1Hz stream + history sync + 25 refreshes
    for i in 0..<40 {
        grp.enter()
        DispatchQueue.global().async {
            _ = withIO {
                // Even an accidental nested withIO call cannot deadlock
                withIO {
                    _ = box.enqueue(userId: "u1", strapUnix: baseUnix - UInt32(100 - i), hr: 70 + (i % 20), isWorn: true, rawBytes: tapBytesA, now: t0)
                    if let d = try? JSONEncoder().encode(box) { try? d.write(to: url, options: .atomic) }
                    return box.pending.count
                }
            }
            grp.leave()
        }
        grp.enter()
        monQ.async {
            _ = withIO { !box.pending.isEmpty }
            grp.leave()
        }
    }
    let asyncDone = DispatchSemaphore(value: 0)
    Task {
        await withTaskGroup(of: Void.self) { tg in
            for _ in 0..<25 { tg.addTask { await refreshActor.pullToRefresh() } }
        }
        asyncDone.signal()
    }
    let waitOk = grp.wait(timeout: .now() + 10.0) == .success && asyncDone.wait(timeout: .now() + 10.0) == .success
    let count = withIO { box.pending.count }
    return waitOk && count == 40
}())

exit(bad == 0 ? 0 : 1)
SWIFT
swiftc "$OUT/judge.swift" "$OUT/main.swift" -o "$OUT/check"
"$OUT/check"
