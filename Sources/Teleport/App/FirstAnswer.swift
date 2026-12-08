import Foundation
import os
import TeleportCore

/// Calls a system API through its completion handler and returns the first answer, ignoring any
/// later ones.
///
/// Some of Apple's completion handlers can be called twice, and Swift's generated `async`
/// wrappers (`try await stream.startCapture()`, `try await center.add(request)` and friends)
/// can't survive that: the second call resumes a continuation whose task already moved on, and
/// Teleport dies with EXC_BAD_ACCESS in `CheckedContinuation.resume` on the framework's queue.
/// Seen with ScreenCaptureKit on the host (after pairing, and when opening a portal) and with
/// UserNotifications on the viewer (showing a notification). So those calls go through here.
func firstAnswer<T>(
    _ framework: String,
    _ what: String,
    isolation _: isolated (any Actor)? = #isolation,
    _ call: (@escaping @Sendable (Result<T, Error>) -> Void) -> Void
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let answered = OSAllocatedUnfairLock(initialState: false)
        call { result in
            let first = answered.withLock { done in
                defer { done = true }
                return !done
            }
            guard first else {
                Log.warn("\(framework) answered \(what) twice; ignoring the second")
                return
            }
            continuation.resume(with: result)
        }
    }
}
