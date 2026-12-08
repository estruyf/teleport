import AppKit
import ApplicationServices
import CoreAudio
import CryptoKit
import LiveKit
import TeleportCore

/// Owns the host side: virtual display, LiveKit server, control endpoint, pairing and portals.
@MainActor
final class HostController: NSObject, ObservableObject {
    static let identity = "teleport-host"

    enum State: Equatable {
        case stopped, starting, hosting, failed(String)
    }

    struct PairingCode: Equatable {
        let code: String
        let expires: Date
    }

    struct PendingApproval: Identifiable {
        let id = UUID()
        let name: String
        let fingerprint: String
    }

    @Published private(set) var state: State = .stopped
    @Published private(set) var addresses: [String] = []
    @Published private(set) var pairingCode: PairingCode?
    @Published private(set) var pendingApproval: PendingApproval?
    @Published private(set) var trusted: [TrustedDevice] = []
    @Published private(set) var viewers: [String] = []
    @Published private(set) var openPortals: [WindowInfo] = []
    @Published private(set) var installedApps: [InstalledApp] = []
    @Published private(set) var hasScreenRecording = CGPreflightScreenCaptureAccess()
    @Published private(set) var hasAccessibility = AXIsProcessTrusted()
    /// Ending a Screen Sharing session locks this Mac again if it was locked when the session began.
    /// Nil until the first check; drives the "After a restart" setup.
    @Published private(set) var signIn: SignInSetup?
    /// livekit-server could not be found when starting.
    @Published private(set) var livekitMissing = false
    @Published var config: TeleportConfig {
        didSet {
            try? config.save()
            updateNotificationWatch()
            updateFileAndBadgeWatch()
            updateSound()
            closeUnsharedPortals()
        }
    }

    let identity: DeviceIdentity
    private var virtualDisplay: VirtualDisplay?
    private var server: LiveKitServer?
    private var control: ControlServer?
    private let room = Room()
    private let injector = InputInjector()
    private let bonjour = BonjourAdvertiser()
    private let clipboard = ClipboardSync()
    private let keepAlive = KeepAlive()
    /// The shared apps' sound, sent while a viewer is connected.
    private let appAudio = AppAudioCapture()
    private var appAudioPublished = false
    /// Plays the viewer's microphone into a virtual audio device; nil while there is none.
    /// LiveKit holds audio renderers weakly, so this reference is what keeps it alive.
    private var virtualMicrophone: VirtualMicrophone?
    private var viewerMicrophone: RemoteAudioTrack?
    private var microphoneTimer: Timer?
    /// The shared app listening to a microphone now; the viewer sends its microphone while there is one.
    @Published private(set) var microphoneListener: String?
    /// Virtual audio devices the viewer's microphone can play into; follows installs and removals.
    @Published private(set) var virtualDevices: [VirtualAudioDevice] = []
    private var soundQueue: Task<Void, Never>?
    /// Whether Teleport may read this Mac's Downloads, which sending downloads needs.
    @Published private(set) var downloadsAccess: DownloadsWatcher.Access = .unknown
    /// For viewers that want to wake this Mac; read once when hosting starts.
    private var wakeInfo: (macAddress: String?, wakesForNetwork: Bool?) = (nil, nil)
    private lazy var downloadsWatcher = DownloadsWatcher { [weak self] url, app in self?.sendDownload(url, app: app) }
    private lazy var badgeWatcher = DockBadgeWatcher { [weak self] badges in self?.sendBadges(badges) }
    private lazy var notificationWatcher = NotificationWatcher { [weak self] banner in self?.forward(banner) }
    private var portals: [CGWindowID: Portal] = [:]
    private var openingPortals: [CGWindowID: Task<Portal, Error>] = [:]
    private var activity: NSObjectProtocol?
    private var lockObservers: [NSObjectProtocol] = []
    /// Last status sent to viewers.
    private var sentStatus: HostStatus?
    private let trustStore = JSONListStore<TrustedDevice>(filename: "trust.json")
    private var approvalContinuation: CheckedContinuation<Bool, Never>?
    /// The room keeps RPC and byte-stream handlers across disconnects, and registering twice throws.
    private var handlersRegistered = false
    /// Restarting after livekit-server died; cancelled by a deliberate stop.
    private var recovery: Task<Void, Never>?
    /// Bumped by stop(), so a start() still on its way knows to undo itself instead of hosting.
    private var generation = 0
    private var startInFlight = false
    private var usedNonces: Set<String> = []
    private var failedPairAttempts = 0
    private var codeTimer: Timer?

    init(config: TeleportConfig, identity: DeviceIdentity) {
        self.config = config
        self.identity = identity
        super.init()
        trusted = trustStore.load()
        room.add(delegate: self)
        downloadsWatcher.onAccess = { [weak self] access in self?.downloadsAccess = access }
        virtualDevices = VirtualAudioDevice.all()
        watchAudioDevices()
    }

    // MARK: - Lifecycle

