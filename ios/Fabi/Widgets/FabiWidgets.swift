import SwiftUI
import WidgetKit

struct Entry: TimelineEntry {
    var date: Date
    var title: String
    var lines: [String]
    var color: Color
    static let sample = Entry(date: .now, title: "Good day", lines: ["Slept 7h 29m", "Recovery 72"], color: Look.heart)
    static let out = Entry(date: .now, title: "Fabi", lines: ["Open the app", "to sign in"], color: Color(0x3E3338))
}

// The last good answer, kept in memory only, so one failed fetch does not blank the widget
private actor Last {
    static let shared = Last()
    private var entry: Entry?
    func keep(_ e: Entry?) { entry = e }
    func recent() -> Entry? { entry.flatMap { Date().timeIntervalSince($0.date) < 3600 ? $0 : nil } }
}

struct Provider: TimelineProvider {
    func placeholder(in c: Context) -> Entry { .sample }
    func getSnapshot(in c: Context, completion: @escaping (Entry) -> Void) {
        if c.isPreview { completion(.sample) } else { Task { completion(await fetch().0) } }
    }
    func getTimeline(in c: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        Task { let (e, next) = await fetch(); completion(Timeline(entries: [e], policy: .after(Date() + next))) }
    }
    private func fetch() async -> (Entry, Double) {
        guard let key = KeyBox.read() else { await Last.shared.keep(nil); return (.out, 3600) }
        do {
            let n = try await Door.now(key), day = try? await Door.day(key), w = Words.widget(n, day, at: Date())
            let e = Entry(date: .now, title: w.title, lines: w.lines, color: Look.orb(n.state))
            await Last.shared.keep(e)
            return (e, 900)
        } catch DoorError.signedOut { return (.out, 3600) } catch DoorError.stopped {
            return (Entry(date: .now, title: "Sharing is off", lines: ["He stopped it", "for now"], color: Color(0x3E3338)), 3600)
        } catch {
            return (await Last.shared.recent() ?? Entry(date: .now, title: "No connection", lines: ["It comes back", "by itself"], color: Color(0x3E3338)), 300)
        }
    }
}

struct FabiWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "fabi.now", provider: Provider()) { e in Shown(e: e).containerBackground(Color(0x1B0D12), for: .widget) }
            .configurationDisplayName("Fabi").description("How he is right now.").supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct Shown: View {
    @Environment(\.widgetFamily) private var family
    let e: Entry
    var body: some View { WidgetFace(title: e.title, lines: e.lines, color: e.color, wide: family == .systemMedium).environment(\.colorScheme, .dark) }
}

@main
struct FabiWidgets: WidgetBundle { var body: some Widget { FabiWidget() } }
