import SwiftUI

// The widget as she sees it. Also drawn in Settings as a preview.
struct WidgetFace: View {
    var title: String, lines: [String], color: Color, wide: Bool
    var body: some View {
        if wide {
            HStack(spacing: 12) {
                words(25, 17)
                Spacer(minLength: 0)
                mark(88)
            }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                mark(46)
                Spacer(minLength: 6)
                words(19, 15)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private func words(_ a: Double, _ b: Double) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).type(a, .bold).tracking(-0.4).lineLimit(1).minimumScaleFactor(0.7).padding(.bottom, wide ? 5 : 2)
            ForEach(lines, id: \.self) { Text($0).type(b, .medium, Look.soft).lineLimit(1).minimumScaleFactor(0.7).privacySensitive() }
        }
    }
    private func mark(_ s: Double) -> some View { Circle().fill(color).frame(width: s, height: s).overlay { HeartShape().fill(.white).padding(s * 0.216) } }
}