    func start() async {
        // A start that was stopped halfway may still be unwinding; it owns the ports until then.
        guard state == .stopped || state.isFailed, !startInFlight else { return }
        startInFlight = true
        defer { startInFlight = false }
        let generation = generation
        func stillWanted() throws {
            guard generation == self.generation else { throw HostError("stopped while starting") }
        }
        state = .starting
        livekitMissing = false
        do {
            checkPermissions()
            refreshPermissions()
            Task.detached(priority: .utility) { [weak self] in
                let mac = NetworkIdentity.macAddress()
                let wakes = NetworkIdentity.wakesForNetwork()
                await self?.applyWakeInfo(mac, wakes)
            }
            addresses = NetworkAddresses.current()
            // Opens every app bundle in /Applications; keep that off the main thread.
            installedApps = await Task.detached(priority: .userInitiated) { InstalledApps.scan() }.value
            try stillWanted()

            // Nobody sits at this Mac; keep it awake while hosting. The display too: when it
            // turns off (as soon as Screen Sharing ends on a Mac without a screen), macOS
            // locks the session and typed keys stop reaching the apps.
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .idleDisplaySleepDisabled, .userInitiated],
                reason: "Teleport is hosting windows"
            )
            watchScreenLock()

            if config.virtualDisplay.enabled, virtualDisplay == nil {
                startVirtualDisplay()
            }

            let server = LiveKitServer(config: config)
            server.onUnexpectedExit = { [weak self] in
                Task { @MainActor in self?.recoverFromServerExit() }
            }
            try await server.start()
            self.server = server
            try stillWanted()

            let control = ControlServer { [weak self] method, path, body in
                await self?.handleControl(method: method, path: path, body: body) ?? (500, Data())
            }
            try control.start(port: config.controlPort)
            self.control = control

