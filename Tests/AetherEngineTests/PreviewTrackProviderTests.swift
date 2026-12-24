// Tests/AetherEngineTests/PreviewTrackProviderTests.swift
import Testing
import Foundation
import Libavcodec
import Libavutil
@testable import AetherEngine

/// Minimal fMP4 box walker for fragment assertions. Big-endian reads.
private struct BoxReader {
    let data: Data
    func be32(_ o: Int) -> Int { Int(data[o]) << 24 | Int(data[o+1]) << 16 | Int(data[o+2]) << 8 | Int(data[o+3]) }
    func be64(_ o: Int) -> Int64 {
        (0..<8).reduce(Int64(0)) { ($0 << 8) | Int64(data[o + $1]) }
    }
    func type(_ o: Int) -> String { String(bytes: data[o+4..<o+8], encoding: .ascii) ?? "" }
    /// Offset of the first box named `name` inside [start, end), or nil.
    func find(_ name: String, in range: Range<Int>) -> Int? {
        var o = range.lowerBound
        while o + 8 <= range.upperBound {
            let size = be32(o)
            if type(o) == name { return o }
            if size < 8 { return nil }
            o += size
        }
        return nil
    }
}

private func fragmentFacts(_ url: URL) throws -> (tfdt: Int64, sampleCount: Int, lastSampleDurationNonZero: Bool) {
    let data = try Data(contentsOf: url)
    let r = BoxReader(data: data)
    guard let moof = r.find("moof", in: 0..<data.count) else { throw TestError.noMoof }
    let moofEnd = moof + r.be32(moof)
    guard let traf = r.find("traf", in: (moof + 8)..<moofEnd) else { throw TestError.noTraf }
    let trafEnd = traf + r.be32(traf)
    guard let tfdt = r.find("tfdt", in: (traf + 8)..<trafEnd) else { throw TestError.noTfdt }
    let version = Int(data[tfdt + 8])
    let base: Int64 = version == 1 ? r.be64(tfdt + 12) : Int64(r.be32(tfdt + 12))
    guard let trun = r.find("trun", in: (traf + 8)..<trafEnd) else { throw TestError.noTrun }
    let flags = r.be32(trun + 8) & 0x00FFFFFF
    let sampleCount = r.be32(trun + 12)
    // First-sample fields start after count (+ optional data_offset / first_sample_flags).
    var fieldOffset = trun + 16
    if flags & 0x000001 != 0 { fieldOffset += 4 }   // data-offset present
    if flags & 0x000004 != 0 { fieldOffset += 4 }   // first-sample-flags present
    var lastDurationNonZero = false
    if flags & 0x000100 != 0 {                      // per-sample duration present in trun
        lastDurationNonZero = r.be32(fieldOffset) > 0   // single sample → first == last
    } else if let tfhd = r.find("tfhd", in: (traf + 8)..<trafEnd) {
        // This mp4 muxer hoists a fragment's uniform sample duration into the
        // tfhd default_sample_duration (flag 0x8) rather than emitting it
        // per-sample in the trun, so read it there. Optional tfhd fields, in
        // order: base_data_offset (0x1, 8B), sample_description_index (0x2, 4B),
        // then default_sample_duration (0x8, 4B).
        let tfhdFlags = r.be32(tfhd + 8) & 0x00FFFFFF
        var o = tfhd + 16                            // after size/type/verflags/track_ID
        if tfhdFlags & 0x000001 != 0 { o += 8 }
        if tfhdFlags & 0x000002 != 0 { o += 4 }
        if tfhdFlags & 0x000008 != 0 { lastDurationNonZero = r.be32(o) > 0 }
    }
    return (base, sampleCount, lastDurationNonZero)
}
private enum TestError: Error { case noMoof, noTraf, noTfdt, noTrun, noMfhd }

/// The bytes of a fragment without its sequence number (mfhd), the only field that may depend on the
/// order of the sweep.
private func bytesWithoutSequenceNumber(_ url: URL) throws -> Data {
    var data = try Data(contentsOf: url)
    let r = BoxReader(data: data)
    guard let moof = r.find("moof", in: 0..<data.count) else { throw TestError.noMoof }
    guard let mfhd = r.find("mfhd", in: (moof + 8)..<(moof + r.be32(moof))) else { throw TestError.noMfhd }
    data.replaceSubrange((mfhd + 12)..<(mfhd + 16), with: Data(count: 4))
    return data
}

