import Foundation
import XCTest

final class MobileReadAloudCoreTests: XCTestCase {
    func testParsesStatusVoicesAndReadingPlanWithSegmentRequests() throws {
        let status = try XCTUnwrap(MobileReadAloudStatus.parse([
            "state": "ready",
            "synthesis": [
                "voices": ["stella", "tide"],
                "voice": "stella",
                "sampleRate": 24_000,
            ],
        ]))
        XCTAssertTrue(status.isReady)
        XCTAssertEqual(status.voices, ["stella", "tide"])
        XCTAssertEqual(status.voice, "stella")
        XCTAssertEqual(status.sampleRate, 24_000)
        XCTAssertEqual(MobileReadAloudStatus.localizedVoiceName("stella"), "海星（女声）")
        XCTAssertEqual(MobileReadAloudStatus.localizedVoiceName("tide"), "暗潮（男声）")
        XCTAssertEqual(MobileReadAloudStatus.localizedVoiceName("custom"), "custom")

        let signIn = try XCTUnwrap(MobileReadAloudStatus.parse(["state": "sign-in-required"]))
        XCTAssertEqual(signIn.state, .signInRequired)
        XCTAssertFalse(signIn.isReady)
        XCTAssertNil(MobileReadAloudStatus.parse(["state": "bogus"]))

        let plan = try XCTUnwrap(MobileReadingPlan.parse([
            "seq": 42,
            "segments": [
                ["start": 0, "end": 18],
                ["start": 18, "end": 18], // empty segment ignored
                ["start": 18, "end": 55],
            ],
            "dispatchBelowMs": 12_000,
            "sampleRate": 24_000,
            "voice": "tide",
        ]))
        XCTAssertEqual(plan.seq, 42)
        XCTAssertEqual(plan.segments.count, 2)
        XCTAssertEqual(plan.dispatchBelowMs, 12_000)
        let req = plan.segmentRequest(sessionId: "s-1", messageId: "m-2", segment: plan.segments[1])
        XCTAssertEqual(req["sessionId"] as? String, "s-1")
        XCTAssertEqual(req["messageId"] as? String, "m-2")
        XCTAssertEqual(req["seq"] as? Int, 42)
        XCTAssertEqual(req["start"] as? Int, 18)
        XCTAssertEqual(req["end"] as? Int, 55)
        XCTAssertEqual(req["voice"] as? String, "tide")
    }

    func testClassifiesTransientResumableAndPermanentFailures() {
        let rateLimited = MobileReadAloudFailure.classify(errorCode: "readAloud/synthesis-failed", detailCode: "rate-limited")
        XCTAssertTrue(rateLimited.resumable)
        XCTAssertTrue(rateLimited.message.contains("频繁"))

        let timeout = MobileReadAloudFailure.classify(errorCode: "readAloud/synthesis-failed", detailCode: "timeout")
        XCTAssertTrue(timeout.resumable)

        let quota = MobileReadAloudFailure.classify(errorCode: "readAloud/synthesis-failed", detailCode: "quota-exceeded")
        XCTAssertFalse(quota.resumable)
        XCTAssertTrue(quota.message.contains("余额不足"))

        let transportDrop = MobileReadAloudFailure.classify(errorCode: nil, detailCode: nil)
        XCTAssertTrue(transportDrop.resumable)

        let nonSynthesis = MobileReadAloudFailure.classify(errorCode: "session/not-found", detailCode: nil)
        XCTAssertFalse(nonSynthesis.resumable)
    }

    func testPCMFrameMathComputesDurationPacingAndDecodesLittleEndianInt16() {
        XCTAssertEqual(MobilePCMFrameMath.frameCount(byteCount: 48_000), 24_000)
        XCTAssertEqual(MobilePCMFrameMath.frameCount(byteCount: 5), 2)
        XCTAssertEqual(MobilePCMFrameMath.durationMs(byteCount: 48_000, sampleRate: 24_000), 1000.0, accuracy: 0.01)
        XCTAssertTrue(MobilePCMFrameMath.shouldDispatchNext(bufferedMs: 14_500, dispatchBelowMs: 15_000))
        XCTAssertFalse(MobilePCMFrameMath.shouldDispatchNext(bufferedMs: 16_000, dispatchBelowMs: 15_000))

        // Samples: 0, +16384 (0.5), -32768 (-1.0) in little-endian Int16.
        let rawBytes = Data([0x00, 0x00, 0x00, 0x40, 0x00, 0x80])
        let decoded = MobilePCMFrameMath.decodePCM16ToFloat(rawBytes.base64EncodedString())
        XCTAssertEqual(decoded.count, 3)
        XCTAssertEqual(Double(decoded[0]), 0.0, accuracy: 0.0001)
        XCTAssertEqual(Double(decoded[1]), 0.5, accuracy: 0.0001)
        XCTAssertEqual(Double(decoded[2]), -1.0, accuracy: 0.0001)
        XCTAssertTrue(MobilePCMFrameMath.decodePCM16ToFloat("!!!invalid!!!").isEmpty)
    }
}