            Self.useNoAudioDevice()
            try await room.connect(
                url: server.signalURL,
                token: AccessToken.make(config: config, identity: Self.identity)
            )
            if !handlersRegistered {
                try await registerRPCs()
                try await room.registerByteStreamHandler(for: Topic.files) { [weak self] reader, _ in
                    await self?.receiveFile(reader)
                }
                try await room.registerByteStreamHandler(for: Topic.clipboardImage) { [weak self] reader, _ in
                    await self?.receiveClipboardImage(reader)
                }
                handlersRegistered = true
            }
            try stillWanted()
            bonjour.start(name: config.deviceName, port: config.port, publicKey: identity.publicKeyHex)
            clipboard.onChange = { [weak self] content in self?.broadcastClipboard(content) }
            if config.keepAliveEnabled { keepAlive.start() }
            state = .hosting
            updateNotificationWatch()
            updateFileAndBadgeWatch()
            updateSound()
            Log.info("hosting on port \(config.port); allowed apps: \(config.allowedApps.joined(separator: ", "))")
            Self.logVideoTuning(config.videoTuning)
            // Switched to host mode without a relaunch: main.swift didn't install it.
            if config.videoTuning.encoder == .teleport, !TeleportEncoderFactory.installed {
                Log.warn("video: encoder teleport takes effect after Teleport is quit and opened again")
            }
        } catch {
            // Don't leave half of it running: a connected room or a held port makes the next Start fail too.
            await tearDown()
            // Stopped (or switched to viewer) meanwhile: stop() already set the state.
            guard generation == self.generation else { return }
            Log.error("host failed to start: \(error)")
            livekitMissing = "\(error)".contains("livekit-server not found")
            state = .failed(livekitMissing ? "The streaming server is missing." : "\(error)")
        }
    }

    func stop() async {
        generation += 1
        recovery?.cancel()
        recovery = nil
        await tearDown()
        state = .stopped
    }

    /// Undoes start(); safe on a half-started host.
    private func tearDown() async {
        cancelPairing()
        keepAlive.stop()
        notificationWatcher.stop()
        downloadsWatcher.stop()
        badgeWatcher.stop()
        stopSound()
        // Sound settles before the room goes: no app audio in flight, and no publish or mute of the
        // audio track still running while room.disconnect() stops LiveKit's audio engine.
        await appAudio.stopAndWait()
        await soundQueue?.value
        let leaving = Array(portals.values)
        portals.removeAll()
        openPortals = []
        for portal in leaving { await portal.close(room: room) }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        for observer in lockObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        lockObservers = []
        clipboard.stop()
        bonjour.stop()
        await room.disconnect()
        control?.stop()
        control = nil
        let server = self.server
        self.server = nil
        await server?.stopInBackground()
        viewers = []
        sentStatus = nil
    }

    /// Synchronous shutdown for signal handlers and app termination.
    func stopNow() {
        bonjour.stop()
        control?.stop()
        server?.stop()
    }

    /// livekit-server died on its own: start over, retrying for a few minutes. Viewers reconnect by themselves.
    private func recoverFromServerExit() {
        guard state == .hosting, recovery == nil else { return }
        Log.warn("livekit-server died; restarting the host")
        recovery = Task { [weak self] in
            guard let self else { return }
            defer { self.recovery = nil }
            await self.tearDown()
            self.state = .stopped
            for delay: UInt64 in [1, 5, 15, 30, 60, 120] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                await self.start()
                if self.state == .hosting { return }
            }
        }
    }

    // MARK: - Clipboard

    private func broadcastClipboard(_ content: ClipboardSync.Content) {
        guard config.clipboardSyncEnabled, !room.remoteParticipants.isEmpty else { return }
        ClipboardSync.send(content, over: room)
    }

    private func receiveClipboardImage(_ reader: ByteStreamReader) async {
        guard config.clipboardSyncEnabled else { return }
        await clipboard.receiveImage(reader)
    }

    private func applyClipboard(_ data: Data) {
        guard config.clipboardSyncEnabled, let message = try? JSONDecoder().decode(ClipboardMessage.self, from: data) else { return }
        clipboard.apply(message.text)
    }

    // MARK: - Notifications

    /// Watch for banners only while there is someone to send them to.
    private func updateNotificationWatch() {
        if state == .hosting, config.notificationsEnabled, !room.remoteParticipants.isEmpty {
            notificationWatcher.start()
        } else {
            notificationWatcher.stop()
        }
    }

    /// Sends a banner on to the viewers, if it comes from a shared app. Others never leave this Mac.
    private func forward(_ banner: NotificationWatcher.Banner) {
        guard config.notificationsEnabled, !room.remoteParticipants.isEmpty,
              let bundleID = Self.sharedApp(named: banner.app, in: config.allowedApps)
        else { return }
        let message = RemoteNotification(id: banner.id, bundleID: bundleID, app: banner.app, title: banner.title,
                                         subtitle: banner.subtitle, body: banner.body).trimmed()
        guard let data = try? JSONEncoder().encode(message) else { return }
        Log.info("notifications: forwarded \(banner.id) from \(bundleID)")
        Task { try? await room.localParticipant.publish(data: data, options: DataPublishOptions(topic: Topic.notifications, reliable: true)) }
    }

    /// The shared app that goes by `name` (as Notification Center or a quarantine flag names it), or has it as its bundle ID.
    nonisolated static func sharedApp(named name: String, in allowedApps: [String]) -> String? {
        allowedApps.first { $0 == name || BannerText.matches(name, any: names(of: $0)) }
    }

    /// The names an app goes by in Notification Center: its running name, its bundle's names and its file name.
    nonisolated static func names(of bundleID: String) -> [String] {
        var names = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).compactMap(\.localizedName)
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            names.append(FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: ""))
            let info = Bundle(url: url)?.localizedInfoDictionary ?? [:]
            let base = Bundle(url: url)?.infoDictionary ?? [:]
            for key in ["CFBundleDisplayName", "CFBundleName"] {
                if let name = info[key] as? String ?? base[key] as? String { names.append(name) }
            }
        }
        return names
    }

    /// A viewer clicked a notification: click the banner here, so the app opens where it points.
    /// When the banner is gone, bring the app forward instead; the viewer then opens its window.
    private func showNotification(_ request: ShowNotificationRequest) async throws -> ShowNotificationResponse {
        guard config.allowedApps.contains(request.bundleID) else { throw HostError("\(request.bundleID) is not in the allowed apps") }
        guard !ScreenLock.isLocked else { throw HostError("the host is locked. Unlock it, then try again.") }
        let clicked = await notificationWatcher.click(id: request.id, appNames: Self.names(of: request.bundleID))
        if clicked {
            Log.info("notifications: clicked \(request.id) for a viewer")
        } else {
            Log.info("notifications: \(request.id) is gone; bringing \(request.bundleID) forward instead")
            NSRunningApplication.runningApplications(withBundleIdentifier: request.bundleID).first?.activate()
        }
        // Give the app a moment to switch to the conversation, or open a window for it.
        try? await Task.sleep(nanoseconds: 400_000_000)
        return ShowNotificationResponse(clicked: clicked)
    }

    // MARK: - Downloads and badges

    /// Both run only while someone is connected to receive what they find.
    private func updateFileAndBadgeWatch() {
        let connected = state == .hosting && !room.remoteParticipants.isEmpty
        if connected, config.downloadsEnabled {
            downloadsWatcher.update(allowedApps: config.allowedApps)
            downloadsWatcher.start()
        } else {
            downloadsWatcher.stop()
        }
        if connected { badgeWatcher.start(allowedApps: config.allowedApps) } else { badgeWatcher.stop() }
    }

    /// A file a shared app saved to Downloads, on to the viewer.
    private func sendDownload(_ url: URL, app bundleID: String) {
        guard config.downloadsEnabled, !room.remoteParticipants.isEmpty else { return }
        let appName = Self.names(of: bundleID).first ?? bundleID
        let room = room
        Task {
            do {
                let options = StreamByteOptions(topic: Topic.downloads, attributes: [DownloadKeys.app: appName], name: url.lastPathComponent, compress: false)
                _ = try await room.localParticipant.sendFile(url, options: options)
                Log.info("downloads: sent \(url.lastPathComponent) from \(bundleID)")
            } catch {
                Log.warn("downloads: could not send \(url.lastPathComponent): \(error)")
            }
        }
    }

    private func sendBadges(_ badges: [String: String]) {
        guard !room.remoteParticipants.isEmpty, let data = try? JSONEncoder().encode(AppBadges(badges: badges)) else { return }
        Task { try? await room.localParticipant.publish(data: data, options: DataPublishOptions(topic: Topic.badges, reliable: true)) }
    }

    // MARK: - Sound

    /// Manual rendering mode: no microphone or speakers, audio in and out through buffers only.
    /// main.swift calls this at launch for a host; start() again, for a Mac switched to host mode.
    nonisolated static func useNoAudioDevice() {
        guard !AudioManager.shared.isManualRenderingMode else { return }
        do {
            try AudioManager.shared.setManualRenderingMode(true)
        } catch {
            Log.warn("sound: manual rendering mode failed: \(error)")
        }
    }

    /// App audio goes out as a "microphone" track fed by the mixer; voice processing would mangle music.
    private static let appAudioCapture = AudioCaptureOptions(echoCancellation: false, autoGainControl: false, noiseSuppression: false,
                                                             highpassFilter: false, typingNoiseDetection: false)
    private static let appAudioPublish = AudioPublishOptions(name: TrackName.appAudio, encoding: AudioEncoding(maxBitrate: 64000))

    /// Sound runs while a viewer is connected: the shared apps' audio out and, when there is a
    /// virtual device for it to play into, the viewer's microphone in.
    private func updateSound() {
        let connected = state == .hosting && !room.remoteParticipants.isEmpty
        let sendAudio = connected && config.audioEnabled
        if sendAudio { appAudio.start(allowedApps: config.allowedApps) } else { appAudio.stop() }
        if sendAudio != appAudioPublished {
            appAudioPublished = sendAudio
            let room = room
            enqueueSound {
                do {
                    try await AudioPublishing.setMicrophone(sendAudio, on: room.localParticipant, captureOptions: Self.appAudioCapture,
                                                            publishOptions: Self.appAudioPublish)
                    Log.info(sendAudio ? "sound: sending the shared apps' audio" : "sound: stopped sending audio")
                } catch {
                    Log.warn("sound: could not \(sendAudio ? "send" : "stop") the shared apps' audio: \(error)")
                }
            }
        }

        // Watch for a listening app while hosting, so the Sound section can show it before anyone connects;
        // play into the device only while a viewer is there to send its microphone.
        let configured = state == .hosting ? microphoneDevice : nil
        let device = connected ? configured : nil
        if device?.uid != virtualMicrophone?.device.uid {
            if let old = virtualMicrophone {
                viewerMicrophone?.remove(audioRenderer: old)
                old.stop()
            }
            virtualMicrophone = nil
            if let device {
                do {
                    let microphone = try VirtualMicrophone(device: device)
                    viewerMicrophone?.add(audioRenderer: microphone)
                    virtualMicrophone = microphone
                    Log.info("sound: the viewer's microphone plays into \(device.name)")
                } catch {
                    Log.warn("sound: can't play the viewer's microphone into \(device.name): \(error)")
                }
            }
        }
        if configured != nil { startMicrophoneWatch() } else { stopMicrophoneWatch() }
    }

    /// Picks up a virtual device that was just installed (or removed) without a restart.
    private func watchAudioDevices() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.audioDevicesChanged() }
        }
    }

    private func audioDevicesChanged() {
        let devices = VirtualAudioDevice.all()
        guard devices != virtualDevices else { return }
        virtualDevices = devices
        Log.info("sound: virtual audio devices: \(devices.isEmpty ? "none" : devices.map(\.name).joined(separator: ", "))")
        updateSound()
    }

    private func stopSound() {
        appAudio.stop()
        appAudioPublished = false
        stopMicrophoneWatch()
        if let virtualMicrophone {
            viewerMicrophone?.remove(audioRenderer: virtualMicrophone)
            virtualMicrophone.stop()
        }
        virtualMicrophone = nil
        viewerMicrophone = nil
    }

    private func enqueueSound(_ work: @escaping @MainActor () async -> Void) {
        let previous = soundQueue
        soundQueue = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// Checks once a second whether a shared app listens to a microphone, a call starting, say.
    private func startMicrophoneWatch() {
        guard microphoneTimer == nil else { return }
        microphoneTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkMicrophoneUse() }
        }
        checkMicrophoneUse()
    }

    private func stopMicrophoneWatch() {
        microphoneTimer?.invalidate()
        microphoneTimer = nil
        if microphoneListener != nil {
            microphoneListener = nil
            sendStatus()
        }
    }

    private func checkMicrophoneUse() {
        let apps = config.allowedApps
        Task.detached(priority: .utility) { [weak self] in
            let listener = MicrophoneUse.listeningApp(among: apps)
            await self?.setMicrophoneListener(listener)
        }
    }

    private func setMicrophoneListener(_ app: String?) {
        guard app != microphoneListener, microphoneTimer != nil else { return }
        microphoneListener = app
        Log.info(app.map { "sound: \($0) listens to a microphone; asking the viewer for its microphone" }
            ?? "sound: no shared app listens to a microphone any more")
        sendStatus()
    }

    private func viewerMicrophoneArrived(_ track: RemoteAudioTrack) {
        if let previous = viewerMicrophone, let virtualMicrophone { previous.remove(audioRenderer: virtualMicrophone) }
        viewerMicrophone = track
        if let virtualMicrophone { track.add(audioRenderer: virtualMicrophone) }
        Log.info("sound: the viewer's microphone is on")
    }

    private func viewerMicrophoneLeft(_ track: RemoteAudioTrack?) {
        guard let current = viewerMicrophone, track == nil || current === track else { return }
        if let virtualMicrophone { current.remove(audioRenderer: virtualMicrophone) }
        viewerMicrophone = nil
        Log.info("sound: the viewer's microphone is off")
    }

    // MARK: - Screen lock

    private func watchScreenLock() {
        guard lockObservers.isEmpty else { return }
        let center = DistributedNotificationCenter.default()
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            lockObservers.append(center.addObserver(forName: .init(name), object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendStatus() }
            })
        }
    }

    /// Tells viewers when the lock state or the microphone wish changes; `force` resends it, for a viewer that just joined.
    private func sendStatus(force: Bool = false) {
        let status = HostStatus(locked: ScreenLock.isLocked, microphoneWanted: microphoneListener != nil)
        guard force || status != sentStatus, !room.remoteParticipants.isEmpty else { return }
        if status.locked != sentStatus?.locked { Log.info(status.locked ? "screen locked; input can't reach apps" : "screen unlocked") }
        sentStatus = status
        guard let data = try? JSONEncoder().encode(status) else { return }
        Task { try? await room.localParticipant.publish(data: data, options: DataPublishOptions(topic: Topic.hostStatus, reliable: true)) }
    }

    private func checkPermissions() {
        if !CGPreflightScreenCaptureAccess() {
            Log.warn("Screen Recording permission missing; requesting it")
            CGRequestScreenCaptureAccess()
        }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            Log.warn("Accessibility permission missing; input and resizing won't work until it is granted")
        }
    }

    /// Re-checks both permissions off the main thread; the TCC lookups can take tens of ms.
    func refreshPermissions() {
        Task.detached(priority: .utility) { [weak self] in
            let screen = CGPreflightScreenCaptureAccess()
            let accessibility = AXIsProcessTrusted()
            await self?.applyPermissions(screen: screen, accessibility: accessibility)
        }
    }

    func refreshSignIn() {
        Task.detached(priority: .utility) { [weak self] in
            let setup = SignInSetup.current()
            await self?.applySignIn(setup)
        }
    }

    /// Asks for an admin password, then turns the relock on or off.
    func setScreenSharingRelock(_ on: Bool) {
        Task.detached(priority: .userInitiated) { [weak self] in
            if ScreenSharingRelock.set(on) { Log.info(on ? "Screen Sharing relocks this Mac again" : "Screen Sharing no longer relocks this Mac") }
            let setup = SignInSetup.current()
            await self?.applySignIn(setup)
        }
    }

    private func applyWakeInfo(_ mac: String?, _ wakes: Bool?) { wakeInfo = (mac, wakes) }

    private func applySignIn(_ setup: SignInSetup) {
        if signIn != setup { signIn = setup }
    }

    private func applyPermissions(screen: Bool, accessibility: Bool) {
        if hasScreenRecording != screen { hasScreenRecording = screen }
        if hasAccessibility != accessibility { hasAccessibility = accessibility }
    }

    private func startVirtualDisplay() {
        let vd = config.virtualDisplay
        guard let display = VirtualDisplay(widthPoints: vd.width, heightPoints: vd.height, hiDPI: vd.hiDPI) else {
            Log.error("could not create the virtual display")
            return
        }
        virtualDisplay = display
        // The display shows up asynchronously; pick the HiDPI mode once it's there.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { display.selectMode() }
    }

    // MARK: - Settings

    func setAllowed(_ bundleID: String, _ allowed: Bool) {
        var apps = config.allowedApps
        if allowed { if !apps.contains(bundleID) { apps.append(bundleID) } } else { apps.removeAll { $0 == bundleID } }
        config.allowedApps = apps
    }

    func isAllowed(_ bundleID: String) -> Bool { config.allowedApps.contains(bundleID) }

    func setAudio(_ on: Bool) { config.audio = on }

    /// A device UID, "" for off, or nil for a BlackHole device found by itself.
    func setMicrophoneDevice(_ uid: String?) { config.microphoneDevice = uid }

    /// The device the viewer's microphone plays into, by the current setting.
    var microphoneDevice: VirtualAudioDevice? { VirtualAudioDevice.resolve(config.microphoneDevice, in: virtualDevices) }

    func setKeepAlive(_ on: Bool) {
        config.keepAlive = on
        if on, state == .hosting { keepAlive.start() } else if !on { keepAlive.stop() }
    }

    /// Opens every app bundle on disk; off the main thread.
    func rescanApps() {
        Task {
            let apps = await Task.detached(priority: .userInitiated) { InstalledApps.scan() }.value
            installedApps = apps
        }
    }

    // MARK: - Pairing

    func startPairing() {
        let code = PairingCrypto.pairingCode()
        pairingCode = PairingCode(code: code, expires: Date().addingTimeInterval(120))
        failedPairAttempts = 0
        codeTimer?.invalidate()
        codeTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelPairing() }
        }
        Log.info("pairing code issued")
    }

    func cancelPairing() {
        pairingCode = nil
        codeTimer?.invalidate()
        codeTimer = nil
        if pendingApproval != nil { resolveApproval(false) }
    }

    func approvePairing() { resolveApproval(true) }
    func denyPairing() { resolveApproval(false) }

    private func resolveApproval(_ allowed: Bool) {
        approvalContinuation?.resume(returning: allowed)
        approvalContinuation = nil
        pendingApproval = nil
    }

    func revoke(_ device: TrustedDevice) {
        trusted.removeAll { $0.publicKey == device.publicKey }
        try? trustStore.save(trusted)
        // Drop its live connection on the server; asking the viewer to leave would rely on it obeying.
        // Its reconnect then fails at the token endpoint, which no longer knows it.
        let identity = Self.viewerIdentity(device.publicKey)
        guard let server, room.remoteParticipants.values.contains(where: { $0.identity?.stringValue == identity }) else { return }
        Task { await server.removeParticipant(identity) }
    }

    /// The settings stats.log lines were made with, and any `video` keys that didn't parse.
    static func logVideoTuning(_ tuning: VideoTuning) {
        Log.info("video: \(tuning)")
        for problem in tuning.problems { Log.warn(problem) }
    }

    static func viewerIdentity(_ publicKey: String) -> String { "viewer-\(publicKey.prefix(8))" }

    /// A room participant that is a paired viewer now. Tokens outlive a revoke, so this is checked
    /// on joining, on input, and on every RPC.
    func isTrusted(_ identity: String?) -> Bool {
        guard let identity else { return false }
        return trusted.contains { Self.viewerIdentity($0.publicKey) == identity }
    }

    private func handleControl(method: String, path: String, body: Data) async -> (Int, Data) {
        func json(_ value: some Encodable, _ status: Int = 200) -> (Int, Data) {
            (status, (try? JSONEncoder().encode(value)) ?? Data())
        }
        switch (method, path) {
        case ("GET", ControlPath.info):
            return json(HostInfo(name: config.deviceName, publicKey: identity.publicKeyHex, version: TeleportVersion.string, port: config.port,
                                 timeMs: TestPattern.nowMs(), macAddress: wakeInfo.macAddress, wakesForNetwork: wakeInfo.wakesForNetwork))

        case ("POST", ControlPath.pair):
            guard let request = try? JSONDecoder().decode(PairRequest.self, from: body) else { return json(ControlError("bad request"), 400) }
            guard let pairing = pairingCode, pairing.expires > Date() else { return json(ControlError("pairing is not open"), 410) }
            guard pendingApproval == nil else { return json(ControlError("another pairing is waiting"), 429) }
            guard let key = try? PairingCrypto.key(identity, theirPublicHex: request.viewerKey, salt: pairing.code, info: PairingCrypto.pairInfo),
                  let payload = try? PairingCrypto.open(PairPayload.self, request.box, with: key),
                  payload.viewerKey == request.viewerKey
            else {
                failedPairAttempts += 1
                if failedPairAttempts >= 5 { cancelPairing() }
                return json(ControlError("wrong code"), 403)
            }
            let fingerprint = PairingCrypto.fingerprint(request.viewerKey, identity.publicKeyHex, key: key)
            let pending = PendingApproval(name: payload.viewerName, fingerprint: fingerprint)
            pendingApproval = pending
            NSApp.requestUserAttention(.criticalRequest)
            let allowed = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                approvalContinuation = continuation
                // Only this request's timeout: a later one may be waiting by then.
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                    guard let self, self.pendingApproval?.id == pending.id else { return }
                    self.resolveApproval(false)
                }
            }
            guard allowed else { return json(ControlError("denied"), 403) }
            trusted.removeAll { $0.publicKey == request.viewerKey }
            trusted.append(TrustedDevice(name: payload.viewerName, publicKey: request.viewerKey))
            try? trustStore.save(trusted)
            cancelPairing()
            Log.info("paired with \(payload.viewerName)")
            guard let box = try? PairingCrypto.seal(PairResult(hostName: config.deviceName), with: key) else { return json(ControlError("seal failed"), 500) }
            return json(PairResponse(box: box))

        case ("POST", ControlPath.token):
            guard let request = try? JSONDecoder().decode(TokenRequest.self, from: body) else { return json(ControlError("bad request"), 400) }
            guard let index = trusted.firstIndex(where: { $0.publicKey == request.viewerKey }) else { return json(ControlError("not paired"), 401) }
            guard let key = try? PairingCrypto.key(identity, theirPublicHex: request.viewerKey, salt: "", info: PairingCrypto.sessionInfo),
                  let payload = try? PairingCrypto.open(TokenPayload.self, request.box, with: key)
            else { return json(ControlError("bad token request"), 401) }
            guard abs(Int(Date().timeIntervalSince1970) - payload.timestamp) < 60, !usedNonces.contains(payload.nonce) else {
                return json(ControlError("replay"), 409)
            }
            usedNonces.insert(payload.nonce)
            if usedNonces.count > 1000 { usedNonces.removeAll() }
            trusted[index].lastSeen = Date()
            try? trustStore.save(trusted)
            let viewerIdentity = Self.viewerIdentity(request.viewerKey)
            let token = AccessToken.make(config: config, identity: viewerIdentity, ttl: 3600)
            let result = TokenResult(token: token, url: "", room: config.room, hostIdentity: Self.identity)
            guard let box = try? PairingCrypto.seal(result, with: key) else { return json(ControlError("seal failed"), 500) }
            return json(TokenResponse(box: box))

        default:
            return json(ControlError("not found"), 404)
        }
    }

    // MARK: - RPC

    private func registerRPCs() async throws {
        try await room.registerRpcMethod(RPCMethod.list) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                return try await WindowCatalog.list(allowedApps: self.config.allowedApps).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.open) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try OpenRequest.fromJSON(data.payload)
                return try await self.open(request).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.close) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try CloseRequest.fromJSON(data.payload)
                await self.close(request.windowID)
                return "{}"
            }
        }
        try await room.registerRpcMethod(RPCMethod.resize) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try ResizeRequest.fromJSON(data.payload)
                await self.resize(request)
                return "{}"
            }
        }
        try await room.registerRpcMethod(RPCMethod.apps) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                return try await AppCatalog.list(allowedApps: self.config.allowedApps).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.launch) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try LaunchRequest.fromJSON(data.payload)
                return try await AppCatalog.launch(request, allowedApps: self.config.allowedApps, injector: self.injector).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.quit) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try QuitRequest.fromJSON(data.payload)
                return try await AppCatalog.quit(request, allowedApps: self.config.allowedApps).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.showNotification) { [weak self] data in
            await RPCReply.wrap {
                guard let self else { throw HostError("host is shutting down") }
                guard await self.isTrusted(data.callerIdentity.stringValue) else { throw HostError("not a paired viewer") }
                let request = try ShowNotificationRequest.fromJSON(data.payload)
                return try await self.showNotification(request).jsonString()
            }
        }
        try await room.registerRpcMethod(RPCMethod.icon) { data in
            await RPCReply.wrap {
                let request = try IconRequest.fromJSON(data.payload)
                return try await AppCatalog.icon(request).jsonString()
            }
        }
    }

    private func open(_ request: OpenRequest) async throws -> OpenResponse {
        // Two viewers, or a double click, can ask for the same window at once; one portal serves both.
        let portal: Portal
        if let existing = portals[request.windowID] {
            portal = existing
        } else if let opening = openingPortals[request.windowID] {
            portal = try await opening.value
        } else {
            let started = generation
            let task = Task { try await self.openPortal(request.windowID) }
            openingPortals[request.windowID] = task
            defer { openingPortals[request.windowID] = nil }
            portal = try await task.value
            // Opening takes up to a few seconds. If the viewer left or hosting stopped meanwhile, the
            // cleanup already ran without this portal: close it rather than stream to nobody.
            guard started == generation, state == .hosting, !room.remoteParticipants.isEmpty else {
                await portal.close(room: room)
                throw HostError("the viewer left while the window was opening")
            }
            portal.onGone = { [weak self] portal in
                Task { await self?.close(portal.windowID) }
            }
            portals[portal.windowID] = portal
            openPortals = portals.values.map(\.info)
        }
        let maxSize = portal.maxSize
        return OpenResponse(trackName: TrackName.forWindow(portal.windowID), window: portal.info, scale: portal.scale,
                            maxWidth: maxSize.width, maxHeight: maxSize.height)
    }

    private func openPortal(_ windowID: CGWindowID) async throws -> Portal {
        var (window, display) = try await WindowCatalog.find(windowID)
        if let bundleID = window.owningApplication?.bundleIdentifier, !config.allowedApps.contains(bundleID) {
            throw HostError("\(bundleID) is not in the allowed apps")
        }

        // Keep shared windows on the Stage so they render at Retina density.
        if let stage = virtualDisplay, display.displayID != stage.displayID,
           let pid = window.owningApplication?.processID
        {
            let stageBounds = CGDisplayBounds(stage.displayID)
            AXWindow.setPosition(pid: pid, windowID: window.windowID, origin: CGPoint(x: stageBounds.minX + 40, y: stageBounds.minY + 40))
            try await Task.sleep(nanoseconds: 300_000_000)
            (window, display) = try await WindowCatalog.find(windowID)
        }
        return try await Portal.open(window: window, display: display, room: room, tuning: config.videoTuning)
    }

    /// An app taken off the allowed list stops being shared right away: its open portals close,
    /// which also ends input to its windows, since input only goes to windows with a portal.
    private func closeUnsharedPortals() {
        let unshared = portals.values.filter { !config.allowedApps.contains($0.info.bundleID) }.map(\.windowID)
        guard !unshared.isEmpty else { return }
        Task { for id in unshared { await close(id) } }
    }

    private func close(_ windowID: CGWindowID) async {
        guard let portal = portals.removeValue(forKey: windowID) else { return }
        await portal.close(room: room)
        openPortals = portals.values.map(\.info)
    }

    private func resize(_ request: ResizeRequest) {
        portals[request.windowID]?.resize(to: CGSize(width: request.width, height: request.height))
    }

    private func handleInput(_ data: Data) {
        guard let event = try? JSONDecoder().decode(InputEvent.self, from: data),
              let portal = portals[event.windowID]
        else { return }
        // In case a lock notification was missed: a key or click is when it matters.
        if event.kind == .keyDown || event.kind == .mouseDown { sendStatus() }
        injector.handle(event, portal: portal)
    }

    /// A file dropped on a portal: save it, then drag it into the window.
    private func receiveFile(_ reader: ByteStreamReader) async {
        let info = reader.info
        let name = FileNames.safe(info.name)
        let folder = FileNames.downloads.appendingPathComponent("Teleport", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = FileNames.freeURL(in: folder, for: name)
            try await reader.readAll().write(to: target, options: .atomic)
            Log.info("received \(target.lastPathComponent) (\(info.totalLength ?? 0) bytes)")
            guard let idText = info.attributes[FileDropKeys.windowID], let windowID = UInt32(idText),
                  let portal = portals[windowID],
                  let x = Double(info.attributes[FileDropKeys.x] ?? ""), let y = Double(info.attributes[FileDropKeys.y] ?? "")
            else { return }
            let shown = portal.capturedRect
            let point = CGPoint(x: shown.minX + x * shown.width, y: shown.minY + y * shown.height)
            portal.focus()
            try await Task.sleep(nanoseconds: 150_000_000)
            FileDrop.perform(file: target, at: point)
        } catch {
            Log.warn("file receive failed: \(error)")
        }
    }

    private func viewerLeft() async {
        viewers = room.remoteParticipants.values.compactMap { $0.identity?.stringValue }
        // Stop capturing once the last viewer is gone.
        guard room.remoteParticipants.isEmpty else { return }
        clipboard.stop()
        updateNotificationWatch()
        updateFileAndBadgeWatch()
        updateSound()
        // Off the list at once, then closed: a viewer that rejoins meanwhile must not be handed a
        // portal that is about to close, so it opens a fresh one.
        let leaving = Array(portals.values)
        portals.removeAll()
        openPortals = []
        for portal in leaving { await portal.close(room: room) }
    }

    private func viewerJoined() {
        viewers = room.remoteParticipants.values.compactMap { $0.identity?.stringValue }
        if config.clipboardSyncEnabled { clipboard.start() }
        updateNotificationWatch()
        updateFileAndBadgeWatch()
        updateSound()
        sendStatus(force: true)
        badgeWatcher.current { [weak self] badges in if !badges.isEmpty { self?.sendBadges(badges) } }
    }
}

