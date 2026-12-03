import XCTest
import os

final class DesktopCaptureRequestsTests: XCTestCase {
    func testFastReplyWinsAndMakesChannelAvailable() async {
        let requests = DesktopCaptureRequests()
        let deadline = DispatchTime.now() + .seconds(2)

        let first = await requests.run(.desktopRectangle, until: deadline) { $0(1) }
        let second = await requests.run(.desktopRectangle, until: deadline) { $0(2) }

        XCTAssertEqual(first.value, 1)
        XCTAssertEqual(second.value, 2)
    }

    func testStalledRectangleAllowsFallbackAndDiscardsLateReply() async throws {
        let requests = DesktopCaptureRequests()
        let callback = OSAllocatedUnfairLock(initialState: Optional<@Sendable (Int) -> Void>.none)
        let started = expectation(description: "rectangle requested")
        let rectangle = Task {
            await requests.run(.desktopRectangle, until: .now() + .milliseconds(250)) { finish in
                callback.withLock { $0 = finish }
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        let original = await rectangle.value
        guard case .timedOut = original else { return XCTFail("Rectangle did not time out") }

        let duplicate = await requests.run(.desktopRectangle, until: .now() + .seconds(2)) { $0(2) }
        guard case .alreadyPending = duplicate else { return XCTFail("Rectangle request was duplicated") }

        let fallback = await requests.run(.filteredDisplay(1), until: .now() + .seconds(2)) { $0(3) }
        XCTAssertEqual(fallback.value, 3)

        let finishOriginal = try XCTUnwrap(callback.withLock { $0 })
        finishOriginal(1)
        let next = await requests.run(.desktopRectangle, until: .now() + .seconds(2)) { $0(4) }
        XCTAssertEqual(next.value, 4)
    }

    func testMissingCompletionStillResumesCaller() async {
        let requests = DesktopCaptureRequests()
        let result = await requests.run(.shareableContent, until: .now() + .milliseconds(20)) {
            (_: @escaping @Sendable (Int) -> Void) in
        }
        guard case .timedOut = result else { return XCTFail("Missing callback stranded the request") }
    }

    func testCancellationResumesCallerWhileRequestRemainsPending() async throws {
        let requests = DesktopCaptureRequests()
        let callback = OSAllocatedUnfairLock(initialState: Optional<@Sendable (Int) -> Void>.none)
        let started = expectation(description: "full frame requested")
        let backdrop = Task {
            await requests.run(.filteredDisplay(1), until: .now() + .seconds(2)) { finish in
                callback.withLock { $0 = finish }
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        backdrop.cancel()
        let original = await backdrop.value
        guard case .cancelled = original else { return XCTFail("Cancellation waited for the deadline") }
        let duplicate = await requests.run(.filteredDisplay(1), until: .now() + .seconds(2)) { $0(2) }
        guard case .alreadyPending = duplicate else { return XCTFail("Cancelled request lost its reservation") }
        let area = await requests.run(.areaSelection(1), until: .now() + .seconds(2)) { $0(3) }
        XCTAssertEqual(area.value, 3)
        let finishOriginal = try XCTUnwrap(callback.withLock { $0 })
        finishOriginal(1)
    }

    func testRegionRetryWaitsForTheCancelledRequestToDrain() async throws {
        let requests = DesktopCaptureRequests()
        let firstCallback = OSAllocatedUnfairLock(initialState: Optional<@Sendable (Int) -> Void>.none)
        let started = expectation(description: "first region entered system API")
        let channel = DesktopCaptureRequests.Channel.areaSelection(1)
        let first = Task {
            await requests.run(channel, until: .now() + .seconds(2)) { finish in
                firstCallback.withLock { $0 = finish }
                started.fulfill()
            }
        }
        await fulfillment(of: [started], timeout: 2)
        first.cancel()
        let cancelled = await first.value
        guard case .cancelled = cancelled else { return XCTFail("First region wait must cancel") }
        let retry = Task {
            await requests.run(channel, until: .now() + .seconds(2), waitForPrevious: true) { $0(7) }
        }
        try await Task.sleep(for: .milliseconds(45))
        let finish = try XCTUnwrap(firstCallback.withLock { $0 })
        finish(1)
        let result = await retry.value
        XCTAssertEqual(result.value, 7)
    }

    func testExpiredBudgetDoesNotIssueRequest() async {
        let requests = DesktopCaptureRequests()
        let started = OSAllocatedUnfairLock(initialState: false)
        let result = await requests.run(.desktopRectangle, until: .now() - .seconds(1)) {
            (finish: @escaping @Sendable (Int) -> Void) in
            started.withLock { $0 = true }
            finish(1)
        }
        guard case .timedOut = result else { return XCTFail("Expired deadline was ignored") }
        XCTAssertFalse(started.withLock { $0 })
    }
}
