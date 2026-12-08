import Foundation

/// Messages between host and viewer. Control calls go over LiveKit RPC,
/// input events over the data channel on the `input` topic.
public enum RPCMethod {
    public static let list = "teleport.list"
    public static let open = "teleport.open"
    public static let close = "teleport.close"
    public static let resize = "teleport.resize"
}

public enum Topic {
    public static let input = "input"
}

public enum TrackName {
    public static func forWindow(_ id: UInt32) -> String { "win-\(id)" }

    public static func windowID(from name: String) -> UInt32? {
        guard name.hasPrefix("win-") else { return nil }
        return UInt32(name.dropFirst(4))
    }
}

public struct WindowInfo: Codable, Hashable, Identifiable {
    public var id: UInt32
    public var app: String
    public var bundleID: String
    public var title: String
    /// Size in points.
    public var width: Double
    public var height: Double

    public init(id: UInt32, app: String, bundleID: String, title: String, width: Double, height: Double) {
        self.id = id
        self.app = app
        self.bundleID = bundleID
        self.title = title
        self.width = width
        self.height = height
    }
}

public struct OpenRequest: Codable {
    public var windowID: UInt32
    public init(windowID: UInt32) { self.windowID = windowID }
}

public struct OpenResponse: Codable {
    public var trackName: String
    public var window: WindowInfo
    /// Video pixels per window point (2 on a Retina display). Nil from hosts before 0.3.
    public var scale: Double?
    /// The biggest the window can get on the host, in points: its display minus the menu bar and
    /// Dock. A portal asking for more gets this, so the viewer stops there. Nil from hosts before 0.3.1.
    public var maxWidth: Double?
    public var maxHeight: Double?
    public init(trackName: String, window: WindowInfo, scale: Double? = nil, maxWidth: Double? = nil, maxHeight: Double? = nil) {
        self.trackName = trackName
        self.window = window
        self.scale = scale
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
    }
}

public struct CloseRequest: Codable {
    public var windowID: UInt32
    public init(windowID: UInt32) { self.windowID = windowID }
}

public struct ResizeRequest: Codable {
    public var windowID: UInt32
    /// Size in points.
    public var width: Double
    public var height: Double
    public init(windowID: UInt32, width: Double, height: Double) {
        self.windowID = windowID
        self.width = width
        self.height = height
    }
}

/// One mouse or keyboard event, in coordinates normalised to the window (0...1, top-left origin).
public struct InputEvent: Codable {
    public enum Kind: String, Codable {
        case mouseMove, mouseDown, mouseUp, mouseDrag, scroll, keyDown, keyUp
    }

    public var kind: Kind
    public var windowID: UInt32
    public var x: Double = 0
    public var y: Double = 0
    /// 0 = left, 1 = right, 2+ = other.
    public var button: Int = 0
    public var clickCount: Int = 1
    public var keyCode: UInt16 = 0
    /// `CGEventFlags` raw value.
    public var flags: UInt64 = 0
    public var scrollX: Double = 0
    public var scrollY: Double = 0

    public init(kind: Kind, windowID: UInt32) {
        self.kind = kind
        self.windowID = windowID
    }
}

public extension Encodable {
    func jsonString() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

public extension Decodable {
    static func fromJSON(_ string: String) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(string.utf8))
    }
}

/// RPC replies carry either the result or `{"error": "..."}`, since LiveKit only
/// passes built-in error types through intact.
public struct RPCFailure: Codable, Error, CustomStringConvertible {
    public var error: String
    public init(_ error: String) { self.error = error }
    public var description: String { error }
}

public enum RPCReply {
    public static func wrap(_ body: () async throws -> String) async -> String {
        do {
            return try await body()
        } catch {
            return (try? RPCFailure(String(describing: error)).jsonString()) ?? "{\"error\":\"unknown\"}"
        }
    }

    public static func decode<T: Decodable>(_: T.Type, from payload: String) throws -> T {
        if let failure = try? RPCFailure.fromJSON(payload) {
            throw failure
        }
        return try T.fromJSON(payload)
    }
}

// MARK: - Apps

public extension RPCMethod {
    static let apps = "teleport.apps"
    static let launch = "teleport.launch"
    static let icon = "teleport.icon"
    static let quit = "teleport.quit"
}

/// An app the host may share: installed, possibly running, with its current windows.
public struct AppInfo: Codable, Hashable, Identifiable {
    public var bundleID: String
    public var name: String
    public var running: Bool
    public var windows: [WindowInfo]

    public var id: String { bundleID }

    public init(bundleID: String, name: String, running: Bool, windows: [WindowInfo]) {
        self.bundleID = bundleID
        self.name = name
        self.running = running
        self.windows = windows
    }
}

public struct LaunchRequest: Codable {
    public var bundleID: String
    /// When the app already runs, ask it for a new window (⌘N) instead of just activating it.
    public var newWindow: Bool
    public init(bundleID: String, newWindow: Bool) {
        self.bundleID = bundleID
        self.newWindow = newWindow
    }
}

/// Windows that appeared for the app after the launch; the viewer opens them.
public struct LaunchResponse: Codable {
    public var windows: [WindowInfo]
    public init(windows: [WindowInfo]) { self.windows = windows }
}

public struct QuitRequest: Codable {
    public var bundleID: String
    /// Kill it instead of asking; unsaved changes are lost.
    public var force: Bool
    public init(bundleID: String, force: Bool) {
        self.bundleID = bundleID
        self.force = force
    }
}

