// ABOUTME: Byte-exact tests for the binary frame codec (contract §3.2).
// ABOUTME: Covers header layout, big-endian seq, screen-frame bodies, wrapping sequencer, and error paths.

import XCTest
@testable import OpenDiveCore

final class BinaryFrameTests: XCTestCase {
    func testHeaderIsChannelFlagsBigEndianSeq() {
        let frame = BinaryFrame(channel: .micPCM, flags: .endOfSegment, sequence: 0x1234, body: Data([0xAA, 0xBB]))
        XCTAssertEqual([UInt8](frame.encoded()), [0x01, 0x01, 0x12, 0x34, 0xAA, 0xBB])
    }

    func testChannelRawValuesMatchContract() {
        XCTAssertEqual(BinaryChannel.micPCM.rawValue, 0x01)
        XCTAssertEqual(BinaryChannel.ttsPCM.rawValue, 0x02)
        XCTAssertEqual(BinaryChannel.screenFrame.rawValue, 0x03)
    }

    func testDecodeRoundTrip() throws {
        let original = BinaryFrame(channel: .ttsPCM, flags: [], sequence: 65535, body: Data(repeating: 7, count: 96))
        let decoded = try BinaryFrame.decode(original.encoded())
        XCTAssertEqual(decoded, original)
    }

    func testDecodeHeaderOnlyFrameHasEmptyBody() throws {
        let decoded = try BinaryFrame.decode(Data([0x02, 0x01, 0x00, 0x05]))
        XCTAssertEqual(decoded.channel, .ttsPCM)
        XCTAssertTrue(decoded.flags.contains(.endOfSegment))
        XCTAssertEqual(decoded.sequence, 5)
        XCTAssertTrue(decoded.body.isEmpty)
    }

    func testDecodeRejectsShortAndUnknownChannel() {
        XCTAssertThrowsError(try BinaryFrame.decode(Data([0x01, 0x00, 0x00]))) { error in
            XCTAssertEqual(error as? BinaryFrameError, .tooShort(3))
        }
        XCTAssertThrowsError(try BinaryFrame.decode(Data([0x09, 0x00, 0x00, 0x00]))) { error in
            XCTAssertEqual(error as? BinaryFrameError, .unknownChannel(0x09))
        }
    }

    func testScreenFrameBodyLayout() throws {
        let body = ScreenFrameBody(frameId: "f-1", imageBytes: Data([0xFF, 0xD8]))
        let bytes = [UInt8](try body.encoded())
        XCTAssertEqual(bytes, [3, 0x66, 0x2D, 0x31, 0xFF, 0xD8])
        XCTAssertEqual(try ScreenFrameBody.decode(Data(bytes)), body)
    }

    func testScreenFrameFullFrameWithUUID() throws {
        let id = "3f2504e0-4f89-11d3-9a0c-0305e82c3301"
        let body = try ScreenFrameBody(frameId: id, imageBytes: Data([1, 2, 3])).encoded()
        let frame = BinaryFrame(channel: .screenFrame, sequence: 2, body: body).encoded()
        XCTAssertEqual(frame[0], 0x03)
        XCTAssertEqual(frame[4], UInt8(id.utf8.count))
        let decoded = try ScreenFrameBody.decode(try BinaryFrame.decode(frame).body)
        XCTAssertEqual(decoded.frameId, id)
        XCTAssertEqual(decoded.imageBytes, Data([1, 2, 3]))
    }

    func testScreenFrameBodyRejectsBadIds() {
        XCTAssertThrowsError(try ScreenFrameBody(frameId: "", imageBytes: Data()).encoded())
        XCTAssertThrowsError(try ScreenFrameBody(frameId: String(repeating: "x", count: 256), imageBytes: Data()).encoded())
        XCTAssertThrowsError(try ScreenFrameBody.decode(Data([5, 0x41])))
        XCTAssertThrowsError(try ScreenFrameBody.decode(Data()))
    }

    func testSequencerIsPerChannelAndWraps() {
        let seq = ChannelSequencer()
        XCTAssertEqual(seq.next(.micPCM), 0)
        XCTAssertEqual(seq.next(.micPCM), 1)
        XCTAssertEqual(seq.next(.screenFrame), 0)
        for _ in 0..<65533 { _ = seq.next(.micPCM) }
        XCTAssertEqual(seq.next(.micPCM), 65535)
        XCTAssertEqual(seq.next(.micPCM), 0)
    }
}
