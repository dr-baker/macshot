import CoreGraphics
import Foundation
import os

nonisolated final class DesktopCaptureRequests: Sendable {
    enum Channel: Hashable, Sendable {
        case desktopRectangle
        case shareableContent
        case filteredDisplay(CGDirectDisplayID)
        case areaShareableContent
        case areaSelection(CGDirectDisplayID)
        case legacyAreaSelection
        case legacyDesktop
    }

    enum Outcome<Value: Sendable>: Sendable {
        case finished(Value)
        case timedOut
        case alreadyPending
        case cancelled

        var value: Value? {
            guard case let .finished(value) = self else { return nil }
            return value
        }

        var unavailableReason: String? {
            switch self {
            case .timedOut: "deadline exceeded"
            case .alreadyPending: "previous request still pending"
            case .cancelled: "cancelled"
            case .finished: nil
            }
        }
    }

    static let shared = DesktopCaptureRequests()
    private static let maximumRectangleWait: DispatchTimeInterval = .milliseconds(500)
    private static let firstDisplayBudget = 1_500
    private static let additionalDisplayBudget = 400
    private static let maximumSelectionBudget = 2_300
    private static let pendingRetryInterval = Duration.milliseconds(20)

    static func deadline(startedAt: DispatchTime, displayCount: Int) -> DispatchTime {
        let additionalDisplays = max(0, displayCount - 1)
        return startedAt + .milliseconds(firstDisplayBudget + additionalDisplays * additionalDisplayBudget)
    }

    static func selectionDeadline(displayCount: Int) -> DispatchTime {
        min(deadline(startedAt: .now(), displayCount: displayCount), .now() + .milliseconds(maximumSelectionBudget))
    }

    static func rectangleDeadline(within deadline: DispatchTime) -> DispatchTime {
        min(deadline, .now() + maximumRectangleWait)
    }

    private let pending = OSAllocatedUnfairLock(initialState: [Channel: UUID]())
    private let queue = DispatchQueue(label: "macshot.desktop-capture", qos: .userInitiated, attributes: .concurrent)

    func run<Value: Sendable>(
        _ channel: Channel,
        until deadline: DispatchTime,
        waitForPrevious: Bool = false,
        start: @escaping @Sendable (@escaping @Sendable (Value) -> Void) -> Void
    ) async -> Outcome<Value> {
        let id = UUID()
        while true {
            guard !Task.isCancelled else { return .cancelled }
            guard DispatchTime.now() < deadline else { return .timedOut }
            let acquired = pending.withLock { pending in
                guard pending[channel] == nil else { return false }
                pending[channel] = id
                return true
            }
            if acquired { break }
            guard waitForPrevious else { return .alreadyPending }
            do {
                try await Task.sleep(for: Self.pendingRetryInterval)
            } catch {
                return .cancelled
            }
        }

        let request = Request<Value>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard request.beginWaiting(continuation) else {
                    release(channel, id: id)
                    continuation.resume(returning: .cancelled)
                    return
                }
                queue.asyncAfter(deadline: deadline) {
                    request.finish(.timedOut)
                }
                queue.async { [self] in
                    guard request.isWaiting, DispatchTime.now() < deadline else {
                        release(channel, id: id)
                        request.finish(.timedOut)
                        return
                    }
                    start { value in
                        self.release(channel, id: id)
                        request.finish(DispatchTime.now() < deadline ? .finished(value) : .timedOut)
                    }
                }
            }
        } onCancel: {
            request.finish(.cancelled)
        }
    }

    private func release(_ channel: Channel, id: UUID) {
        pending.withLock {
            if $0[channel] == id { $0[channel] = nil }
        }
    }

    private final class Request<Value: Sendable>: Sendable {
        private enum State: Sendable {
            case unregistered
            case waiting(CheckedContinuation<Outcome<Value>, Never>)
            case finished
        }

        private let state = OSAllocatedUnfairLock(initialState: State.unregistered)

        func beginWaiting(_ continuation: CheckedContinuation<Outcome<Value>, Never>) -> Bool {
            state.withLock { state in
                guard case .unregistered = state else { return false }
                state = .waiting(continuation)
                return true
            }
        }

        var isWaiting: Bool {
            state.withLock { state in
                if case .waiting = state { return true }
                return false
            }
        }

        func finish(_ outcome: Outcome<Value>) {
            let continuation: CheckedContinuation<Outcome<Value>, Never>? = state.withLock { state in
                let previous = state
                state = .finished
                guard case let .waiting(continuation) = previous else { return nil }
                return continuation
            }
            continuation?.resume(returning: outcome)
        }
    }
}