/// Read the video track's mdhd timescale from the init segment
/// (moov → trak → mdia → mdhd). The mp4 muxer auto-picks this timescale after
/// avformat_write_header, so fragment tfdt/duration values are in these ticks —
/// assertions must convert seconds through it rather than hard-coding a tick count.
private func mdhdTimescale(_ initData: Data) -> Int {
    let r = BoxReader(data: initData)
    guard let moov = r.find("moov", in: 0..<initData.count) else { return 0 }
    let moovEnd = moov + r.be32(moov)
    guard let trak = r.find("trak", in: (moov + 8)..<moovEnd) else { return 0 }
    let trakEnd = trak + r.be32(trak)
    guard let mdia = r.find("mdia", in: (trak + 8)..<trakEnd) else { return 0 }
    let mdiaEnd = mdia + r.be32(mdia)
    guard let mdhd = r.find("mdhd", in: (mdia + 8)..<mdiaEnd) else { return 0 }
    let version = Int(initData[mdhd + 8])
    // v0: creation(4)+modification(4) precede timescale → mdhd+8+12; v1: 8+8 → mdhd+8+20.
    return r.be32(version == 1 ? mdhd + 28 : mdhd + 20)
}

/// Build a StreamConfig over the fixture's own codecpar (the engine passes its
/// resolved playback config in production; the fixture's params stand in here).
private func makeConfig(from demuxer: Demuxer) -> HLSSegmentProducer.StreamConfig {
    let stream = demuxer.stream(at: demuxer.videoStreamIndex)!
    return HLSSegmentProducer.StreamConfig(
        codecpar: UnsafePointer(stream.pointee.codecpar!),
        timeBase: stream.pointee.time_base,
        codecTagOverride: nil
    )
}

/// One preview request on its own thread, as the server makes it.
private final class PreviewRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var result: URL??                          // nil while the request waits

    init(_ index: Int, to provider: PreviewTrackProvider) {
        Thread.detachNewThread { [self] in
            let url = provider.previewFragmentURL(forIndex: index)
            lock.withLock { result = .some(url) }
        }
    }

    /// The answer. Fails when it takes longer than the backstop of `waitUntil` (90 s), which is far below
    /// the wait limit in these tests (300 s): a request that only its wait limit ends does not pass.
    func answer(_ sourceLocation: SourceLocation = #_sourceLocation) async throws -> URL? {
        try #require(await waitUntil { self.lock.withLock { self.result != nil } },
                     "the request still waits", sourceLocation: sourceLocation)
        return lock.withLock { result ?? nil }
    }
}

/// Records the log lines of the sweep and holds the sweep at its "order" line, before the first segment,
/// until `release()`. Thus a test can have its requests waiting at that moment.
private final class SweepLog: @unchecked Sendable {
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var recorded: [String] = []

    init() {
        EngineLog.handler = { [self] line in
            guard line.hasPrefix("[PreviewSweep]") else { return }
            lock.withLock { recorded.append(line) }
            if line.contains("order") { gate.wait() }
        }
    }

    func lines(with text: String) -> [String] {
        lock.withLock { recorded.filter { text.isEmpty || $0.contains(text) } }
    }
    func release() { gate.signal() }
    func remove() { EngineLog.handler = nil; gate.signal() }
}

/// A source that can be opened and never answers (a pipe without data). `close()` ends it.
private final class SilentSource: @unchecked Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("silent-\(UUID().uuidString)")
    private var writeEnd: Int32 = -1

    init() throws { try #require(mkfifo(url.path, 0o600) == 0) }
    /// Waits until the sweep opens the source. It opens a pipe only together with a write end, so a `close()`
    /// before that would block the sweep for good.
    func waitUntilOpened() async throws {
        try #require(await waitUntil {
            self.writeEnd = open(self.url.path, O_WRONLY | O_NONBLOCK)        // fails while there is no reader
            return self.writeEnd >= 0
        })
    }
    func close() {
        unlink(url.path)
        if writeEnd >= 0 { Darwin.close(writeEnd) }
    }
}

/// Media segments that are always there.
private final class ReadySegments: HLSSegmentProvider {
    func initSegment() -> Data? { nil }
    func mediaSegment(at index: Int) -> Data? { Data([UInt8(index)]) }
    let segmentCount = 10
    func segmentDuration(at index: Int) -> Double { 6 }
    let playlistType = HLSPlaylistType.vod
}

/// The source file over loopback HTTP with ranges, through the preview route of `HLSLocalServer`.
private final class ServedFile: PreviewFragmentSource, @unchecked Sendable {
    private let file: URL
    private let segments = ReadySegments()
    private let server: HLSLocalServer
    private let lock = NSLock()
    private var onRead: () -> Bool = { true }

    init(_ file: URL) throws {
        self.file = file
        server = HLSLocalServer(provider: segments)
        server.previewSource = self
        try server.start()
    }

    var url: URL { URL(string: "http://127.0.0.1:\(server.port)/preview-0.m4s")! }
    /// Runs before each read of the source; the source waits for it. `false` = 404, as a failed download:
    /// `AVIOReader` gives up at once and reports an end of file. FFmpeg then reads once more. When that
    /// read fails too, the demuxer reports the end of the file, else it gives an empty packet.
    func setOnRead(_ body: @escaping () -> Bool) { lock.withLock { onRead = body } }
    /// Refuses the next `count` reads.
    func refuse(_ count: Int) {
        var left = count                                                      // the sweep reads one at a time
        setOnRead { left -= 1; return left < 0 }
    }
    func stop() { server.stop() }

