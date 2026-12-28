import SwiftUI

// Keeps the beat running smoothly while the pulse changes
private final class Beat {
    var phase = 0.0, last: Date?
    func step(_ d: Date, _ bpm: Double?) -> Double {
        defer { last = d }
        guard let bpm, let l = last else { return phase }
        phase += min(0.2, max(0, d.timeIntervalSince(l))) * bpm / 60
        return phase
    }
}

// The pulse line through the heart
struct Wave: View {
    var phase: Double, color: Color, flat: Bool
    var body: some View {
        Canvas { c, size in
            let k = max(size.width / 200, size.height / 40), ox = (size.width - 200 * k) / 2, oy = (size.height - 40 * k) / 2
            func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: ox + x * k, y: oy + y * k) }
            if flat {
                var l = Path(); l.move(to: p(4, 34)); l.addLine(to: p(196, 34))
                c.stroke(l, with: .color(Color(0x5A4A50)), style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round, dash: [0.5 * k, 7.5 * k]))
                return
            }
            var l = Path(), x = -40 * (phase - phase.rounded(.down))
            l.move(to: p(x, 34))
            for _ in 0..<7 {
                l.addCurve(to: p(x + 8, 8), control1: p(x + 3, 34), control2: p(x + 4, 8))
                l.addCurve(to: p(x + 16, 24), control1: p(x + 12, 8), control2: p(x + 13, 22))
                l.addCurve(to: p(x + 23, 20), control1: p(x + 19, 26), control2: p(x + 20, 19))
                l.addCurve(to: p(x + 40, 34), control1: p(x + 26, 21), control2: p(x + 29, 34))
                x += 40
            }
            c.stroke(l, with: .color(color.opacity(0.62)), style: StrokeStyle(lineWidth: 2.2 * k, lineCap: .round, lineJoin: .round))
        }
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.14), .init(color: .black, location: 0.86), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
        .accessibilityHidden(true)
    }
}

// Feels the finger on the heart from the first moment to the last. A quick swipe that starts here still scrolls the page,
// a finger that rests for a quarter of a second holds the page still.
struct PressPad: UIViewRepresentable {
    let label: String
    let model: AppModel

    final class Pad: UIView {
        var once: () -> Void = {}
        override func accessibilityActivate() -> Bool { once(); return true }
        override func point(inside p: CGPoint, with e: UIEvent?) -> Bool { hypot(p.x - bounds.midX, p.y - bounds.midY) <= bounds.width / 2 }
    }

    @MainActor final class Finger: NSObject, UIGestureRecognizerDelegate {
        let model: AppModel
        private var from = CGPoint.zero, live = false, rests = false
        private var waiting: DispatchWorkItem?, held: [UIPanGestureRecognizer] = []
        init(_ m: AppModel) { model = m }

        @objc func act(_ g: UILongPressGestureRecognizer) {
            let at = g.location(in: nil)
            switch g.state {
            case .began:
                from = at; live = true; rests = false
                let w = DispatchWorkItem { [weak self, weak g] in self?.rest(g?.view) }
                waiting = w; DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
                model.down()
            case .changed:
                if live, !rests, hypot(at.x - from.x, at.y - from.y) > 10 { live = false; done(); model.drop() }
            case .ended:
                if live { model.up() }
                live = false; done()
            case .cancelled, .failed:
                if live { if rests { model.up() } else { model.drop() } }
                live = false; done()
            default: break
            }
        }
        private func rest(_ v: UIView?) {
            guard live else { return }
            rests = true
            var up = v?.superview
            while let x = up { if let s = x as? UIScrollView, s.panGestureRecognizer.isEnabled { s.panGestureRecognizer.isEnabled = false; held.append(s.panGestureRecognizer) }; up = x.superview }
        }
        private func done() { waiting?.cancel(); waiting = nil; held.forEach { $0.isEnabled = true }; held = [] }
        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }

    func makeCoordinator() -> Finger { Finger(model) }
    func makeUIView(context: Context) -> Pad {
        let v = Pad(), g = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Finger.act(_:)))
        g.minimumPressDuration = 0; g.allowableMovement = .greatestFiniteMagnitude; g.delegate = context.coordinator
        v.addGestureRecognizer(g); v.backgroundColor = .clear
        v.isAccessibilityElement = true; v.accessibilityTraits = .button; v.accessibilityIdentifier = "heart"
        v.accessibilityHint = "Taps his wrist"
        v.once = { [model] in model.once() }
        return v
    }
    func updateUIView(_ v: Pad, context: Context) { if v.accessibilityLabel != label { v.accessibilityLabel = label } }
}

struct Orb: View {
    @Environment(AppModel.self) private var m
    @Environment(\.accessibilityReduceMotion) private var calm
    let size: Double
    @State private var beat = Beat()

