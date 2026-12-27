import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var m
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    let room: Room
    @State private var sure = false
    private let back = Color(0x1D1216), box = Color(0x2B1B20), sub = Color(0xC9B4BB), line = Color(0x3E2A31)

    var body: some View {
        NavigationStack {
            ScrollViewReader { r in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        title("Pings")
                        if m.allowed == false, !m.isSample { off }
                        if let p = m.pings { pings(p) } else { Text(m.wire == .offline ? "No connection" : "One moment").type(17, .medium, sub).frame(maxWidth: .infinity).padding(.vertical, 24).background(box, in: .rect(cornerRadius: 20)) }
                        if let n = m.settingsNote { Text(n).type(15, .medium, Look.pink).padding(.top, 10).padding(.horizontal, 16) }
                        if let p = m.pings { lock(p).padding(.top, 14) }
                        title("Widget").padding(.top, 32)
                        widget
                        foot.padding(.top, 28).id("end")
                    }.padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 26)
                }
                .scrollIndicators(.hidden).background(back)
                #if DEBUG
                .task { if UserDefaults.standard.string(forKey: "scroll") == "end" { try? await Task.sleep(for: .milliseconds(500)); r.scrollTo("end", anchor: .bottom) } }
                #endif
            }
            .navigationTitle("Settings").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.fontWeight(.semibold).tint(Color(0xFF7F92)).accessibilityIdentifier("done") } }
            .toolbarBackground(back, for: .navigationBar)
        }
        .presentationDragIndicator(.visible).presentationCornerRadius(26).presentationBackground(back).preferredColorScheme(.dark)
        .task { await m.look() }
    }

    private func title(_ s: String) -> some View { Text(s).type(20, .bold).frame(height: 25).padding(.bottom, 10).accessibilityAddTraits(.isHeader) }

    private var off: some View {
        Button { if let u = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(u) } } label: {
            HStack { VStack(alignment: .leading, spacing: 2) { Text("Notifications are off").type(17, .semibold); Text("Turn them on in your iPhone settings").type(14, .regular, sub) }; Spacer(); Image(systemName: "chevron.right").foregroundStyle(sub) }
                .padding(16).background(Color(0x4A2029), in: .rect(cornerRadius: 20))
        }.buttonStyle(.plain).padding(.bottom, 12)
    }

    // ---------- the pings
    private func pings(_ p: Pings) -> some View {
        VStack(spacing: 12) {
            VStack(spacing: 0) {
                flip("He falls asleep", nil, p.asleep, "ping-asleep") { on in m.change(["asleep": on]) { $0.asleep = on } }.frame(height: 56)
                line.frame(height: 1)
                flip("He tapped back", nil, p.back, "ping-back") { on in m.change(["back": on]) { $0.back = on } }.frame(height: 56)
                if let on = p.hello {
                    line.frame(height: 1)
                    flip("He thinks of you", "Two taps on his band, out of nowhere", on, "ping-hello") { on in m.change(["hello": on]) { $0.hello = on } }.frame(height: 66)
                }
            }.padding(.horizontal, 16).background(box, in: .rect(cornerRadius: 20))
            VStack(alignment: .leading, spacing: 0) {
                flip("He had a rough night", p.rough ? "Under \(Words.hours(p.roughUnderMin)), \(p.roughAt.map { "at \($0)" } ?? "when he gets up")" : nil, p.rough, "ping-rough") { on in m.change(["rough": on]) { $0.rough = on } }.frame(height: 66)
                if p.rough { rough(p) }
            }.padding(.horizontal, 16).background(box, in: .rect(cornerRadius: 20))
        }
    }
    private func flip(_ name: String, _ more: String?, _ on: Bool, _ id: String, _ set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: { on }, set: set)) {
            VStack(alignment: .leading, spacing: 0) { Text(name).type(17, .medium); if let more { Text(more).type(14, .regular, sub) } }
        }.tint(Look.heart).accessibilityIdentifier(id)
    }

    private func rough(_ p: Pings) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            small("He slept under").padding(.bottom, 8)
            seg([(360, "6 hours"), (390, "6½ hours"), (420, "7 hours")], p.roughUnderMin) { v in m.change(["rough_under_min": v]) { $0.roughUnderMin = v } }
            if let o = Words.often(p.often?["\(p.roughUnderMin)"]) { small(o).padding(.top, 8) }
            small("Ping comes").padding(.top, 18).padding(.bottom, 8)
            seg([(1, "At a set time"), (0, "When he gets up")], p.roughAt == nil ? 0 : 1) { v in
                let at: String? = v == 1 ? "10:00" : nil
                m.change(["rough_at": at ?? NSNull()]) { $0.roughAt = at }
            }
            if let at = p.roughAt {
                HStack { Text("Your time").type(17, .medium); Spacer(); DatePicker("Your time", selection: time(at), displayedComponents: .hourAndMinute).labelsHidden().datePickerStyle(.compact) }.frame(height: 48).padding(.top, 14)
                small("On your clock, not his.").padding(.top, 2)
            } else { small("Could be the middle of the night for you.").padding(.top, 12) }
        }.padding(.bottom, 16)
    }
    private func small(_ s: String) -> some View { Text(s).type(15, .regular, sub).fixedSize(horizontal: false, vertical: true) }

    private func time(_ at: String) -> Binding<Date> {
        let c = Calendar.current, p = at.split(separator: ":").compactMap { Int($0) }
        let d = c.date(bySettingHour: p.first ?? 10, minute: p.last ?? 0, second: 0, of: Date()) ?? Date()
        return Binding(get: { d }, set: { n in
            let x = c.dateComponents([.hour, .minute], from: n), s = String(format: "%02d:%02d", x.hour ?? 10, x.minute ?? 0)
            if s != at { m.change(["rough_at": s]) { $0.roughAt = s } }
        })
    }

    private func seg(_ list: [(Int, String)], _ on: Int, _ set: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 7) {
            ForEach(list, id: \.0) { x in
                Button { if x.0 != on { set(x.0) } } label: { Text(x.1).type(15, .semibold, x.0 == on ? .white : Look.soft).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth: .infinity).frame(height: 46).background(x.0 == on ? Look.heart : Color(0x3B252C), in: .rect(cornerRadius: 14)) }
                    .buttonStyle(.plain).accessibilityAddTraits(x.0 == on ? .isSelected : []).accessibilityIdentifier("seg-\(x.0)")
            }
        }
    }

    // ---------- how they look when they arrive
    private let sky = LinearGradient(stops: [.init(color: Color(0x4F6E98), location: 0), .init(color: Color(0x77679A), location: 0.55), .init(color: Color(0x3E4468), location: 1)], startPoint: .top, endPoint: .bottom)
    private func lock(_ p: Pings) -> some View {
        let sleep = p.roughUnderMin <= 360 ? 312.0 : p.roughUnderMin <= 390 ? 374 : 404
        return VStack(spacing: 7) {
            Text(Date.now.formatted(.dateTime.weekday(.wide).day().month(.abbreviated).locale(Locale(identifier: "en_GB")))).type(16, .semibold, Color(0xE4DEE8))
            Text(p.roughAt ?? "08:53").type(52, .semibold).tracking(-1).frame(height: 56).padding(.bottom, 3)
            if p.rough { ping("Fabi slept \(Words.dur(sleep))", "Go easy on him today", "now") }
            if p.back { ping("Fabi tapped back", "Two taps on his band", "12m ago") }
            if p.hello == true { ping("Fabi thought of you", "Two taps on his band", "2h ago") }
            if p.asleep { ping("Fabi is asleep", "Since 02:57 his time", "7h ago") }
            if !p.rough, !p.back, !p.asleep, p.hello != true { Text("No pings").type(15, .regular, Color(0xE4DEE8)).frame(height: 40) }
        }.padding(.init(top: 16, leading: 10, bottom: 14, trailing: 10)).frame(maxWidth: .infinity).background(sky, in: .rect(cornerRadius: 28)).accessibilityElement(children: .ignore).accessibilityLabel("Example of the pings on your lock screen")
    }
    private func ping(_ a: String, _ b: String, _ when: String) -> some View {
        HStack(spacing: 11) {
            Image("Collar").resizable().frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) { Text(a).type(15, .semibold); Text(b).type(15, .regular, Color(0xE4DEE8)) }
            Spacer(minLength: 0)
            Text(when).type(13, .regular, Color(0xC9C2D2)).frame(maxHeight: .infinity, alignment: .top)
        }.padding(.init(top: 11, leading: 11, bottom: 11, trailing: 14)).fixedSize(horizontal: false, vertical: true).background(Color(0x262030, 0.72), in: .rect(cornerRadius: 22))
    }

    private var widget: some View {
        let w = m.now.map { Words.widget($0, m.day, at: m.moment(Date())) } ?? ("Good day", ["Slept 7h 29m", "Recovery 72"])
        return VStack(alignment: .leading, spacing: 12) {
            WidgetFace(title: w.0, lines: w.1, color: Look.orb(m.state ?? .awake), wide: true).padding(.horizontal, 20).frame(height: 148).background(Color(0x1B0D12), in: .rect(cornerRadius: 26)).padding(14).background(sky, in: .rect(cornerRadius: 28))
            small("Hold a free spot on your home screen, tap Edit, then Add Widget, and pick Fabi.").padding(.horizontal, 4)
        }
    }

    private var foot: some View {
        VStack(spacing: 0) {
            if m.isSample {
                Text("These are sample days, not his real ones.").type(14, .regular, Color(0xA38C93)).padding(.top, 16)
                wide("Leave the sample days", "enter-code") { m.endSample() }
            } else {
                wide("What this app sees", "privacy") { if let u = URL(string: Door.address + "/privacy") { openURL(u) } }
                line.frame(height: 1)
                wide("Sign out", "sign-out", Look.pink) { sure = true }
                    .confirmationDialog("Sign out on this phone?", isPresented: $sure, titleVisibility: .visible) { Button("Sign out", role: .destructive) { m.signOut() } } message: { Text("You need a new link from him to get back in.") }
            }
        }.background(box, in: .rect(cornerRadius: 20))
    }
    private func wide(_ s: String, _ id: String, _ c: Color = .white, _ go: @escaping () -> Void) -> some View { Button(action: go) { Text(s).type(17, .medium, c).frame(maxWidth: .infinity).frame(height: 54).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier(id) }
}
