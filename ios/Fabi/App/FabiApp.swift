import SwiftUI
import UserNotifications

@main
struct FabiApp: App {
    @UIApplicationDelegateAdaptor(Phone.self) private var phone
    @Environment(\.scenePhase) private var phase
    private let m = AppModel.shared

    var body: some Scene {
        WindowGroup {
            RootView().environment(m).preferredColorScheme(.dark).tint(Look.heart)
                .onOpenURL { m.open($0) }
                .onChange(of: phase, initial: true) { _, p in
                    if p == .active { m.wake() }
                    if p == .background { m.rest() }
                }
        }
    }
}

final class Phone: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ a: UIApplication, didFinishLaunchingWithOptions o: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }
    func application(_ a: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken t: Data) { Task { @MainActor in AppModel.shared.got(token: t) } }

    func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification) async -> UNNotificationPresentationOptions {
        // the heart on screen already shows that he tapped back
        let k = n.request.content.userInfo["k"] as? String
        return k == "b" ? [] : [.banner, .sound]
    }
    func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse) async {
        let k = r.notification.request.content.userInfo["k"] as? String
        await MainActor.run { AppModel.shared.opened(ping: k) }
    }
}

// The size of this phone and the gaps that follow from it
struct Room {
    var w: Double, h: Double, top: Double, bottom: Double
    var tight: Bool { h <= 720 }
    var g: Double { max(4, min(12, 12 - top * 0.15)) }
    var orb: Double { tight ? max(150, min(0.56 * w, 0.27 * h, 244)) : max(150, min(0.56 * w, 0.285 * h - 0.8 * top, 244)) }
    var ring: Double { tight ? min(0.20 * w, 80) : min(0.24 * w, 98) }
}

struct RootView: View {
    @Environment(AppModel.self) private var m

    var body: some View {
        GeometryReader { g in
            let room = Room(w: g.size.width, h: g.size.height + g.safeAreaInsets.top + g.safeAreaInsets.bottom, top: g.safeAreaInsets.top, bottom: g.safeAreaInsets.bottom)
            Group {
                switch m.stage {
                case .welcome: WelcomeView(room: room)
                case .askPings: AskPingsView(room: room)
                case .stopped: StoppedView(room: room)
                case .live, .sample: Pages(room: room)
                }
            }
            .frame(width: room.w, height: room.h)
            .ignoresSafeArea()
        }
        .background(Look.nowBack.ignoresSafeArea())
        .ignoresSafeArea(.keyboard)
    }
}

struct Pages: View {
    @Environment(AppModel.self) private var m
    let room: Room
    @State private var at: AppModel.Tab? = .now

    var body: some View {
        @Bindable var m = m
        ScrollView(.horizontal) {
            HStack(spacing: 0) {
                NowView(room: room).frame(width: room.w, height: room.h).id(AppModel.Tab.now)
                SleepView(room: room).frame(width: room.w, height: room.h).id(AppModel.Tab.sleep)
                DayView(room: room).frame(width: room.w, height: room.h).id(AppModel.Tab.day)
            }.scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging).scrollPosition(id: $at).scrollIndicators(.hidden)
        .frame(width: room.w, height: room.h)
        .onChange(of: at) { if let at, at != m.tab { m.tab = at } }
        .onChange(of: m.tab) { if at != m.tab { withAnimation(.snappy(duration: 0.34)) { at = m.tab } } }
        // a ping or the widget opens the app on Sleep. The pages only move there once they are laid out
        .task { if at != m.tab { at = m.tab } }
        .overlay(alignment: .bottom) { TabBar(room: room) }
        .sheet(isPresented: $m.settingsOpen) { SettingsView(room: room) }
        .sensoryFeedback(.selection, trigger: m.tab)
    }
}

extension AppModel.Tab {
    var back: Color { self == .now ? Look.nowBack : self == .sleep ? Look.sleepBack : Look.dayBack }
    var tint: Color { self == .now ? Color(0xFF5F76) : self == .sleep ? Look.purple : Look.orange }
    var name: String { self == .now ? "Now" : self == .sleep ? "Sleep" : "Day" }
}

struct TabBar: View {
    @Environment(AppModel.self) private var m
    let room: Room
    var body: some View {
        HStack(spacing: 0) {
            ForEach(AppModel.Tab.allCases, id: \.self) { t in
                Button { m.tab = t } label: {
                    VStack(spacing: 2) {
                        Group {
                            switch t {
                            case .now: HeartShape().frame(width: 25, height: 25)
                            case .sleep: Image(systemName: "moon.fill").font(.system(size: 21, weight: .medium))
                            case .day: Image(systemName: "gauge.with.needle").font(.system(size: 21, weight: .semibold))
                            }
                        }.frame(height: 25)
                        Text(t.name).font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(m.tab == t ? t.tint : Color(0x8F7E84))
                    .frame(maxWidth: .infinity).frame(height: 54).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(m.tab == t ? .isSelected : []).accessibilityIdentifier("tab-\(t.name)")
            }
        }
        .padding(.horizontal, 14).padding(.top, 5).padding(.bottom, room.bottom)
        .background(alignment: .top) {
            VStack(spacing: 0) { LinearGradient(colors: [m.tab.back.opacity(0), m.tab.back], startPoint: .top, endPoint: .bottom).frame(height: 13); m.tab.back }
        }
    }
}

// One scrolling page, with the clock strip of the phone kept clean. The settings button scrolls away with it
struct Page<Inside: View>: View {
    @Environment(AppModel.self) private var m
    let room: Room, tab: AppModel.Tab
    @ViewBuilder var inside: Inside
    var body: some View {
        ScrollViewReader { r in
            ScrollView {
                VStack(spacing: 0) { inside; Color.clear.frame(height: room.bottom + 72).id("end") }.frame(width: room.w)
                    .overlay(alignment: .topTrailing) {
                        Button { m.settingsOpen = true } label: { Image(systemName: "slider.horizontal.3").font(.system(size: 20, weight: .medium)).foregroundStyle(Look.soft).frame(width: 48, height: 48).contentShape(Rectangle()) }
                            .accessibilityLabel("Settings").accessibilityIdentifier("settings").padding(.top, room.top + (room.tight ? 4 : 10)).padding(.trailing, 12)
                    }
            }
            .scrollIndicators(.hidden)
            #if DEBUG
            .task {
                let s = UserDefaults.standard.string(forKey: "scroll")
                guard s != nil, m.tab == tab else { return }
                try? await Task.sleep(for: .milliseconds(400))
                r.scrollTo(s == "end" ? "end" : "mid", anchor: s == "end" ? .bottom : .top)
            }
            #endif
        }
        .background(tab.back)
        .overlay(alignment: .top) { tab.back.frame(height: room.top) }
    }
}
