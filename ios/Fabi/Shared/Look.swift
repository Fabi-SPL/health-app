import SwiftUI

extension Color {
    init(_ hex: UInt32, _ o: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 255) / 255, green: Double((hex >> 8) & 255) / 255, blue: Double(hex & 255) / 255, opacity: o)
    }
}

enum Look {
    static let nowBack = Color(0x120A0D), sleepBack = Color(0x0D0B17), dayBack = Color(0x140C07)
    static let card = Color(0x2A181D), soft = Color(0xD5C3C9), mute = Color(0xB9A3AA)
    static let heart = Color(0xFF4F68), pink = Color(0xFF6F84), purple = Color(0x9C8EFF), orange = Color(0xFF8A3D), teal = Color(0x2FD3C3), yellow = Color(0xF5C542), green = Color(0x34D27B), red = Color(0xFF5D5D)

    static func orb(_ s: HisState?) -> Color { s == .awake ? heart : s == .asleep ? Color(0x6A3F6E) : Color(0x3E3338) }
    static func energy(_ v: Double, asleep: Bool) -> Color { asleep || v >= 65 ? teal : v >= 40 ? yellow : pink }
    static func recovery(_ v: Double) -> Color { v >= 67 ? green : v >= 34 ? yellow : red }
}

// The flat heart, drawn on a 24 by 24 grid
struct HeartShape: Shape {
    func path(in r: CGRect) -> Path {
        let k = min(r.width, r.height) / 24, ox = r.midX - 12 * k, oy = r.midY - 12 * k
        func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: ox + x * k, y: oy + y * k) }
        var a = Path()
        a.move(to: p(12, 21))
        a.addCurve(to: p(2, 8.3), control1: p(6, 16), control2: p(2, 12.6))
        a.addArc(center: p(7.298, 8.446), radius: 5.3 * k, startAngle: .degrees(181.58), endAngle: .degrees(332.51), clockwise: false)
        a.addArc(center: p(16.702, 8.446), radius: 5.3 * k, startAngle: .degrees(207.49), endAngle: .degrees(358.42), clockwise: false)
        a.addCurve(to: p(12, 21), control1: p(22, 12.6), control2: p(18, 16))
        a.closeSubpath()
        return a
    }
}

extension View {
    // Fixed digits so numbers do not dance
    func type(_ size: Double, _ w: Font.Weight = .regular, _ c: Color = .white) -> some View {
        font(.system(size: size, weight: w)).foregroundStyle(c).monospacedDigit()
    }
}
