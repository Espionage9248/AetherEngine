import Libavformat

/// Internal abstraction over a custom-AVIO byte source attached to an
/// `AVFormatContext.pb`. Both `AVIOReader` (URL / HTTP) and
/// `CustomIOReaderBridge` (a user `IOReader`) conform, so the `Demuxer`
/// opens, tears down, and accounts for either at one identical seam.
protocol AVIOProvider: AnyObject {
    /// The allocated `AVIOContext`, valid between `open()` and `close()`.
    var context: UnsafeMutablePointer<AVIOContext>? { get }

    /// Bytes fetched since open, for the engine's memory probe. Custom
    /// readers that do not track network I/O may report 0.
    var cumulativeBytesFetched: Int64 { get }

    /// Whether the underlying source supports repositioning (SEEK_SET/CUR/END).
    /// Used by the engine to keep forward-only sources off the seeking native
    /// path. URL-backed readers report false only for a VOD source that
    /// resolved no size (forward-only streaming reader).
    var isSeekable: Bool { get }

    /// Allocate the `AVIOContext` and begin sourcing bytes.
    func open() throws

    /// Fast: unblock a suspended read so the demuxer's access lock can be
    /// acquired during teardown. The URL-backed reader also releases its live
    /// network connection here (cancels the persistent transfer and
    /// invalidates its URLSession). Frees no `AVIOContext` or buffers;
    /// `close()` frees those. Called before `close()`.
    func markClosed()

    /// Free the `AVIOContext` and release the underlying source. Idempotent.
    func close()
}
