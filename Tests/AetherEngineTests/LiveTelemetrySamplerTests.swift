import Foundation
import Testing
import AVFoundation
@testable import AetherEngine

/// Upstream issue 134: on the native path every 1 Hz tick used to make
/// synchronous AVFoundation reads (each a sync XPC round-trip to
/// mediaserverd) on the main actor. A momentarily busy media server
/// turned the tick into a fully blocked main thread and, past the
/// watchdog threshold, a process kill. The reads now run as one batch
/// on a dedicated background queue; these tests pin the off-main
/// behavior via an injected read in place of the AVFoundation batch.
@MainActor
struct LiveTelemetrySamplerTests {

    private func makeNativeEngine() throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.playbackBackend = .native
        let item = AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent-134.mp4"))
        engine.currentAVPlayer = AVPlayer(playerItem: item)
        return engine
    }

    @Test("a stalled AVFoundation read must not block the main actor")
    func stalledReadKeepsMainActorResponsive() async throws {
        let engine = try makeNativeEngine()
        let entered = EnteredFlag()
        let release = DispatchSemaphore(value: 0)
        // If the read ran on the main actor (the upstream issue 134
        // regression), the main actor could not observe `entered` or
        // send the release signal while the read blocks; the read would
        // exhaust its backstop and publish the 99 sentinel instead of
        // 12. The backstop only bounds that failure: a main-actor block
        // never signals at any size.
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            entered.set()
            let releasedInTime = release.wait(timeout: .now() + 90) == .success
            return NativeAVFReadings(forwardBufferSeconds: releasedInTime ? 12.0 : 99.0)
        })
        sampler.start()
        // Releases a next-tick read that may be in flight at exit, so it
        // cannot park a read-queue thread.
        defer { sampler.stop(); release.signal() }
        // Main-actor work that must proceed while the read is stalled.
        let readStarted = try await waitUntil { entered.isSet }
        #expect(readStarted)
        release.signal()
        let published = try await waitUntil { engine.diagnostics.liveTelemetry != nil }
        #expect(published)
        #expect(engine.diagnostics.liveTelemetry?.forwardBufferSeconds == 12.0)
    }

    @Test("injected readings populate the published snapshot")
    func readingsPopulateSnapshot() async throws {
        let engine = try makeNativeEngine()
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            NativeAVFReadings(
                droppedFrameCount: 7,
                networkThroughputMbps: 42.0,
                networkTransferredBytes: 1_234_567,
                forwardBufferSeconds: 12.0
            )
        })
        sampler.start()
        defer { sampler.stop() }
        let published = try await waitUntil { engine.diagnostics.liveTelemetry != nil }
        #expect(published)
        let snapshot = engine.diagnostics.liveTelemetry
        #expect(snapshot?.droppedFrameCount == 7)
        #expect(snapshot?.networkThroughputMbps == 42.0)
        #expect(snapshot?.networkTransferredBytes == 1_234_567)
        #expect(snapshot?.forwardBufferSeconds == 12.0)
    }

    @Test("a player swap during a stalled read drops the in-flight snapshot")
    func playerSwapDuringStalledReadDropsSnapshot() async throws {
        let engine = try makeNativeEngine()
        let entered = EnteredFlag()
        let enteredAgain = EnteredFlag()
        let release = DispatchSemaphore(value: 0)
        // Reads run one at a time on the sampler's serial queue, so the
        // first/second split below cannot race. Both reads stay in flight
        // until signalled; the backstop only bounds a failure.
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            if entered.isSet { enteredAgain.set() } else { entered.set() }
            let releasedInTime = release.wait(timeout: .now() + 90) == .success
            return NativeAVFReadings(forwardBufferSeconds: releasedInTime ? 12.0 : 99.0)
        })
        sampler.start()
        defer { sampler.stop(); release.signal() }
        let readStarted = try await waitUntil { entered.isSet }
        try #require(readStarted)
        // Reload seam: the engine swaps in a new player while the old
        // item's read is in flight.
        engine.currentAVPlayer = AVPlayer(playerItem: AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent-134b.mp4")))
        release.signal()
        // The next tick's read starts only after the swapped tick has
        // returned, and that next tick cannot publish while its own read
        // is blocked. No fixed wait is needed.
        let nextReadStarted = try await waitUntil { enteredAgain.isSet }
        try #require(nextReadStarted)
        #expect(engine.diagnostics.liveTelemetry == nil)
    }

    @Test("an item swap on the same player during a stalled read drops the in-flight snapshot")
    func itemSwapDuringStalledReadDropsSnapshot() async throws {
        let engine = try makeNativeEngine()
        let entered = EnteredFlag()
        let enteredAgain = EnteredFlag()
        let release = DispatchSemaphore(value: 0)
        // Same pattern as the player-swap test: serial reads, both held
        // until signalled, backstop only bounds a failure.
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            if entered.isSet { enteredAgain.set() } else { entered.set() }
            let releasedInTime = release.wait(timeout: .now() + 90) == .success
            return NativeAVFReadings(forwardBufferSeconds: releasedInTime ? 12.0 : 99.0)
        })
        sampler.start()
        defer { sampler.stop(); release.signal() }
        let readStarted = try await waitUntil { entered.isSet }
        try #require(readStarted)
        // Host-reuse seam: the same player gets a new item while the old
        // item's read is in flight.
        engine.currentAVPlayer?.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent-134c.mp4")))
        release.signal()
        let nextReadStarted = try await waitUntil { enteredAgain.isSet }
        try #require(nextReadStarted)
        #expect(engine.diagnostics.liveTelemetry == nil)
    }

    @Test("stop() during a stalled read drops the in-flight snapshot")
    func stopDuringStalledReadDropsSnapshot() async throws {
        let engine = try makeNativeEngine()
        let entered = EnteredFlag()
        let release = DispatchSemaphore(value: 0)
        // The read stays in flight until stop() and the signal below.
        // The backstop only bounds a failure; if it ever expires, the
        // 99 sentinel names that as the cause.
        let sampler = LiveTelemetrySampler(engine: engine, nativeRead: { _, _ in
            entered.set()
            let releasedInTime = release.wait(timeout: .now() + 90) == .success
            return NativeAVFReadings(forwardBufferSeconds: releasedInTime ? 12.0 : 99.0)
        })
        sampler.start()
        defer { sampler.stop(); release.signal() }
        let inFlight = try #require(sampler.task)
        let readStarted = try await waitUntil { entered.isSet }
        try #require(readStarted)
        sampler.stop()
        release.signal()
        // The loop exits right after the cancelled tick returns, so
        // awaiting the task proves the tick resumed and finished; no
        // fixed wait is needed to give it a chance to publish.
        await inFlight.value
        #expect(engine.diagnostics.liveTelemetry == nil)
    }

    @Test("default AVFoundation batch read completes off-main against an idle player")
    func defaultReadPublishesNilFieldsForIdlePlayer() async throws {
        let engine = try makeNativeEngine()
        let sampler = LiveTelemetrySampler(engine: engine)
        sampler.start()
        defer { sampler.stop() }
        let published = try await waitUntil { engine.diagnostics.liveTelemetry != nil }
        #expect(published)
        // Idle player: no access log, no loaded ranges.
        #expect(engine.diagnostics.liveTelemetry?.droppedFrameCount == nil)
        #expect(engine.diagnostics.liveTelemetry?.forwardBufferSeconds == nil)
    }
}

/// Polls `condition` on the main actor (also used by
/// AVFoundationOffMainTests). The timeout is a backstop for a genuine
/// failure, not a measurement: upstream widened it from 5 s to 90 s
/// after parallel CPU-heavy suites starved the main actor past tighter
/// bounds on CI.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(90),
    _ condition: @MainActor () -> Bool
) async throws -> Bool {
    let clock = ContinuousClock()
    let start = clock.now
    while !condition() {
        if clock.now - start > timeout { return false }
        try await Task.sleep(for: .milliseconds(20))
    }
    return true
}

/// Lock-guarded bool a read running on a background queue can set and
/// a main-actor test can poll (also used by AVFoundationOffMainTests).
/// `@unchecked` is sound because every access to `value` holds `lock`;
/// `Mutex` needs macOS 15 / tvOS 18 and the package targets macOS 14 /
/// tvOS 16.
final class EnteredFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}