    func previewInitData() -> Data? { nil }
    func previewFragmentURL(forIndex index: Int) -> URL? { lock.withLock { onRead }() ? file : nil }
}

/// Previews that do not exist until `makePreviews()`: each request waits, as during a sweep.
private final class LatePreviews: PreviewFragmentSource, @unchecked Sendable {
    private let condition = NSCondition()
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent("late-\(UUID().uuidString)")
    private var made = false
    private var waiting = 0

    var waitingRequests: Int { condition.lock(); defer { condition.unlock() }; return waiting }
    static func content(_ index: Int) -> Data { Data("preview \(index)".utf8) }

    func previewInitData() -> Data? { nil }
    func previewFragmentURL(forIndex index: Int) -> URL? {
        condition.lock(); defer { condition.unlock() }
        waiting += 1
        while !made { condition.wait() }
        return dir.appendingPathComponent("\(index)")
    }
    func makePreviews(_ count: Int) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<count { try Self.content(i).write(to: dir.appendingPathComponent("\(i)")) }
        end()
    }
    func end() { condition.lock(); made = true; condition.broadcast(); condition.unlock() }
    func removeFiles() { try? FileManager.default.removeItem(at: dir) }
}

@Suite("PreviewTrackProvider", .serialized)
struct PreviewTrackProviderTests {

    /// The providers of `makeProvider`. The tests of this suite run one after the other.
    nonisolated(unsafe) private static var made: [() -> PreviewTrackProvider?] = []

    /// Runs before each test. A sweep ends a short time after its stop, on its own queue, and until then it
    /// keeps its provider. Its last log line must not come into the `SweepLog` of the next test.
    init() async throws {
        try #require(await waitUntil { Self.made.allSatisfy { $0() == nil } }, "a sweep of a test before still runs")
        Self.made = []
    }

    private func plan(segmentSeconds stride: Double, count: Int, startPtsTicks: Int64,
                      tb: Double = 1.0 / 90000) -> [HLSVideoEngine.Segment] {
        (0..<count).map { i in
            HLSVideoEngine.Segment(
                startPts: startPtsTicks + Int64((Double(i) * stride / tb).rounded()),
                endPts: startPtsTicks + Int64((Double(i + 1) * stride / tb).rounded()),
                startSeconds: Double(i) * stride,
                durationSeconds: stride)
        }
    }

    /// End-to-end over a fixture whose pts start at 0: fragments land in the
    /// cache with tfdt == plan.startPts (firstKeyframePts == 0).
    @Test func sweepProducesFragmentsWithPlanAlignedTfdt() throws {
        let url = try TestMediaFixture.writeMP4(frames: 360, gop: 60)  // keyframes @ 0,2,4,6,8,10s
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = Demuxer(); try probe.open(url: url, profile: .stillExtraction)
        let cfg = makeConfig(from: probe)
        let p = plan(segmentSeconds: 6.0, count: 2, startPtsTicks: 0)  // segs @ 0s, 6s
        let provider = PreviewTrackProvider(sourceURL: url, httpHeaders: [:],
                                            plan: p, firstKeyframePts: 0, videoConfig: cfg)
        provider.runSweepSynchronously()
        probe.close()
        defer { provider.shutdown() }
        // The mp4 muxer picks its own output timescale after write_header, so
        // validate the SECONDS mapping through the init segment's mdhd timescale,
        // not a raw tick count.
        let initData = try #require(provider.previewInitData())
        let timescale = mdhdTimescale(initData)
        #expect(timescale > 0)
        let f0 = try fragmentFacts(provider.previewFragmentURL(forIndex: 0)!)
        #expect(f0.tfdt == 0)
        #expect(f0.sampleCount == 1)
        let f1 = try fragmentFacts(provider.previewFragmentURL(forIndex: 1)!)
        #expect(f1.tfdt == Int64((6.0 * Double(timescale)).rounded()))  // fragment 1 sits at 6.0s
    }

    /// Non-zero-origin source (the Gate-0 finding): pts start at 10s; plan startPts
    /// are RAW stream pts; firstKeyframePts == 900000. tfdt must be rebased to 0.
    @Test func sweepRebasesNonZeroOriginToMediaTimeline() throws {
        let url = try TestMediaFixture.writeMP4(frames: 360, gop: 60, startPtsTicks: 900_000)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = Demuxer(); try probe.open(url: url, profile: .stillExtraction)
        let cfg = makeConfig(from: probe)
        let p = plan(segmentSeconds: 6.0, count: 2, startPtsTicks: 900_000)
        let provider = PreviewTrackProvider(sourceURL: url, httpHeaders: [:],
                                            plan: p, firstKeyframePts: 900_000, videoConfig: cfg)
        provider.runSweepSynchronously()
        probe.close()
        defer { provider.shutdown() }
        let f0 = try fragmentFacts(provider.previewFragmentURL(forIndex: 0)!)
        #expect(f0.tfdt == 0)                                          // rebased, not 900000
    }

