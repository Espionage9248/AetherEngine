// Sources/AetherEngine/Video/PreviewTrackProvider.swift
import Foundation
import Libavformat
import Libavcodec
import Libavutil

/// #158 v2: playback-decoupled background sweep that produces one
/// single-sample fMP4 preview fragment per plan segment into a dedicated
/// PreviewCache, for the whole-file #EXT-X-I-FRAMES-ONLY playlist.
///
/// Fully separate from playback by construction: own Demuxer
/// (`.stillExtraction`, video-only, keyframe-only), own MP4SegmentMuxer,
/// own cache directory. Serving reads only the PreviewCache and may wait a
/// short time for this sweep — it can never declareTarget, extend the
/// playback window, or restart the producer (C1).
///
/// Order (Velvet #275): segments that AVKit asked for come first, then the
/// part from shortly before the start position to the end, then the rest.
/// Until AVKit has a preview at the playhead, its swipe handler writes 0:00
/// into the timeline.
///
/// Timeline: fragments are stamped `plan pts − firstKeyframePts`, the same
/// media-timeline convention the playback producer uses for its tfdt, so the
/// preview track maps onto the exact positions the playback segments occupy.
/// Conforms to `PreviewFragmentSource`, which the whole-file I-frames-only
/// playlist route consumes.
final class PreviewTrackProvider: PreviewFragmentSource, @unchecked Sendable {
    private let sourceURL: URL
    private let httpHeaders: [String: String]
    private let plan: [HLSVideoEngine.Segment]
    private let firstKeyframePts: Int64
    private let cache = PreviewCache()
    /// Deep-copied at init so the provider never dangles into the playback
    /// demuxer's stream (the engine frees its saved video config on stop, and
    /// producer restarts reopen streams). Freed in deinit.
    private var ownedCodecpar: UnsafeMutablePointer<AVCodecParameters>?
    private let videoTimeBase: AVRational
    private let codecTagOverride: String?
    private let stripDolbyVisionMetadata: Bool
    private let colorOverride: MP4SegmentMuxer.ColorOverride?
    private let extradataOverride: [UInt8]?
    private let startSeconds: Double
    private let requestWaitLimit: TimeInterval
    private let cacheByteCap: Int

    private let sweepQueue = DispatchQueue(label: "com.aetherengine.previewsweep", qos: .utility)
    /// Guards the state below and wakes the requests that wait in `previewFragmentURL`. Not held during
    /// a source read, a muxer write or a cache call.
    private let stateLock = NSCondition()
    private var cancelled = false
    private var demuxer: Demuxer?
    private var shutDown = false
    /// True from `start()` to the end of the sweep: only then a request can wait.
    private var sweeping = false
    /// Segments that a request waits for, oldest first.
    private var requested: [Int] = []
    /// Segments that the sweep is finished with: the fragment exists, or there is none.
    private var tried: Set<Int> = []

    /// ~500 MB hard cap (spec): sweep stops and logs; slots past the cap simply 404 (no thumbnail).
    static let cacheByteCap = 500 * 1024 * 1024
    /// The longest time that a request waits for its fragment.
    static let requestWaitLimit: TimeInterval = 4
    /// The sweep starts this long before the start position, so that a short way back has previews too.
    private static let leadSeconds = 120.0
    /// So many segments without a keyframe in a row mean the end of the source.
    private static let missesAtTheEnd = 3

