// Tests/AetherEngineTests/ProbeSizeTests.swift
//
// Tests for `AVIOReader.probeTotalSize(from:)`, the size decision of the
// Range / size probe (Velvet issue 165). A 206 takes its size only from a
// numeric Content-Range total, never from Content-Length (the partial
// span). Any other 2xx keeps the Content-Length fallback for origins that
// ignore Range.
import Foundation
import Testing
@testable import AetherEngine

@Suite("Probe size decision")
struct ProbeSizeTests {

    private static func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
        HTTPURLResponse(
            url: URL(string: "http://127.0.0.1/source.mp4")!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
    }

    @Test("206 with a numeric Content-Range total reports the total")
    func partialNumericTotal() {
        let r = Self.response(206, ["Content-Range": "bytes 0-0/1000", "Content-Length": "1"])
        #expect(AVIOReader.probeTotalSize(from: r) == 1000)
    }

    @Test("206 with an unknown (*) total reports no size, not the partial length")
    func partialUnknownTotal() {
        let r = Self.response(206, ["Content-Range": "bytes 0-1/*", "Content-Length": "2"])
        #expect(AVIOReader.probeTotalSize(from: r) == nil)
    }

    @Test("206 without Content-Range reports no size, not the partial length")
    func partialWithoutContentRange() {
        let r = Self.response(206, ["Content-Length": "2"])
        #expect(AVIOReader.probeTotalSize(from: r) == nil)
    }

    @Test("200 with Content-Length reports the length (origin ignored Range)")
    func fullWithLength() {
        let r = Self.response(200, ["Content-Length": "5000"])
        #expect(AVIOReader.probeTotalSize(from: r) == 5000)
    }

    @Test("200 without a length reports no size")
    func fullWithoutLength() {
        let r = Self.response(200, ["Transfer-Encoding": "chunked"])
        #expect(AVIOReader.probeTotalSize(from: r) == nil)
    }
}
