import AppKit
import CryptoKit
import XCTest

@MainActor
private final class MoveProbeEditor: EditorView {
    var pendingRects: [CGRect] = []
    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            if newValue { pendingRects = [bounds] }
            super.needsDisplay = newValue
        }
    }
    override func setNeedsDisplay(_ rect: NSRect) {
        pendingRects.append(rect)
        super.setNeedsDisplay(rect)
    }

}

@MainActor
final class EditorAnnotationMoveTests: XCTestCase {
    func testMovingASelectedRectangleRendersAtItsNewPosition() throws {
        try checkRenderedMove(decorated: false)
    }

    func testMovingASelectedRectangleOnABackgroundRendersAtItsNewPosition() throws {
        try checkRenderedMove(decorated: true)
    }

    private func checkRenderedMove(decorated: Bool) throws {
        let profile = ProcessInfo.processInfo.environment["MACSHOT_EDITOR_MOVE_BENCHMARK"] == "1"
        let size = CGSize(width: 960, height: 540)
        let view = MoveProbeEditor(frame: CGRect(origin: .zero, size: size))
        view.showToolbars = false
        view.beautifyEnabled = decorated
        view.beautifyStyleIndex = 0
        view.screenshotImage = ImageProbe.quadrantImage(width: 1920, height: 1080)
        view.screenshotImage?.size = size
        view.applySelection(view.bounds)
        let window = NSWindow(contentRect: view.bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let mark = Annotation(tool: .filledRectangle, startPoint: CGPoint(x: 175, y: 145),
                              endPoint: CGPoint(x: 245, y: 190), color: .systemRed, strokeWidth: 2)
        let otherMarks = (0..<8).map { index in
            Annotation(tool: .rectangle, startPoint: CGPoint(x: 460, y: 25 + index * 52),
                       endPoint: CGPoint(x: 735, y: 60 + index * 52), color: .blue, strokeWidth: 4)
        }
        view.annotations = otherMarks + [mark]
        view.currentTool = .select
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1920, pixelsHigh: 1080,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        bitmap.size = size
        func event(_ type: NSEvent.EventType, at point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: bitmap))
        XCTAssertEqual(context.cgContext.convertToDeviceSpace(view.bounds).size,
                       CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
        func frame(full: Bool = false) {
            let dirty = full ? [view.bounds] : view.pendingRects
            view.pendingRects.removeAll(keepingCapacity: true)
            let rects = dirty.map { $0.intersection(view.bounds).integral }.filter { !$0.isEmpty }
            guard !rects.isEmpty else { return }
            let region = rects.reduce(CGRect.null) { $0.union($1) }
            context.cgContext.saveGState()
            context.cgContext.clip(to: rects)
            view.displayIgnoringOpacity(region, in: context)
            context.cgContext.restoreGState()
        }
        frame(full: true)
        if !decorated {
            let left = try XCTUnwrap(bitmap.colorAt(x: 100, y: 100))
            let right = try XCTUnwrap(bitmap.colorAt(x: 1550, y: 100))
            XCTAssertNotEqual(left, right, "Both sides of the screenshot must fit in the Retina frame")
        }
        let pointer = try XCTUnwrap(bitmap.bitmapData)
        let byteCount = bitmap.bytesPerRow * bitmap.pixelsHigh
        let original = Data(bytes: pointer, count: byteCount)
        var firstFrameTimes: [Double] = [], subsequentFrameTimes: [Double] = []
        func assertPartialRepaint() {
            let region = view.pendingRects.reduce(CGRect.null) { $0.union($1.intersection(view.bounds)) }
            XCTAssertFalse(region.isEmpty)
            XCTAssertFalse(region.contains(view.bounds), "Moving one selected shape should keep the rest of the canvas clean")
        }
        for i in 0..<(profile ? 13 : 2) {
            let p = CGPoint(x: mark.boundingRect.midX, y: mark.boundingRect.midY)
            let direction = i.isMultiple(of: 2) ? 1.0 : -1.0
            let q = CGPoint(x: p.x + 12 * direction, y: p.y + 5 * direction)
            let r = CGPoint(x: p.x + 24 * direction, y: p.y + 10 * direction)
            let down = try event(.leftMouseDown, at: p), first = try event(.leftMouseDragged, at: q)
            let second = try event(.leftMouseDragged, at: r), up = try event(.leftMouseUp, at: r)
            view.pendingRects.removeAll(keepingCapacity: true)
            let checkDamage = !profile && i == 1
            let begin = ProcessInfo.processInfo.systemUptime
            view.mouseDown(with: down)
            if checkDamage { assertPartialRepaint(); frame() }
            view.mouseDragged(with: first)
            if checkDamage { assertPartialRepaint() }
            frame()
            let firstEnd = ProcessInfo.processInfo.systemUptime
            view.mouseDragged(with: second)
            if checkDamage { assertPartialRepaint() }
            frame()
            let secondEnd = ProcessInfo.processInfo.systemUptime
            if i == 0 || checkDamage {
                let rendered = Data(bytes: pointer, count: byteCount)
                XCTAssertTrue(rendered != original, "The drag should visibly change the screenshot")
                frame(full: true)
                XCTAssertTrue(rendered == Data(bytes: pointer, count: rendered.count),
                              "The damaged regions must reconstruct the same frame as a full repaint")
            }
            view.mouseUp(with: up)
            frame()
            XCTAssertNotEqual(mark.boundingRect.midX, p.x)
            if i > 0 {
                firstFrameTimes.append((firstEnd - begin) * 1000)
                subsequentFrameTimes.append((secondEnd - firstEnd) * 1000)
            }
        }
        if profile {
            let data = try XCTUnwrap(bitmap.bitmapData)
            let digest = SHA256.hash(data: Data(bytes: data, count: bitmap.bytesPerRow * bitmap.pixelsHigh))
            print(decorated ? "MACSHOT_DECORATED_MOVE_MS" : "MACSHOT_EDITOR_MOVE_MS", "first", firstFrameTimes.sorted()[firstFrameTimes.count / 2],
                  "drag", subsequentFrameTimes.sorted()[subsequentFrameTimes.count / 2], "render", digest)
        }
    }
}