    init(sourceURL: URL, httpHeaders: [String: String],
         plan: [HLSVideoEngine.Segment], firstKeyframePts: Int64,
         videoConfig: HLSSegmentProducer.StreamConfig, startSeconds: Double = 0,
         requestWaitLimit: TimeInterval = PreviewTrackProvider.requestWaitLimit,
         cacheByteCap: Int = PreviewTrackProvider.cacheByteCap) {
        self.sourceURL = sourceURL
        self.httpHeaders = httpHeaders
        self.plan = plan
        self.firstKeyframePts = firstKeyframePts
        self.startSeconds = startSeconds
        self.requestWaitLimit = requestWaitLimit
        self.cacheByteCap = cacheByteCap
        self.videoTimeBase = videoConfig.timeBase
        self.codecTagOverride = videoConfig.codecTagOverride
        self.stripDolbyVisionMetadata = videoConfig.stripDolbyVisionMetadata
        self.colorOverride = videoConfig.colorOverride
        self.extradataOverride = videoConfig.extradataOverride
        if let owned = avcodec_parameters_alloc() {
            if avcodec_parameters_copy(owned, videoConfig.codecpar) >= 0 {
                self.ownedCodecpar = owned
            } else {
                var o: UnsafeMutablePointer<AVCodecParameters>? = owned
                avcodec_parameters_free(&o)
            }
        }
    }

    deinit {
        var o = ownedCodecpar
        if o != nil { avcodec_parameters_free(&o) }
    }

    // MARK: - Lifecycle

    func start() {
        stateLock.lock(); sweeping = !cancelled; stateLock.unlock()
        sweepQueue.async { [weak self] in self?.sweep() }
    }

    /// Test hook: run the whole sweep on the calling thread.
    func runSweepSynchronously() { sweep() }

    /// Ends the wait of all requests, now and for the rest of the session: each one returns what the
    /// cache has. Only a lock and a signal, so the engine calls it in the synchronous part of its stop.
    func cancelWaiters() {
        stateLock.lock()
        sweeping = false
        stateLock.broadcast()
        stateLock.unlock()
    }

    /// Prompt teardown: flip the cancel flag, wake the waiting requests, unblock a parked read, then
    /// close the cache so serving goes dead immediately. `PreviewCache.close`
    /// is a cheap session-dir removal + in-memory reset, so it runs inline;
    /// it's thread-safe against a still-running background sweep (the sweep
    /// sees `isCancelled` and unwinds, and any late `adopt`/`setInit` no-ops
    /// against the closed cache).
    func shutdown() {
        stateLock.lock()
        guard !shutDown else { stateLock.unlock(); return }
        shutDown = true
        cancelled = true
        let d = demuxer
        stateLock.unlock()
        cancelWaiters()
        d?.markClosed()
        cache.close()
    }

