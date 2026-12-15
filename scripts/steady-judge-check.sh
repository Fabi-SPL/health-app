#!/bin/bash
# Runs the real SteadyJudge out of LiveRideV3View.swift against made-up rides. macOS or any machine with swiftc.
set -euo pipefail
cd "$(dirname "$0")/.."
SRC=ios/LucidHealth/LucidHealth/Views/LiveRideV3View.swift
OUT=$(mktemp -d)
{ echo "import Foundation"; tr -d '\r' < "$SRC" | awk '/^enum SteadySide/{p=1} /^final class SteadyZoneCoach/{p=0} p'; } > "$OUT/judge.swift"
cat > "$OUT/main.swift" <<'SWIFT'
import Foundation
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
exit(bad == 0 ? 0 : 1)
SWIFT
swiftc "$OUT/judge.swift" "$OUT/main.swift" -o "$OUT/check"
"$OUT/check"