    private static func swell(_ phase: Double) -> Double {
        let t = phase - phase.rounded(.down), s: [(Double, Double)] = [(0, 1), (0.16, 1.1), (0.30, 1.02), (0.38, 1.05), (0.55, 1), (1, 1)]
        for i in 1..<s.count where t <= s[i].0 { let f = (t - s[i - 1].0) / (s[i].0 - s[i - 1].0); return s[i - 1].1 + (s[i].1 - s[i - 1].1) * (1 - (1 - f) * (1 - f)) }
        return 1
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: calm ? 0.5 : 1 / 30)) { tl in
            let d = tl.date, p = m.pulse(at: d), was = m.faded(at: d), held = m.held(at: d), share = held?.share ?? 0, phase = calm ? 0 : beat.step(d, p), color = Look.orb(m.state)
            ZStack {
                Wave(phase: phase, color: m.state == .asleep ? Color(0xB184B8) : color, flat: p == nil).frame(height: 76).offset(y: -4)
                rings(d)
                Circle().fill(Look.nowBack).frame(width: size + 22, height: size + 22)
                if let held, held.sec > 0.2 { filling(share) }
                ZStack {
                    Circle().fill(color)
                    ZStack {
                        HeartShape().fill(.white.opacity(p == nil ? 0.45 : 1)).frame(width: size * 0.74, height: size * 0.74)
                        if let n = p ?? was { Text("\(Int(n.rounded()))").font(.system(size: size * 0.265, weight: .heavy)).monospacedDigit().tracking(-size * 0.006).foregroundStyle((m.state == .asleep ? Color(0x4B2B4E) : p == nil ? Color(0x7A1024) : Color(0xD3243F)).opacity(p == nil ? 0.75 : 1)).offset(y: -size * 0.033) }
                    }.scaleEffect((p == nil ? 1 : Self.swell(phase)) * (1 + 0.16 * share))
                }
                .frame(width: size, height: size)
                .scaleEffect(held == nil ? 1 : 1.025 + 0.04 * share).animation(.snappy(duration: 0.16), value: held == nil)
                .accessibilityHidden(true)
                if m.waits(at: d) {
                    Circle().fill(Look.heart).frame(width: size * 0.26, height: size * 0.26)
                        .overlay { HeartShape().fill(.white).padding(size * 0.055) }
                        .background { Circle().fill(Look.nowBack).padding(-5) }
                        .offset(x: size * 0.35, y: -size * 0.35).transition(.scale.combined(with: .opacity)).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity).frame(height: size)
        .overlay { PressPad(label: label, model: m).frame(width: size, height: size) }
    }

    private var label: String {
        let d = Date()
        return m.pulse(at: d).map { "His heart, \(Int($0.rounded())) beats a minute" } ?? m.faded(at: d).map { "His heart, last at \(Int($0.rounded())) beats a minute" } ?? "His heart, no live pulse"
    }

    // The longest hold is once around
    private func filling(_ share: Double) -> some View {
        ZStack {
            Circle().stroke(Color(0x4A2029), lineWidth: 6)
            Circle().trim(from: 0, to: max(0.004, share)).stroke(Look.pink, style: StrokeStyle(lineWidth: 6, lineCap: .round)).rotationEffect(.degrees(-90))
        }.frame(width: size + 27, height: size + 27).accessibilityHidden(true)
    }

    @ViewBuilder private func rings(_ d: Date) -> some View {
        ForEach(Array(m.waves.enumerated()), id: \.offset) { _, w in
            let f = d.timeIntervalSince(w.at) / (0.9 + 0.12 * w.len), wide = 4.5 + min(11, 4 * w.len)
            if f > 0, f < 1 {
                let q = 1 - (1 - f) * (1 - f)
                Circle().strokeBorder(Look.heart, lineWidth: wide * (1 - 0.45 * q)).frame(width: size, height: size).scaleEffect(1 + 0.52 * q).opacity(0.9 * (1 - q))
            }
        }
        if let b = m.back, d.timeIntervalSince(b) < 1.2 {
            ForEach(0..<2, id: \.self) { i in
                let f = (d.timeIntervalSince(b) - Double(i) * 0.25) / 0.8
                if f > 0, f < 1 {
                    let q = f * f, o = f < 0.35 ? 0.95 * f / 0.35 : f < 0.9 ? 0.95 - 0.15 * (f - 0.35) / 0.55 : 0.8 * (1 - f) / 0.1
                    Circle().strokeBorder(Color(0xFFC2CB), lineWidth: 4.5).frame(width: size, height: size).scaleEffect(1.5 - 0.5 * q).opacity(o)
                }
            }
        }
    }
}

// Her presses on a line of six seconds. A tap is a dot, a hold is as long as she held
struct PressBars: View {
    let list: [[Double]]
    var body: some View {
        Canvas { c, s in
            let k = s.width / Press.whole, h = 11.0, mid = s.height / 2
            c.fill(Path(roundedRect: CGRect(x: 0, y: mid - 1.5, width: s.width, height: 3), cornerRadius: 1.5), with: .color(Color(0x7A3B49)))
            var free = 0.0
            for x in list {
                let w = max(h, x[1] * k), a = min(max(x[0] * k, free), s.width - w)
                c.fill(Path(roundedRect: CGRect(x: a, y: mid - h / 2, width: w, height: h), cornerRadius: h / 2), with: .color(Color(0xFF8FA0)))
                free = a + w + 4
            }
        }.accessibilityHidden(true)
    }
}
