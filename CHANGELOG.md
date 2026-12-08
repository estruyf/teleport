# Changelog

All notable changes to Teleport. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and versions follow [Semantic Versioning](https://semver.org/). Each release's section here is also its GitHub release text and the notes in the app's update prompt.

## [Unreleased]

## [0.3.2] - 2026-12-08

Fixes 0.3.1's crash when sound starts or stops, and makes typing, clicking and reconnecting more reliable.

### Fixed

- **Crash when sound started or stopped, again.** 0.3.1's fix still went through the same crashing code path, so the host and the viewer's microphone could still crash when a viewer connected or left. It now doesn't, and a build check keeps it that way.
- **Crash when the host quit.** The host could crash on its way out, such as when quitting to install an update, if the shared apps' sound was playing. Their sound now stops before the connection closes.
- **Clicks landed off target** in a window partly off the host's display. Clicks and dropped files now map onto the part of the window you see.
- **Typing went to the wrong window.** After ⌘N or clicking a notification, another window of the same app was in front on the host, and keys typed into the first window's portal went there. The host now checks which window has focus before each key or click.
- **A removed Mac could come back.** A viewer removed from the host's paired list could rejoin for up to an hour with the access it already had. The host now turns away any viewer that isn't paired, and ignores its input and requests.
- **Cancelling a connection didn't cancel it.** A connection you cancelled, or left for another Mac, could still finish later and take over. It could connect after all, or mark the Mac you moved to as failed, so its windows stopped taking input.
- **Windows kept streaming with no one watching.** A window still opening when the viewer left, or when hosting stopped, kept capturing on the host.
- **Blank windows after a quick reconnect.** Reconnecting right after a drop could bring back windows that were closing on the host.
- **Turning clipboard sharing on** while connected now works both ways right away, instead of only after reconnecting.

## [0.3.1] - 2026-12-08

Crash fixes for sound and notifications, and closed windows stay closed.

### Fixed

- **Crash when sound started or stopped.** The host could quit when a viewer connected or left and the shared apps' sound turned on or off. The viewer's microphone used the same code and is fixed too.
- **Crash when a notification arrived.** The viewer could quit while showing a notification from a shared app. Launching an app on the host is hardened the same way.
- **Maximizing a portal.** A maximized portal grew to fill your screen, then shrank back, because the host window can't get bigger than the host's display. Portals now stop at the size the host can show. This needs both Macs on this version.
- **Closed windows came back.** Closing the last window of an app with unread items, such as one that just sent a notification, opened it again a moment later. Its Dock icon took the focus macOS handed it and asked for the app.
- **Unread counts opened windows by themselves.** An app with unread items got its Dock tile, and that tile pulled Teleport forward and opened one of the app's windows. It now just sits in the Dock with its count until you click it.
- **Copying the same thing twice.** Copying some text, then a picture, then that text again didn't send the text the second time.
- **Removing an app from the shared list** now closes its open windows on the viewer, instead of leaving them working.
- **The menu bar kept saying "reconnecting"** after you connected to another Mac while a reconnect was going on.
- **A Dock tile could stay behind** after quickly closing and reopening an app's last window.
- **A malformed request could crash the host.** The host now ignores it.
- **App names in narrow cards.** With a running app's buttons beside it, a name like Microsoft Edge broke into one letter per line. The buttons now move under the name when there isn't room.

## [0.3.0] - 2026-11-27

Screenshots, downloads and unread counts come along, and the menu bar tells you how the host is doing.

### Added

- **Images on the clipboard.** Copy a screenshot on one Mac and paste it into a chat on the other, both ways, up to 25 MB.
- **Downloads come to you.** A file a shared app saves to the host's Downloads, such as a Teams attachment, lands in your Downloads with a notification. Other apps' downloads stay on the host.
- **Unread counts.** A shared app's Dock badge shows on its Dock icon on your Mac and in the menu bar's app list, even before you open one of its windows.
- **Host health in the menu bar.** The icon turns orange while the host is locked and red while the connection is lost. While you're not connected, the menu shows each paired Mac as online or offline, and can wake one that sleeps on the same network.

### Known limitations

- The host asks once for access to its Downloads folder, and doesn't send downloads until someone answers. On a Mac without a screen, answer it through Screen Sharing; the host's checklist says when it's waiting.
- Wake only reaches a host on the same local network, with *Wake for network access* on. Over Tailscale it can't wake a sleeping Mac.
- These were tested with both Macs' roles on one Mac, not yet across two.

## [0.2.0] - 2026-11-27

Hear the shared apps, talk in their calls, and get their notifications.

### Added

- **Sound.** Hear the shared apps on the viewer: Teams ringing, a video, the other side of a call. The host plays nothing itself and needs no microphone or speakers. On by default; turn it off in the host window's new Sound section or the viewer's Settings › Sound.
- **Microphone for calls (optional).** Turn it on on the viewer, and set up a virtual audio device such as BlackHole on the host: its new Sound section checks the setup and can run the install in Terminal. The viewer then sends its microphone, with echo cancellation, only while a shared app on the host is listening to one.
- **Notifications from shared apps.** Banners that the host's shared apps show appear on the viewer, with the app's icon. Click one to open that app where the notification points. Other apps' notifications stay on the host. On by default; turn it off on either Mac under Settings › Between Macs.

### Known limitations

- Sound and notifications were tested with both Macs' roles on one Mac, not yet with Teams across two Macs. The host log (`npm run logs`) shows `sound:` and `notifications:` lines if something doesn't come through.
- Sound is mono.
- No banner is forwarded while the app that sends it is frontmost on the host; macOS hands it to the app instead.

## [0.1.0] - 2026-11-26

The first release: use the apps on another Mac as if they were right here.

### Added

- **Portals.** Open a single window of an app on another Mac as a native window on yours, with its own Dock icon. Keyboard, mouse, scroll and resize go straight through.
- **One app, two modes.** A Mac is either the host (shares its apps) or the viewer (uses them); the first launch asks which.
- **Pairing with a code.** The host shows a one-time 6-digit code and both Macs show the same fingerprint before you allow it. No accounts and no cloud relay.
- **Discovery by name.** Hosts on the same network (Bonjour) or Tailscale tailnet show up by name.
- **Shared apps only.** Viewers see and open windows of the apps the host shares, nothing else.
- **Remote control of apps.** Launch apps, open new windows, and quit or force quit apps on the host, from the viewer's window or its menu bar item.
- **Clipboard and files.** Copied text syncs both ways; drop a file on a portal to send it to the host (experimental).
- **Headless hosts.** A virtual Retina display lets a Mac without a monitor render sharp windows.
- **Keeps running.** The viewer reconnects after a network drop and reopens its portals, the host restarts its streaming server if it dies, and a login item brings the host back after a reboot. Optional: keep the host from locking itself while hosting, and stay unlocked after a Screen Sharing sign-in.
- **Locked-host warning.** Viewers are told when the host is locked and typing won't work.
- **Host overview.** The host window shows status, pairing, who is connected and a readiness checklist on one screen, with Apps, Paired Macs and Keep it running in a sidebar.
- **Viewer sidebar.** Your paired Macs and Macs found nearby in a sidebar; windows already open in a portal are checked.
- **Automatic updates.** Signed updates through Sparkle. A viewer asks before installing; a host installs an update on its own while no Mac is connected, then goes back to hosting.
- **Homebrew.** `brew install --cask estruyf/tap/teleport`.

### Known limitations

- Apple Silicon only.
- The signalling connection isn't encrypted on a plain LAN yet; over Tailscale the whole path is. See [security](https://github.com/estruyf/teleport/blob/main/docs/security.md).
- No audio from remote apps yet.

[Unreleased]: https://github.com/estruyf/teleport/compare/v0.3.2...HEAD
[0.3.2]: https://github.com/estruyf/teleport/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/estruyf/teleport/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/estruyf/teleport/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/estruyf/teleport/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/estruyf/teleport/releases/tag/v0.1.0