    /// Zero-duration source packets (the review-#3 finding): sample_duration
    /// must be backfilled, never 0.
    @Test func zeroDurationPacketsGetBackfilledSampleDuration() throws {
        let url = try TestMediaFixture.writeMP4(frames: 360, gop: 60, packetDurations: false)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = Demuxer(); try probe.open(url: url, profile: .stillExtraction)
        let cfg = makeConfig(from: probe)
        let p = plan(segmentSeconds: 6.0, count: 1, startPtsTicks: 0)
        let provider = PreviewTrackProvider(sourceURL: url, httpHeaders: [:],
                                            plan: p, firstKeyframePts: 0, videoConfig: cfg)
        provider.runSweepSynchronously()
        probe.close()
        defer { provider.shutdown() }
        let f0 = try fragmentFacts(provider.previewFragmentURL(forIndex: 0)!)
        #expect(f0.lastSampleDurationNonZero)
    }

    /// C1 isolation is BY CONSTRUCTION: the whole preview stack runs here with
    /// NO SegmentCache, NO producer, NO playback engine in existence.
    @Test func previewStackNeedsNoPlaybackStack() throws {
        let url = try TestMediaFixture.writeMP4(frames: 180, gop: 30)
        defer { try? FileManager.default.removeItem(at: url) }
        let probe = Demuxer(); try probe.open(url: url, profile: .stillExtraction)
        let cfg = makeConfig(from: probe)
        let provider = PreviewTrackProvider(sourceURL: url, httpHeaders: [:],
                                            plan: plan(segmentSeconds: 6.0, count: 1, startPtsTicks: 0),
                                            firstKeyframePts: 0, videoConfig: cfg)
        provider.runSweepSynchronously()
        probe.close()
        #expect(provider.previewFragmentURL(forIndex: 0) != nil)        // exact swept index → url
        #expect(provider.previewFragmentURL(forIndex: 999) == nil)      // unswept index → 404 (was nearest)
        provider.shutdown()
        #expect(provider.previewFragmentURL(forIndex: 0) == nil)       // dead after shutdown
    }

    @Test func demuxOpenFailureLeavesFeatureSilentlyAbsent() throws {
        let bogus = URL(fileURLWithPath: "/nonexistent/no.mp4")
        let fixture = try TestMediaFixture.writeMP4(frames: 30, gop: 30)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let probe = Demuxer(); try probe.open(url: fixture, profile: .stillExtraction)
        let cfg = makeConfig(from: probe)
        let provider = PreviewTrackProvider(sourceURL: bogus, httpHeaders: [:],
                                            plan: plan(segmentSeconds: 6.0, count: 1, startPtsTicks: 0),
                                            firstKeyframePts: 0, videoConfig: cfg)
        provider.runSweepSynchronously()                                // must not crash
        probe.close()
        #expect(provider.previewInitData() == nil)
        #expect(provider.previewFragmentURL(forIndex: 0) == nil)
        provider.shutdown()
    }

    // MARK: - Order of the sweep and waiting requests (Velvet #275)

    /// `source` replaces the fixture as the source of the sweep; the fixture then only gives the codec.
    private func makeProvider(_ fixture: URL, source: URL? = nil, plan: [HLSVideoEngine.Segment], start: Double = 0,
                              waitLimit: TimeInterval = 300, byteCap: Int = .max) throws -> PreviewTrackProvider {
        let probe = Demuxer(); try probe.open(url: fixture, profile: .stillExtraction)
        defer { probe.close() }
        let provider = PreviewTrackProvider(sourceURL: source ?? fixture, httpHeaders: [:], plan: plan,
                                            firstKeyframePts: plan[0].startPts, videoConfig: makeConfig(from: probe),
                                            startSeconds: start, requestWaitLimit: waitLimit, cacheByteCap: byteCap)
        Self.made.append { [weak provider] in provider }
        return provider
    }

