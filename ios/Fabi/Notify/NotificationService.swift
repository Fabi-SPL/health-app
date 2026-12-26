import UserNotifications
import WidgetKit

// Apple only carries "something happened". The words and the number are fetched here, on her phone.
final class NotificationService: UNNotificationServiceExtension {
    private var give: ((UNNotificationContent) -> Void)?
    private var plain: UNMutableNotificationContent?
    private var work: Task<Void, Never>?

    override func didReceive(_ r: UNNotificationRequest, withContentHandler h: @escaping (UNNotificationContent) -> Void) {
        let c = (r.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        let kind = c.userInfo["k"] as? String ?? ""
        write(Words.ping(kind, nil), c)
        give = h; plain = c
        work = Task { [weak self] in
            if kind != "b", kind != "h", let key = KeyBox.read(), let day = try? await Door.day(key) { self?.write(Words.ping(kind, day), c) }
            WidgetCenter.shared.reloadAllTimelines()
            self?.finish()
        }
    }
    override func serviceExtensionTimeWillExpire() { work?.cancel(); finish() }

    private func write(_ w: (title: String, body: String), _ c: UNMutableNotificationContent) { c.title = w.title; c.body = w.body }
    private func finish() {
        guard let give, let plain else { return }
        self.give = nil
        give(plain)
    }
}