    private var isCancelled: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return cancelled
    }

    // MARK: - Serving (C1: only the PreviewCache and this sweep)

    func previewInitData() -> Data? { cache.initData() }

    /// The fragment of exactly this segment, or nil. While the sweep runs, a request for a fragment that
    /// does not exist yet waits, and the sweep makes that segment next: after two 404s AVKit does not ask
    /// for a preview again in that session and shows an empty box there.
    func previewFragmentURL(forIndex index: Int) -> URL? {
        if let url = cache.fileURL(exactly: index) { return url }
        guard plan.indices.contains(index) else { return nil }
        let limit = Date().addingTimeInterval(requestWaitLimit)
        var inTime = true
        stateLock.lock()
        if sweeping, !tried.contains(index), !requested.contains(index) { requested.append(index) }
        while inTime, sweeping, !tried.contains(index) { inTime = stateLock.wait(until: limit) }
        stateLock.unlock()
        if !inTime {
            EngineLog.emit("[PreviewSweep] request for seg \(index) hit the wait limit (\(requestWaitLimit)s)",
                           category: .session)
        }
        return cache.fileURL(exactly: index)
    }

    /// Test hook: the requests that the sweep did not take yet.
    var requestedSegments: [Int] {
        stateLock.lock(); defer { stateLock.unlock() }
        return requested
    }

    // MARK: - Sweep

    /// The order of the sweep: from the last segment that starts at or before `startSeconds` minus the
    /// lead to the end, then from 0 up to there.
    static func sweepRanges(plan: [HLSVideoEngine.Segment], startSeconds: Double) -> [Range<Int>] {
        guard !plan.isEmpty else { return [] }
        let first = plan.lastIndex { $0.startSeconds <= startSeconds - leadSeconds } ?? 0
        return first == 0 ? [plan.indices] : [first..<plan.count, 0..<first]
    }

    /// The next segment to make: the oldest request, else the next one in `order`. nil = all done or cancelled.
    private func nextSegment(in order: inout ArraySlice<Int>) -> Int? {
        stateLock.lock(); defer { stateLock.unlock() }
        while !cancelled, let i = requested.isEmpty ? order.popFirst() : requested.removeFirst() {
            if !tried.contains(i) { return i }
        }
        return nil
    }

    private func markTried(_ segments: Range<Int>) {
        stateLock.lock()
        tried.formUnion(segments)
        stateLock.broadcast()
        stateLock.unlock()
    }

    private func sweep() {
        defer { cancelWaiters() }
        guard !plan.isEmpty, let codecpar = ownedCodecpar else { return }
        let d = Demuxer()
        do { try d.open(url: sourceURL, extraHeaders: httpHeaders, profile: .stillExtraction) }
        catch {
            EngineLog.emit("[PreviewSweep] demux open failed — previews absent: \(error)",
                           category: .session)
            return
        }
        stateLock.lock(); demuxer = d; stateLock.unlock()
        defer {
            d.close()
            stateLock.lock(); demuxer = nil; stateLock.unlock()
        }
        let vIdx = d.videoStreamIndex
        guard vIdx >= 0 else {
            EngineLog.emit("[PreviewSweep] no video stream — previews absent", category: .session)
            return
        }
        d.discardAllStreamsExcept([vIdx])
        d.discardNonKeyPackets(streamIndex: vIdx)
        // A stop during the opening could not reach the demuxer.
        guard !isCancelled else { return }

        let ranges = Self.sweepRanges(plan: plan, startSeconds: startSeconds)
        EngineLog.emit("[PreviewSweep] order \(ranges) for start position " +
                       "\(String(format: "%.1f", startSeconds))s", category: .session)
        let sweepStart = Date()
        // The keyframe of segment 0 is also the filler below. Without it there are no previews at all, so it
        // gets a second attempt.
        var first: UnsafeMutablePointer<AVPacket>?
        var reason = "no packet"
        for _ in 0..<2 where first == nil {
            do { first = try readKeyframe(ofSegment: 0, from: d) } catch { reason = "\(error)" }
        }
        guard let filler = first else {
            EngineLog.emit("[PreviewSweep] first keyframe not readable — previews absent: \(reason)", category: .session)
            return
        }
        defer { av_packet_unref(filler); av_packet_free_safe(filler) }

        var order = ArraySlice(ranges.joined())
        var muxer: MP4SegmentMuxer?
        var muxerEnd = plan[0].startPts    // where the last sample of `muxer` ends
        var produced = 0
        var missesInARow: [Int] = []
        while let i = nextSegment(in: &order) {
            if cache.totalBytes >= cacheByteCap {
                EngineLog.emit("[PreviewSweep] byte cap reached at seg \(i)/\(plan.count) — " +
                               "stopping; slots past the cap will 404 (no thumbnail)", category: .session)
                break
            }
            defer { markTried(i..<(i + 1)) }
            let keyframe: UnsafeMutablePointer<AVPacket>?
            do { keyframe = try readKeyframe(ofSegment: i, from: d) }
            catch {
                EngineLog.emit("[PreviewSweep] read error at seg \(i), skipping: \(error)",
                               category: .session)
                continue
            }
            // One EOF is not trusted, because the source reader also reports a failed download as EOF. Some in
            // a row mean that the segments after the highest one have no keyframe either: they do not cost a
            // read each.
            guard let keyframe else {
                missesInARow.append(i)
                let last = missesInARow.suffix(Self.missesAtTheEnd)
                if last.count == Self.missesAtTheEnd { markTried(last.max()!..<plan.count) }
                continue
            }
            missesInARow = []
            defer { av_packet_unref(keyframe); av_packet_free_safe(keyframe) }

            let seg = plan[i]
            // Fallback span (1/25 s) for a degenerate zero-length plan segment.
            let ticksPerSecond = Double(videoTimeBase.den) / Double(videoTimeBase.num)
            let segEnd = seg.endPts > seg.startPts ? seg.endPts : seg.startPts + Int64(max(1, ticksPerSecond / 25))
            // The mp4 muxer needs rising times, so a step back takes a new one.
            if seg.startPts < muxerEnd { _ = muxer?.finalize(); muxer = nil }
            if muxer == nil { muxerEnd = plan[0].startPts }
            let current: MP4SegmentMuxer
            do { current = try muxer ?? makeMuxer(codecpar); muxer = current }
            catch {
                EngineLog.emit("[PreviewSweep] muxer init failed — stopping: \(error)",
                               category: .session)
                break
            }
            // The muxer counts the time from its first sample, and it gives the first sample after a gap the
            // time of the gap's start. So the filler takes the time before segment i for which the muxer has
            // no sample; its fragments are not kept. One sample has less than 2^31 ticks of the muxer (more
            // can make FFmpeg abort the process): a longer time takes more fillers, and the sample of a
            // longer segment ends early. One tick stays free: a first sample of 2^31 − 1 ticks gives another
            // init segment.
            let longest = av_rescale_q_rnd(Int64(Int32.max) - 1, current.muxerVideoTimeBase, videoTimeBase, AV_ROUND_DOWN)
            var isFiller: Bool
            repeat {
                isFiller = muxerEnd < seg.startPts
                let end = min(isFiller ? seg.startPts : segEnd, muxerEnd + longest)
                guard let cut = writeFragment(isFiller ? filler : keyframe, from: muxerEnd, to: end,
                                              forSegment: i, in: current) else {
                    // What the muxer counted is not known now: the next segment takes a new one.
                    _ = current.finalize(); muxer = nil
                    break
                }
                muxerEnd = end
                if isFiller {
                    try? FileManager.default.removeItem(at: cut)
                } else if cache.adopt(stagingPath: cut, forIndex: i) {
                    produced += 1
                }
            } while isFiller
        }
        // Every produced segment was cut + adopted inside the loop, so the
        // muxer's current staging file here is the empty trailing one it
        // rotated to after the last cut. finalize() is therefore pure
        // flush + trailer + fd close: its own zero-byte guard removes that
        // empty file and returns nil, so there is nothing to adopt (adopting
        // it would double-count the last plan segment).
        _ = muxer?.finalize()
        EngineLog.emit("[PreviewSweep] done: \(produced)/\(plan.count) fragments, " +
                       "\(cache.totalBytes / 1024) KiB in " +
                       "\(String(format: "%.1f", Date().timeIntervalSince(sweepStart)))s",
                       category: .session)
    }

    /// The first keyframe at or after the start of segment `i`. The caller frees it. nil at EOF, after a
    /// cancel, or when the packet is empty (a download failed and the demuxer went on).
    private func readKeyframe(ofSegment i: Int, from d: Demuxer) throws -> UnsafeMutablePointer<AVPacket>? {
        let startPts = plan[i].startPts
        // Seek in the SOURCE PTS domain (startPts is a raw stream timestamp;
        // startSeconds is first-keyframe-relative and must NOT be used here).
        // The seek lands at/BEFORE the target; the scan-forward gate below
        // advances to the first keyframe at/after the segment start.
        d.seek(to: Double(startPts) * Double(videoTimeBase.num) / Double(videoTimeBase.den))
        while !isCancelled, let pkt = try d.readPacket() {
            let found = pkt.pointee.stream_index == d.videoStreamIndex
                && (pkt.pointee.pts == Int64.min || pkt.pointee.pts >= startPts)
            if found, pkt.pointee.size > 0 { return pkt }
            av_packet_unref(pkt); av_packet_free_safe(pkt)
            if found { break }
        }
        return nil
    }

    private func makeMuxer(_ codecpar: UnsafeMutablePointer<AVCodecParameters>) throws -> MP4SegmentMuxer {
        try MP4SegmentMuxer(
            initialSegmentIndex: 0,
            sessionDir: cache.sessionDir,
            video: .init(codecpar: UnsafePointer(codecpar),
                         timeBase: videoTimeBase,
                         codecTagOverride: codecTagOverride,
                         stripDolbyVisionMetadata: stripDolbyVisionMetadata,
                         colorOverride: colorOverride,
                         extradataOverride: extradataOverride),
            audio: nil,
            // The init segment stays that of the first muxer: AVKit reads it once.
            onInitCaptured: { [cache] bytes in if cache.initData() == nil { cache.setInit(bytes) } })
    }

    /// Writes a copy of `packet` as one sample from `start` to `end` (source ticks) and cuts it into its own
    /// fragment. Returns the staging file, nil when the muxer refused the packet.
    private func writeFragment(_ packet: UnsafePointer<AVPacket>, from start: Int64, to end: Int64,
                               forSegment i: Int, in muxer: MP4SegmentMuxer) -> URL? {
        var copy = av_packet_clone(packet)
        defer { av_packet_free(&copy) }
        guard let pkt = copy else { return nil }
        // Two independent stamps position + size each single-sample moof:
        //  1. tfdt (baseMediaDecodeTime) is derived by the mp4 fragmenter
        //     from the packet DTS we set below. It is the PLAN's time, not the
        //     packet's own: fragment i lands at media time
        //     seg[i].startPts − firstKeyframePts — the SAME convention the
        //     playback producer uses for its segment tfdt, so previews and
        //     media segments share one timeline (a scrub maps a thumbnail to
        //     the right playhead position), whatever the order of the sweep.
        //     The distance between pts and dts stays that of the source.
        //  2. the span from start to end sets the sample's duration → the
        //     fragment's declared length (its EXTINF, "lasts until the next
        //     I-frame") and guarantees a positive trun.sample_duration even
        //     when the source packet reports 0.
        let hasBoth = pkt.pointee.pts != Int64.min && pkt.pointee.dts != Int64.min
        let reorder = hasBoth ? pkt.pointee.pts - pkt.pointee.dts : 0
        pkt.pointee.dts = start - firstKeyframePts
        pkt.pointee.pts = pkt.pointee.dts + reorder
        pkt.pointee.duration = end - start
        // The muxer's video output stream is index 0; the source video
        // stream may not be, so retarget before av_interleaved_write_frame.
        pkt.pointee.stream_index = muxer.videoOutputStreamIndex
        // Rescale the finished SOURCE-tick pts/dts/duration into the
        // muxer's output timescale, which the mp4 muxer auto-picks and
        // latches from the output stream AFTER avformat_write_header
        // (MP4SegmentMuxer.muxerVideoTimeBase — usually NOT the source's,
        // e.g. 1/16000 for 24fps). writePacket's contract requires the
        // caller to do this; mirrors the production video pump
        // (HLSSegmentProducer.swift:2629). Rebase + span are computed in
        // source ticks above, so rescale is the LAST step. Without it a
        // source whose video timescale differs from the muxer's pick
        // (e.g. matroska 1/1000) lands every fragment at the wrong media
        // time and AVKit misplaces every thumbnail.
        av_packet_rescale_ts(pkt, videoTimeBase, muxer.muxerVideoTimeBase)
        let ret = muxer.writePacket(pkt)   // takes the packet's reference
        guard ret >= 0 else {
            EngineLog.emit("[PreviewSweep] write failed at seg \(i) (\(ret)), skipping",
                           category: .session)
            return nil
        }
        return muxer.cutFragmentForNextSegment(i + 1)?.path
    }
}