    /// The plan's start times in the ticks of the muxer: the expected tfdt of each fragment.
    private func expectedTfdt(_ plan: [HLSVideoEngine.Segment], _ provider: PreviewTrackProvider) throws -> [Int64] {
        let timescale = Double(mdhdTimescale(try #require(provider.previewInitData())))
        return plan.map { Int64(($0.startSeconds * timescale).rounded()) }
    }

    /// The segments in the order in which the sweep made them: it opens the file of a fragment
    /// directly after it finished the one before.
    private func makingOrder(_ provider: PreviewTrackProvider, _ made: [Int]) throws -> [Int] {
        try made.map { i -> (index: Int, birth: Int) in
            let url = try #require(provider.previewFragmentURL(forIndex: i))
            var info = stat()
            try #require(stat(url.path, &info) == 0)
            return (i, info.st_birthtimespec.tv_sec * 1_000_000_000 + info.st_birthtimespec.tv_nsec)
        }.sorted { $0.birth < $1.birth }.map(\.index)
    }

    @Test func sweepRangesBeginBeforeTheStartPosition() {
        let p = plan(segmentSeconds: 6.0, count: 100, startPtsTicks: 0)   // 600 s
        func ranges(_ start: Double) -> [Range<Int>] { PreviewTrackProvider.sweepRanges(plan: p, startSeconds: start) }
        #expect(ranges(0) == [0..<100])
        #expect(ranges(120) == [0..<100])                                 // the lead reaches the beginning
        #expect(ranges(300) == [30..<100, 0..<30])                        // 120 s before the start position
        #expect(ranges(9_999) == [99..<100, 0..<99])
        #expect(PreviewTrackProvider.sweepRanges(plan: [], startSeconds: 300) == [])
    }

    /// The order changes only the order: same places, same bytes, same init segment as the linear sweep.
    @Test(arguments: [(firstPts: Int64(0), reorder: Int64(0)), (0, 6_000), (900_000, 0), (900_000, 6_000)])
    func sweepFromTheMiddleGivesTheFragmentsOfTheLinearSweep(firstPts: Int64, reorder: Int64) throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60, startPtsTicks: firstPts, reorderTicks: reorder)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 33, startPtsTicks: firstPts)
        func sweep(from start: Double) throws -> (initData: Data, tfdt: [Int64], bytes: [Data]) {
            let provider = try makeProvider(url, plan: p, start: start)
            provider.runSweepSynchronously()
            defer { provider.shutdown() }
            let urls = try p.indices.map { try #require(provider.previewFragmentURL(forIndex: $0), "segment \($0)") }
            let tfdt = try urls.map { try fragmentFacts($0).tfdt }
            #expect(try tfdt == expectedTfdt(p, provider), "start \(start)")
            #expect(try makingOrder(provider, Array(p.indices))
                    == PreviewTrackProvider.sweepRanges(plan: p, startSeconds: start).flatMap { $0 }, "start \(start)")
            return (try #require(provider.previewInitData()), tfdt, try urls.map(bytesWithoutSequenceNumber))
        }
        let linear = try sweep(from: 0)
        for start in [126.0, 132, 180, 9_999] {                           // from segment 1, 2, 10 and the last one
            let middle = try sweep(from: start)
            #expect(middle.initData == linear.initData, "start \(start)")
            #expect(middle.tfdt == linear.tfdt, "start \(start)")
            #expect(middle.bytes == linear.bytes, "start \(start)")
        }
    }

