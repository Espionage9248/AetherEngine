import Foundation
import Testing
import AVFoundation
@testable import AetherEngine

/// Upstream issue 134: shared hop that runs batched synchronous
/// AVFoundation property reads on a caller-owned serial queue instead
/// of the main actor.
@MainActor
struct AVFoundationOffMainTests {

    @Test("body runs off the main thread on the caller's queue and the value round-trips")
    func bodyRunsOffMain() async {
        let queue = DispatchQueue(label: "test.avfread")
        let key = DispatchSpecificKey<Bool>()
        queue.setSpecific(key: key, value: true)
        let player = AVPlayer()
        // `read` is nonisolated, so a body run inline would also be off
        // the main thread; the queue-specific value pins the queue itself.
        let (wasOffMain, wasOnQueue) = await AVFoundationOffMain.read(player, on: queue) { player -> (Bool, Bool) in
            _ = player.rate
            return (!Thread.isMainThread, DispatchQueue.getSpecific(key: key) == true)
        }
        #expect(wasOffMain)
        #expect(wasOnQueue)
    }

    @Test("a blocked body must not block the main actor")
    func blockedBodyKeepsMainActorResponsive() async throws {
        let queue = DispatchQueue(label: "test.avfread.stall")
        let entered = EnteredFlag()
        let release = DispatchSemaphore(value: 0)
        let player = AVPlayer()
        // Released in time only if the main actor keeps running below;
        // the backstop only bounds a failure.
        async let result = AVFoundationOffMain.read(player, on: queue) { _ -> Bool in
            entered.set()
            return release.wait(timeout: .now() + 90) == .success
        }
        // Main-actor work that must proceed while the body is blocked.
        let bodyStarted = try await waitUntil { entered.isSet }
        #expect(bodyStarted)
        release.signal()
        #expect(await result)
    }
}
