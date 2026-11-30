import XCTest
import Foundation

final class MobilePendingSubmissionTests: XCTestCase {
    func testCanRetryOrdinaryPromptAfterDispatch() {
        let submission = MobilePendingSubmission(text: "继续", mode: .message, attachments: [],
                                                 awaitingReceipt: true)
        XCTAssertTrue(submission.canReplay())
        XCTAssertFalse(submission.canReplay(isSubagent: true))
    }

    func testPlanAndGoalCanRetryOnlyBeforeDispatch() {
        for mode in [MobileComposerMode.plan, .goal] {
            var submission = MobilePendingSubmission(text: "继续", mode: mode, attachments: [])
            XCTAssertTrue(submission.canReplay())
            submission.awaitingReceipt = true
            XCTAssertFalse(submission.canReplay())
        }
    }

    func testPreparationFailureIsDistinctFromUnknownDelivery() {
        var submission = MobilePendingSubmission(text: "继续", mode: .message, attachments: [])
        XCTAssertFalse(submission.isUnconfirmed(after: URLError(.timedOut)))
        submission.awaitingReceipt = true
        XCTAssertTrue(submission.isUnconfirmed(after: URLError(.timedOut)))
        XCTAssertTrue(submission.isUnconfirmed(after: URLError(.networkConnectionLost)))
        XCTAssertTrue(submission.isUnconfirmed(after: MobileComposerFailure.hostRejected(
            code: "gateway/internal", message: nil)))
        XCTAssertFalse(submission.isUnconfirmed(after: MobileComposerFailure.hostRejected(
            code: "session/steer-unavailable", message: nil)))
    }
}