    /// Keyframes that are not at the plan times (the uniform plan of a source without an index): each
    /// fragment still gets the time that the playlist gives it, in each order.
    @Test(arguments: [0.0, 180])
    func fragmentsKeepThePlanTimesWhenTheKeyframesDoNot(start: Double) throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 300)   // keyframes each 10 s
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Array(plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0).prefix(32))   // last keyframe: 190 s
        let provider = try makeProvider(url, plan: p, start: start)
        provider.runSweepSynchronously()
        defer { provider.shutdown() }
        let expected = try expectedTfdt(p, provider)
        for i in p.indices {
            let fragment = try #require(provider.previewFragmentURL(forIndex: i), "segment \(i)")
            #expect(try fragmentFacts(fragment).tfdt == expected[i], "segment \(i)")
        }
    }

    /// The mp4 muxer takes no sample and no gap of 2^31 ticks or more: 215 s and 2.1 s here. The far part
    /// begins at 378 s, and with the second time scale each segment is longer than one sample can be. The
    /// init segment must not depend on the order either.
    @Test(arguments: [Int32(10_000_000), 1_000_000_000])
    func fragmentsKeepThePlanTimesWithALargeTimeScale(timeScale: Int32) throws {
        let url = try TestMediaFixture.writeMP4(frames: 600, fps: 1, gop: 6, timeScale: timeScale)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 100, startPtsTicks: 0, tb: 1 / Double(timeScale))
        func initData(from start: Double) throws -> Data {
            let provider = try makeProvider(url, plan: p, start: start)
            provider.runSweepSynchronously()
            defer { provider.shutdown() }
            let expected = try expectedTfdt(p, provider)
            for i in p.indices {
                let fragment = try #require(provider.previewFragmentURL(forIndex: i), "segment \(i)")
                #expect(try fragmentFacts(fragment).tfdt == expected[i], "segment \(i)")
            }
            return try #require(provider.previewInitData())
        }
        #expect(try initData(from: 500) == initData(from: 0))
    }

    @Test func requestedSegmentsComeFirstOldestFirst() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0)
        let provider = try makeProvider(url, plan: p, start: 180)
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        let asked = [20, 5, 3, 32, 0]
        var requests: [PreviewRequest] = []
        for i in asked {
            requests.append(PreviewRequest(i, to: provider))
            #expect(try await waitUntil { provider.requestedSegments.last == i })
        }
        log.release()
        for (i, request) in zip(asked, requests) {
            #expect(try await request.answer()?.lastPathComponent == "preview-\(i).m4s")
        }
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        let order = Array(10..<33) + Array(0..<10)
        #expect(try makingOrder(provider, order) == asked + order.filter { !asked.contains($0) })
        let expected = try expectedTfdt(p, provider)
        for i in p.indices {
            #expect(try fragmentFacts(#require(provider.previewFragmentURL(forIndex: i))).tfdt == expected[i], "segment \(i)")
        }
    }

    /// The same without any control of the order: all segments at once while the sweep runs.
    @Test func requestsDuringTheSweepGetTheirOwnFragment() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0)
        let provider = try makeProvider(url, plan: p, start: 180)
        provider.start(); defer { provider.shutdown() }
        let asked = [16, 1, 32, 8, 9, 0, 31] + Array(p.indices)
        let requests = asked.map { PreviewRequest($0, to: provider) }
        for (i, request) in zip(asked, requests) {
            let fragment = try #require(try await request.answer(), "segment \(i)")
            #expect(fragment.lastPathComponent == "preview-\(i).m4s")
            #expect(try fragmentFacts(fragment).tfdt == expectedTfdt(p, provider)[i], "segment \(i)")
        }
    }

    @Test func noWaitWithoutARunningSweepOrOutsideThePlan() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 60, gop: 60)          // one keyframe
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try SilentSource(); defer { source.close() }
        let p = plan(segmentSeconds: 6.0, count: 3, startPtsTicks: 0)

        let running = try makeProvider(url, source: source.url, plan: p)
        #expect(try await PreviewRequest(1, to: running).answer() == nil)     // before the start
        running.start(); defer { running.shutdown() }
        try await source.waitUntilOpened()
        #expect(try await PreviewRequest(3, to: running).answer() == nil)     // outside the plan
        #expect(try await PreviewRequest(-1, to: running).answer() == nil)

        let ended = try makeProvider(url, plan: p)
        ended.start(); defer { ended.shutdown() }
        #expect(try await PreviewRequest(0, to: ended).answer() != nil)
        #expect(try await PreviewRequest(1, to: ended).answer() == nil)       // tried, or after the end
        ended.shutdown()
        #expect(try await PreviewRequest(0, to: ended).answer() == nil)       // after the shutdown
    }

    /// A provider whose sweep never ends, with one request that waits.
    private func waitingRequest(on source: SilentSource,
                                waitLimit: TimeInterval = 300) async throws -> (PreviewTrackProvider, PreviewRequest) {
        let fixture = try TestMediaFixture.writeMP4(frames: 60, gop: 60)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let provider = try makeProvider(fixture, source: source.url,
                                        plan: plan(segmentSeconds: 6.0, count: 3, startPtsTicks: 0), waitLimit: waitLimit)
        provider.start()
        try await source.waitUntilOpened()
        let request = PreviewRequest(1, to: provider)
        #expect(try await waitUntil { provider.requestedSegments == [1] })
        return (provider, request)
    }

    @Test func shutdownWakesAWaitingRequest() async throws {
        let source = try SilentSource(); defer { source.close() }
        let (provider, request) = try await waitingRequest(on: source)
        provider.shutdown()
        #expect(try await request.answer() == nil)
    }

    /// The stop cannot reach a source that is not open yet. Nothing is wrong with the source, so no log line.
    @Test func shutdownDuringTheOpeningEndsTheSweep() throws {
        let url = try TestMediaFixture.writeMP4(frames: 60, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try ServedFile(url); defer { source.stop() }
        let provider = try makeProvider(url, source: source.url, plan: plan(segmentSeconds: 6.0, count: 1, startPtsTicks: 0))
        source.setOnRead { provider.shutdown(); return true }
        let log = SweepLog(); defer { log.remove() }
        log.release()
        provider.runSweepSynchronously()
        #expect(log.lines(with: "").isEmpty)
    }

    @Test func engineStopWakesAWaitingRequest() async throws {
        let source = try SilentSource(); defer { source.close() }
        let (provider, request) = try await waitingRequest(on: source)
        let engine = HLSVideoEngine(url: source.url)
        engine.previewProvider = provider
        engine.stop()
        #expect(try await request.answer() == nil)
    }

    @Test func requestEndsAtTheWaitLimitWhenTheSourceNeverAnswers() async throws {
        let log = SweepLog(); defer { log.remove() }
        let source = try SilentSource(); defer { source.close() }
        let (provider, request) = try await waitingRequest(on: source, waitLimit: 0.2)
        defer { provider.shutdown() }
        #expect(try await request.answer() == nil)
        #expect(log.lines(with: "limit").count == 1)
    }

    /// The file ends before the plan does: the end is in the far part, which comes first.
    @Test(arguments: [300.0, 9_999])
    func endOfFileInTheFarPartDoesNotStopTheRest(start: Double) async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)    // last keyframe: 198 s, segment 33
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 40, startPtsTicks: 0)
        let provider = try makeProvider(url, plan: p, start: start)
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        let pastTheEnd = PreviewRequest(36, to: provider)
        #expect(try await waitUntil { provider.requestedSegments == [36] })
        log.release()
        #expect(try await pastTheEnd.answer() == nil)
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        #expect(log.lines(with: "done: 34/40 fragments").count == 1)
        let expected = try expectedTfdt(p, provider)
        for i in 0..<34 {
            let fragment = try #require(provider.previewFragmentURL(forIndex: i), "segment \(i)")
            #expect(try fragmentFacts(fragment).tfdt == expected[i], "segment \(i)")
        }
    }

    /// A failed download looks like the end of the file. It costs only its segment, also directly after
    /// requests past the real end (segment 33 is the last one), and when it occurs again and again.
    @Test(arguments: [(asked: [16], lost: [16], failedReads: 1), ([16], [16], 2), ([38, 36, 16], [16], 2),
                      ([28, 2, 16, 3, 30], [28, 16, 30], 2)])
    func falseEndOfFileSkipsOnlyItsSegment(asked: [Int], lost: [Int], failedReads: Int) async throws {
        // 60 fps: more than the 1 MB that the source reader keeps lies between the segments 2 and 16.
        let url = try TestMediaFixture.writeMP4(frames: 60 * 200, fps: 60, gop: 120)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try ServedFile(url); defer { source.stop() }
        let p = plan(segmentSeconds: 6.0, count: 40, startPtsTicks: 0)
        let provider = try makeProvider(url, source: source.url, plan: p)
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        var requests: [PreviewRequest] = []
        for i in asked {
            requests.append(PreviewRequest(i, to: provider))
            #expect(try await waitUntil { provider.requestedSegments.last == i })
        }
        var refusals: [Int: Int] = [:]                                        // the sweep reads one at a time
        source.setOnRead {
            let taken = asked.count - provider.requestedSegments.count        // the sweep works on the last one of them
            guard taken > 0, lost.contains(asked[taken - 1]), refusals[taken, default: 0] < failedReads else { return true }
            refusals[taken, default: 0] += 1
            return false
        }
        log.release()
        for (i, request) in zip(asked, requests) where lost.contains(i) { #expect(try await request.answer() == nil) }
        #expect(log.lines(with: "read error").isEmpty)                        // an end of file, not an error
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        #expect(log.lines(with: "done: \(34 - lost.count)/40 fragments").count == 1)
        let expected = try expectedTfdt(p, provider)
        for i in 0..<34 where !lost.contains(i) {
            let fragment = try #require(provider.previewFragmentURL(forIndex: i), "segment \(i)")
            #expect(try fragmentFacts(fragment).tfdt == expected[i], "segment \(i)")
        }
    }

    /// Each read of a segment past the end takes at least two packets: the last keyframe and the end. The
    /// request for the last segment comes directly before the others in the tail.
    @Test func longTailPastTheEndIsNotReadOneByOne() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 20_000, startPtsTicks: 0)    // 34 of them are in the file
        let provider = try makeProvider(url, plan: p, start: 400)             // the order begins at segment 46
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        let last = PreviewRequest(19_999, to: provider)
        #expect(try await waitUntil { provider.requestedSegments == [19_999] })
        let before = PacketBalanceTracker.totalAllocs
        log.release()
        #expect(try await last.answer() == nil)
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        // The counter is process-wide: the limit leaves room for the other suites that run now.
        #expect(PacketBalanceTracker.totalAllocs - before < 20_000)
        #expect(provider.previewFragmentURL(forIndex: 33) != nil)
    }

    /// A cut that fails closes the file of the muxer for good. Only the segment of that cut is lost: the
    /// next one gets a new muxer. The failure: the folder of the fragments takes no new file for a time.
    @Test func failedCutDoesNotStopTheNextSegments() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 60 * 200, fps: 60, gop: 120)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try ServedFile(url); defer { source.stop() }
        let p = plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0)
        let provider = try makeProvider(url, source: source.url, plan: p)
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        let asked = [1, 16, 30]                                               // each one needs a new read
        var requests: [PreviewRequest] = []
        for i in asked {
            requests.append(PreviewRequest(i, to: provider))
            #expect(try await waitUntil { provider.requestedSegments.last == i })
        }
        source.setOnRead {
            guard provider.requestedSegments.count < 2,
                  let folder = provider.previewFragmentURL(forIndex: 1)?.deletingLastPathComponent() else { return true }
            // Segment 30 still waits while segment 16 is read.
            return chmod(folder.path, provider.requestedSegments == [30] ? 0o500 : 0o700) == 0
        }
        log.release()
        #expect(try await requests[0].answer() != nil)
        #expect(try await requests[1].answer() == nil)
        let fragment = try #require(try await requests[2].answer())
        #expect(try fragmentFacts(fragment).tfdt == expectedTfdt(p, provider)[30])
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        #expect(log.lines(with: "done: 32/33 fragments").count == 1)
    }

    @Test func byteCapEndsTheSweepAndTheWaiting() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0)
        let provider = try makeProvider(url, plan: p, byteCap: 1)             // room for one fragment
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        let first = PreviewRequest(20, to: provider)
        #expect(try await waitUntil { provider.requestedSegments == [20] })
        let others = [5, 32].map { PreviewRequest($0, to: provider) }
        #expect(try await waitUntil { provider.requestedSegments.count == 3 })
        log.release()
        #expect(try await first.answer() != nil)
        for other in others { #expect(try await other.answer() == nil) }
        #expect(log.lines(with: "done: 1/33").count == 1)
    }

    /// Without the first keyframe the places of the other fragments are not known.
    @Test func noPreviewsWithoutTheFirstKeyframe() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 60, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let p = plan(segmentSeconds: 6.0, count: 3, startPtsTicks: 9_000_000)  // all past the end of the file
        let provider = try makeProvider(url, plan: p)
        let log = SweepLog(); defer { log.remove() }
        log.release()
        provider.start(); defer { provider.shutdown() }
        #expect(try await PreviewRequest(1, to: provider).answer() == nil)
        #expect(try await waitUntil { !log.lines(with: "first keyframe").isEmpty })
        #expect(provider.previewInitData() == nil)
    }

    /// The first keyframe gets a second attempt. A failed attempt costs one refused read (an empty packet,
    /// which as filler would spoil each muxer) or two (an end of file).
    @Test(arguments: [(failedReads: 1, lastLine: "done: 16/16"), (2, "done: 16/16"),
                      (3, "first keyframe"), (4, "first keyframe")])
    func firstKeyframeGetsTwoAttempts(failedReads: Int, lastLine: String) async throws {
        let url = try TestMediaFixture.writeMP4(frames: 60 * 200, fps: 60, gop: 120)
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try ServedFile(url); defer { source.stop() }
        // The plan begins at 100 s: the opening of the file did not load that part, so it needs a read.
        let provider = try makeProvider(url, source: source.url,
                                        plan: plan(segmentSeconds: 6.0, count: 16, startPtsTicks: 9_000_000))
        let log = SweepLog(); defer { log.remove() }
        provider.start(); defer { provider.shutdown() }
        #expect(try await waitUntil { !log.lines(with: "order").isEmpty })
        source.refuse(failedReads)
        log.release()
        #expect(try await waitUntil { log.lines(with: "").count == 2 })
        #expect(log.lines(with: lastLine).count == 1)
    }

    @Test func sweepLogsItsOrderAndItsEndOnce() async throws {
        let url = try TestMediaFixture.writeMP4(frames: 30 * 200, gop: 60)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = try makeProvider(url, plan: plan(segmentSeconds: 6.0, count: 33, startPtsTicks: 0), start: 180)
        let log = SweepLog(); defer { log.remove() }
        log.release()
        provider.start(); defer { provider.shutdown() }
        let requests = [16, 1, 32].map { PreviewRequest($0, to: provider) }
        for request in requests { _ = try await request.answer() }
        #expect(try await waitUntil { !log.lines(with: "done").isEmpty })
        #expect(log.lines(with: "order").count == 1)
        #expect(log.lines(with: "done: 33/33 fragments").count == 1)
        #expect(log.lines(with: "").count == 2)                               // no line per run or per request
        #expect(log.lines(with: url.lastPathComponent).isEmpty)
    }

    /// A waiting preview holds the thread of its connection, and all connections share a limited number of
    /// threads. At 8 (the most that waited together in the simulator) playback must not notice it.
    @Test func waitingPreviewsDoNotHoldUpMediaSegments() async throws {
        let segments = ReadySegments(), previews = LatePreviews()
        let server = HLSLocalServer(provider: segments)
        server.previewSource = previews
        try server.start()
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 16
        let session = URLSession(configuration: config)
        defer { previews.end(); session.invalidateAndCancel(); server.stop(); previews.removeFiles() }
        let base = try #require(URL(string: "http://127.0.0.1:\(server.port)/"))

        let requests = (0..<8).map { i in Task { try await session.data(from: base.appendingPathComponent("preview-\(i).m4s")).0 } }
        #expect(try await waitUntil { previews.waitingRequests == 8 })
        let clock = ContinuousClock(), asked = clock.now
        let segment = try await session.data(from: base.appendingPathComponent("seg3.mp4")).0
        #expect(clock.now - asked < .seconds(1))
        #expect(segment == Data([3]))
        #expect(previews.waitingRequests == 8)

        try previews.makePreviews(8)
        for (i, request) in requests.enumerated() { #expect(try await request.value == LatePreviews.content(i)) }
        withExtendedLifetime(segments) {}
    }
}