/// False when the app is still running, usually because it asks to save changes.
public struct QuitResponse: Codable {
    public var quit: Bool
    public init(quit: Bool) { self.quit = quit }
}

public struct IconRequest: Codable {
    public var bundleID: String
    /// Pixel size wanted. Nil asks for the largest that fits one reply, which is all hosts before 0.3 send.
    public var size: Int?
    /// Which part of the base64 PNG to send, when it takes more than one reply.
    public var part: Int?
    public init(bundleID: String, size: Int? = nil, part: Int? = nil) {
        self.bundleID = bundleID
        self.size = size
        self.part = part
    }
}

/// PNG, base64. A reply is capped at 15 KB, so a large icon comes in `parts` pieces.
public struct IconResponse: Codable {
    public var png: String
    /// How many parts the whole icon has; nil means this is all of it.
    public var parts: Int?
    public init(png: String, parts: Int? = nil) {
        self.png = png
        self.parts = parts
    }
}

// MARK: - Files and control

public extension Topic {
    /// Byte streams carrying dropped files, host-bound.
    static let files = "files"
}

public extension RPCMethod {
    /// Host to viewer: your pairing was revoked, disconnect.
    static let kick = "teleport.kick"
}

/// Attributes on a file stream: where on the window it was dropped.
public enum FileDropKeys {
    public static let windowID = "windowID"
    public static let x = "x"
    public static let y = "y"
}

// MARK: - Clipboard

public extension Topic {
    /// Clipboard text, both directions. Data packets are capped at 15 KB; longer text is skipped.
    static let clipboard = "clipboard"
}

public struct ClipboardMessage: Codable {
    public var text: String
    public init(text: String) { self.text = text }
}

// MARK: - Host status

public extension Topic {
    /// Host to viewer: sent when a viewer joins and whenever it changes.
    static let hostStatus = "hostStatus"
}

public struct HostStatus: Codable, Equatable {
    /// The host's screen is locked, so typing and new windows can't reach its apps.
    public var locked: Bool
    /// A shared app on the host is listening to a microphone (in a call, say), and the host
    /// passes the viewer's microphone on to it. Nil from hosts before sound.
    public var microphoneWanted: Bool?
    public init(locked: Bool, microphoneWanted: Bool? = nil) {
        self.locked = locked
        self.microphoneWanted = microphoneWanted
    }
}

// MARK: - Sound

public extension TrackName {
    /// Host to viewer: the sound of the shared apps.
    static let appAudio = "app-audio"
    /// Viewer to host: this Mac's microphone, while a shared app on the host listens to one.
    static let microphone = "viewer-mic"
}

// MARK: - Clipboard images, downloads and badges

public extension Topic {
    /// Clipboard images as PNG byte streams, both directions.
    static let clipboardImage = "clipboard-image"
    /// Host to viewer: files a shared app saved to the host's Downloads, as byte streams.
    static let downloads = "downloads"
    /// Host to viewer: the Dock badges (unread counts) of the shared apps.
    static let badges = "badges"
}

/// Attributes on a `downloads` stream.
public enum DownloadKeys {
    /// The name of the shared app that saved the file.
    public static let app = "app"
}

/// Badge text by bundle ID; an app without a badge is left out. Sent whole whenever one changes.
public struct AppBadges: Codable, Equatable {
    public var badges: [String: String]
    public init(badges: [String: String]) { self.badges = badges }
}

public enum Discovery {
    public static let serviceType = "_teleport._tcp"
}

// MARK: - Notifications

public extension Topic {
    /// Host to viewer: a notification an app shared with the viewer showed on the host.
    static let notifications = "notifications"
}

public extension RPCMethod {
    /// Viewer to host: the notification was clicked; click it on the host too, so its app opens where it points.
    static let showNotification = "teleport.showNotification"
}

/// A notification banner from a shared app, as the host saw it.
public struct RemoteNotification: Codable, Equatable {
    /// The banner's identifier on the host, for `showNotification`.
    public var id: String
    public var bundleID: String
    /// The app's name as the host shows it.
    public var app: String
    public var title: String
    public var subtitle: String
    public var body: String

    public init(id: String, bundleID: String, app: String, title: String, subtitle: String, body: String) {
        self.id = id
        self.bundleID = bundleID
        self.app = app
        self.title = title
        self.subtitle = subtitle
        self.body = body
    }

    /// Data packets are capped at 15 KB; a banner never shows this much text anyway.
    public func trimmed() -> RemoteNotification {
        func cut(_ text: String, _ limit: Int) -> String { text.count > limit ? String(text.prefix(limit - 1)) + "…" : text }
        return RemoteNotification(id: String(id.prefix(64)), bundleID: bundleID, app: cut(app, 100), title: cut(title, 300),
                                  subtitle: cut(subtitle, 300), body: cut(body, 2000))
    }
}

public struct ShowNotificationRequest: Codable {
    public var id: String
    public var bundleID: String
    public init(id: String, bundleID: String) {
        self.id = id
        self.bundleID = bundleID
    }
}

/// `clicked` is false when the banner was gone from the host; the app was brought forward instead.
public struct ShowNotificationResponse: Codable {
    public var clicked: Bool
    public init(clicked: Bool) { self.clicked = clicked }
}