extension HostController.State {
    var isFailed: Bool { if case .failed = self { true } else { false } }
}

extension HostController: RoomDelegate {
    nonisolated func room(_: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType _: EncryptionType) {
        let identity = participant?.identity?.stringValue
        switch topic {
        case Topic.input: Task { @MainActor in if self.isTrusted(identity) { self.handleInput(data) } }
        case Topic.clipboard: Task { @MainActor in if self.isTrusted(identity) { self.applyClipboard(data) } }
        default: break
        }
    }

    nonisolated func room(_: Room, participant _: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        guard publication.name == TrackName.microphone, let track = publication.track as? RemoteAudioTrack else { return }
        Task { @MainActor in self.viewerMicrophoneArrived(track) }
    }

    nonisolated func room(_: Room, participant _: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        // The track can be gone from the publication by now.
        guard publication.name == TrackName.microphone else { return }
        let track = publication.track as? RemoteAudioTrack
        Task { @MainActor in self.viewerMicrophoneLeft(track) }
    }

    nonisolated func room(_: Room, participantDidConnect participant: RemoteParticipant) {
        let identity = participant.identity?.stringValue ?? "?"
        Task { @MainActor in
            // A revoked viewer's token is valid for up to an hour; the trust list decides, not the token.
            guard self.isTrusted(identity) else {
                Log.warn("removing \(identity): not a paired viewer (revoked?)")
                if let server = self.server { await server.removeParticipant(identity) }
                return
            }
            Log.info("viewer joined: \(identity)")
            self.viewerJoined()
        }
    }

    nonisolated func room(_: Room, participantDidDisconnect participant: RemoteParticipant) {
        Log.info("viewer left: \(participant.identity?.stringValue ?? "?")")
        Task { @MainActor in await self.viewerLeft() }
    }

    nonisolated func room(_: Room, didDisconnectWithError error: LiveKitError?) {
        Log.error("host disconnected from its own server: \(String(describing: error))")
    }
}
