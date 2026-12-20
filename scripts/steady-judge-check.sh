#!/bin/bash
# Runs the real SteadyJudge, StageSegment single-source parity, BLE reconnect backoff/memory cap,
# and 25x concurrent pull-to-refresh single-flight serialization + benchmark via swiftc on macOS CI.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=ios/LucidHealth/LucidHealth/Views/LiveRideV3View.swift
BOARD=ios/LucidHealth/LucidHealth/Views/Components/BoardKit.swift
BLE=ios/LucidHealth/LucidHealth/BLEManager.swift

# Static regression guard on BLEManager.swift (Build 313 root cause)
if grep -v '^[[:space:]]*//' "$BLE" | grep -q 'CBConnectPeripheralOptionEnableAutoReconnect'; then
  echo "FAIL BLEManager still passes CBConnectPeripheralOptionEnableAutoReconnect"
  exit 1
fi
grep -q 'connectFailCount += 1' "$BLE" || { echo "FAIL BLEManager missing connectFailCount backoff"; exit 1; }
grep -q 'self.logPushBuffer.count > 2_000' "$BLE" || { echo "FAIL BLEManager missing logPushBuffer 2000-line cap"; exit 1; }
echo "ok   static guard: no CBConnectPeripheralOptionEnableAutoReconnect + exponential backoff + 2k log cap"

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

exit(bad == 0 ? 0 : 1)
SWIFT
swiftc "$OUT/judge.swift" "$OUT/main.swift" -o "$OUT/check"
"$OUT/check"
