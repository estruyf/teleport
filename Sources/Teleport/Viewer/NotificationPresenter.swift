import AppKit
import TeleportCore
import UserNotifications

/// Shows the host's notifications from shared apps as Teleport's own, with the app's icon beside them.
/// Clicking one hands its app and banner to `onOpen`.
@MainActor
final class NotificationPresenter: NSObject {
    var onOpen: ((_ id: String, _ bundleID: String) -> Void)?
    private var askedForPermission = false

    /// `swift run` has no bundle, and the notification center traps without one.
    private var center: UNUserNotificationCenter? {
        Bundle.main.bundleIdentifier == nil ? nil : .current()
    }

    override init() {
        super.init()
        // Set before launch finishes, so a click that launches Teleport still arrives.
        center?.delegate = self
    }

    func show(_ notification: RemoteNotification, icon: NSImage?) async {
        guard let center, await allowed(center) else { return }
        let content = UNMutableNotificationContent()
        // The banner shows Teleport's icon, so say which app it is from.
        content.title = notification.title.isEmpty ? notification.app : notification.title
        content.subtitle = (notification.title.isEmpty ? [notification.subtitle] : [notification.app, notification.subtitle])
            .filter { !$0.isEmpty }.joined(separator: " · ")
        content.body = notification.body
        content.sound = .default
        content.threadIdentifier = notification.bundleID
        content.userInfo = [Keys.id: notification.id, Keys.bundleID: notification.bundleID]
        if let attachment = Self.iconAttachment(icon) { content.attachments = [attachment] }
        let request = UNNotificationRequest(identifier: "\(notification.bundleID).\(notification.id)", content: content, trigger: nil)
        Self.post(request, to: center, what: "one from \(notification.bundleID)")
    }

    /// A file from the host landed in Downloads; clicking the notification shows it in Finder.
    func showDownload(_ file: URL, app: String?, hostName: String) async {
        guard let center, await allowed(center) else { return }
        let content = UNMutableNotificationContent()
        content.title = file.lastPathComponent
        content.subtitle = [app, hostName].compactMap { $0 }.joined(separator: " on ")
        content.body = "Saved to Downloads. Click to show it in Finder."
        content.userInfo = [Keys.file: file.path]
        let request = UNNotificationRequest(identifier: "download.\(UUID().uuidString)", content: content, trigger: nil)
        Self.post(request, to: center, what: "a download")
    }

    /// Asks once; after that the answer lives in System Settings › Notifications › Teleport.
    ///
    /// Every call into the notification center here uses its completion-handler form, never Swift's
    /// generated `async` versions: Teleport 0.3.0 crashed inside the continuation that `await center.add(_:)`
    /// resumes from the center's callback. See `firstAnswer`.
    private func allowed(_ center: UNUserNotificationCenter) async -> Bool {
        let status = (try? await firstAnswer("UserNotifications", "a settings request") { (done: @escaping @Sendable (Result<UNAuthorizationStatus, Error>) -> Void) in
            center.getNotificationSettings { done(.success($0.authorizationStatus)) }
        }) ?? .notDetermined
        if status == .notDetermined, !askedForPermission {
            askedForPermission = true
            return (try? await firstAnswer("UserNotifications", "the permission request") { (done: @escaping @Sendable (Result<Bool, Error>) -> Void) in
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in done(.success(granted)) }
            }) ?? false
        }
        return status == .authorized || status == .provisional
    }

    /// Synchronous on purpose, so it calls the completion-handler `add`, not the async one; see `allowed(_:)`.
    private nonisolated static func post(_ request: UNNotificationRequest, to center: UNUserNotificationCenter, what: String) {
        center.add(request) { error in
            if let error { Log.warn("notifications: could not show \(what): \(error)") }
        }
    }

    /// The attachment's file is moved into the notification store, so each one gets its own copy.
    private static func iconAttachment(_ icon: NSImage?) -> UNNotificationAttachment? {
        guard let png = icon?.pngData(size: 128) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("teleport-icon-\(UUID().uuidString).png")
        guard (try? png.write(to: url)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "icon", url: url)
    }

    private enum Keys {
        static let id = "id"
        static let bundleID = "bundleID"
        static let file = "file"
    }
}

extension NotificationPresenter: UNUserNotificationCenterDelegate {
    // The completion-handler forms, not the `async` ones, for the same reason as in `allowed(_:)`.

    /// Show it even while Teleport is the active app, which it is whenever a portal has focus.
    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void)
    {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void)
    {
        defer { completionHandler() }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let info = response.notification.request.content.userInfo
        if let path = info[Keys.file] as? String {
            DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
            return
        }
        guard let id = info[Keys.id] as? String, let bundleID = info[Keys.bundleID] as? String else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.onOpen?(id, bundleID) } }
    }
}
