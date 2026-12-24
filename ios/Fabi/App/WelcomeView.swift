import SwiftUI

private struct Mark: View {
    var size: Double, color = Look.heart
    var body: some View { Circle().fill(color).frame(width: size, height: size).overlay { HeartShape().fill(.white).padding(size * 0.2) }.accessibilityHidden(true) }
}

struct MainButton: View {
    let title: String, busy: Bool, go: () -> Void
    init(_ t: String, busy: Bool = false, go: @escaping () -> Void) { title = t; self.busy = busy; self.go = go }
    var body: some View {
        Button(action: go) {
            ZStack { Text(title).type(18, .semibold).opacity(busy ? 0 : 1); if busy { ProgressView().tint(.white) } }
                .frame(maxWidth: .infinity).frame(height: 56).background(Look.heart, in: .rect(cornerRadius: 18))
        }.buttonStyle(.plain).disabled(busy)
    }
}

struct WelcomeView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    @FocusState private var typing: Bool
    @State private var byHand = false   // only when his link does not open the app

    var body: some View {
        @Bindable var m = m
        VStack(spacing: 0) {
            Spacer(minLength: 20)
            Mark(size: room.tight ? 110 : 140)
            Text("Fabi").type(40, .bold).tracking(-0.9).padding(.top, 18)
            Text("How he is, right now.").type(17, .medium, Look.soft)
            Spacer(minLength: 20)
            VStack(alignment: .leading, spacing: 10) {
                if byHand {
                    Text("The letters under his link").type(15, .medium, Look.soft).padding(.leading, 4)
                    TextField("", text: Binding(get: { shown(m.code) }, set: { m.code = Words.code($0) }), prompt: Text("XXXXX XXXXX").foregroundStyle(Color(0x6B555C)))
                        .font(.system(size: 24, weight: .semibold, design: .monospaced)).foregroundStyle(.white).multilineTextAlignment(.center)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled().keyboardType(.asciiCapable).textContentType(.oneTimeCode).submitLabel(.go).focused($typing)
                        .onSubmit { m.signIn() }.accessibilityIdentifier("code").accessibilityLabel("Your code")
                        .frame(height: 62).background(Look.card, in: .rect(cornerRadius: 18))
                } else {
                    Text(m.busy ? "Letting you in" : "Tap the link he sent you").type(24, .bold).tracking(-0.4).frame(maxWidth: .infinity).accessibilityIdentifier("tap-link")
                    Text("It opens this app and lets this phone in.").type(16, .medium, Look.soft).frame(maxWidth: .infinity)
                }
                Text(m.codeNote ?? " ").type(15, .medium, Look.pink).multilineTextAlignment(byHand ? .leading : .center).frame(maxWidth: .infinity, alignment: byHand ? .leading : .center).fixedSize(horizontal: false, vertical: true).padding(.leading, 4).accessibilityIdentifier("code-note")
                if byHand || m.busy || m.code.count == 10 { MainButton(byHand ? "Open" : "Try again", busy: m.busy) { typing = false; m.signIn() }.accessibilityIdentifier("open") }
                else { Button { byHand = true; typing = true } label: { Text("The link does not open").type(16, .medium, Look.soft).frame(height: 56).frame(maxWidth: .infinity).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("by-hand") }
            }
            Button { typing = false; m.startSample() } label: { Text("Look around with sample days").type(16, .medium, Look.soft).frame(height: 52).frame(maxWidth: .infinity).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityIdentifier("sample").padding(.top, 6)
        }
        .padding(.horizontal, 24).padding(.top, room.top).padding(.bottom, room.bottom + 10)
        .frame(width: room.w, height: room.h).background(Look.nowBack.onTapGesture { typing = false })
        .offset(y: typing ? -room.h * 0.26 : 0).animation(.snappy, value: typing)
    }
    private func shown(_ c: String) -> String { c.count > 5 ? "\(c.prefix(5)) \(c.dropFirst(5))" : c }
}

// Asked once, after the code worked and before the system question
struct AskPingsView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Mark(size: 110)
            Text("Three small pings").type(30, .bold).tracking(-0.6).padding(.top, 22)
            VStack(alignment: .leading, spacing: 16) {
                row("moon.fill", Look.purple, "He falls asleep")
                row("cloud.rain.fill", Look.yellow, "He had a rough night")
                row("heart.fill", Look.pink, "He tapped back")
            }.padding(.top, 26)
            Text("You can change each one later.").type(15, .regular, Look.mute).padding(.top, 24)
            Spacer()
            MainButton("Turn on") { m.askPings() }.accessibilityIdentifier("allow")
            Button { m.stage = .live } label: { Text("Not now").type(16, .medium, Look.soft).frame(height: 52).frame(maxWidth: .infinity).contentShape(Rectangle()) }.buttonStyle(.plain).padding(.top, 6).accessibilityIdentifier("not-now")
        }.padding(.horizontal, 24).padding(.top, room.top).padding(.bottom, room.bottom + 10).frame(width: room.w, height: room.h).background(Look.nowBack)
    }
    private func row(_ icon: String, _ c: Color, _ s: String) -> some View { HStack(spacing: 14) { Image(systemName: icon).font(.system(size: 20, weight: .semibold)).foregroundStyle(c).frame(width: 30); Text(s).type(19, .medium) } }
}

struct StoppedView: View {
    @Environment(AppModel.self) private var m
    let room: Room
    var body: some View {
        VStack(spacing: 0) {
            Spacer()
            Mark(size: 110, color: Color(0x3E3338))
            Text("He stopped sharing").type(30, .bold).tracking(-0.6).padding(.top, 22)
            Text("Nothing of his is on this phone. If he starts again, he sends you a new link.").type(17, .regular, Look.soft).multilineTextAlignment(.center).padding(.top, 8)
            Spacer()
            MainButton("I have a new link") { m.signOut() }.accessibilityIdentifier("new-code")
        }.padding(.horizontal, 24).padding(.top, room.top).padding(.bottom, room.bottom + 24).frame(width: room.w, height: room.h).background(Look.nowBack)
    }
}
