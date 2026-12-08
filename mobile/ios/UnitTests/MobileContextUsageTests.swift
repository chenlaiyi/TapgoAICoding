import Foundation
import XCTest

final class MobileContextUsageTests: XCTestCase {
    func testDecodesRemainingTokensPercentAndLowWarning() {
        let healthy = MobileContextUsage.decode(["contextWindow": 200_000, "projectedTokens": 50_000])
        XCTAssertEqual(healthy?.remainingTokens, 150_000)
        XCTAssertEqual(healthy?.remainingPercent, 75)
        XCTAssertEqual(healthy?.isLow, false)
        XCTAssertEqual(healthy?.compactText, "上下文余 75% · 150k")

        let low = MobileContextUsage.decode(["contextWindow": 100_000, "projectedTokens": 85_000])
        XCTAssertEqual(low?.remainingTokens, 15_000)
        XCTAssertEqual(low?.remainingPercent, 15)
        XCTAssertEqual(low?.isLow, true)
        XCTAssertEqual(low?.compactText, "上下文余 15% · 15k")
    }

    func testClampsOverflowAndRejectsMalformedPayloads() {
        let overflow = MobileContextUsage.decode(["contextWindow": 64_000, "projectedTokens": 90_000])
        XCTAssertEqual(overflow?.remainingTokens, 0)
        XCTAssertEqual(overflow?.remainingPercent, 0)
        XCTAssertEqual(overflow?.isLow, true)

        XCTAssertNil(MobileContextUsage.decode(nil))
        XCTAssertNil(MobileContextUsage.decode(["contextWindow": 0, "projectedTokens": 10]))
        XCTAssertNil(MobileContextUsage.decode(["contextWindow": 1000, "projectedTokens": -1]))
    }

    func testFormatsCompactTokenCountsAcrossScales() {
        XCTAssertEqual(MobileContextUsage.compactTokens(850), "850")
        XCTAssertEqual(MobileContextUsage.compactTokens(2_400), "2.4k")
        XCTAssertEqual(MobileContextUsage.compactTokens(128_000), "128k")
        XCTAssertEqual(MobileContextUsage.compactTokens(1_500_000), "1.5M")
    }
}
