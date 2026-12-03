import AppKit
import XCTest

final class AreaCaptureTests: XCTestCase {
    func testRegionClipsToTheDisplayAndAlignsOutwardToPixels() throws {
        let display = CGRect(x: -80, y: 40, width: 80, height: 100)
        let selection = CGRect(x: -81, y: 44.3, width: 12.2, height: 5.4)
        let target = try XCTUnwrap(AreaCaptureTarget(displayID: 2, screenFrame: display, scale: 2, selection: selection))
        XCTAssertEqual(target.localRect, CGRect(x: 0, y: 4, width: 11.5, height: 6))
        XCTAssertEqual(ScreenCaptureGeometry.sourceRect(captureRect: target.globalRect, screenFrame: display),
                       CGRect(x: 0, y: 90, width: 11.5, height: 6))
        XCTAssertNil(AreaCaptureTarget(displayID: 2, screenFrame: display, scale: 2,
                                       selection: CGRect(x: 1, y: 1, width: 10, height: 10)))
    }

    func testFallbackPixelsKeepTheirDisplayPositionWhenRendered() throws {
        let display = CGRect(x: 0, y: 0, width: 12, height: 12)
        let target = try XCTUnwrap(AreaCaptureTarget(displayID: 1, screenFrame: display, scale: 2,
            selection: CGRect(x: 2, y: 7, width: 3, height: 2)))
        let slice = try solidImage(width: 6, height: 4, color: .red)
        let frame = try XCTUnwrap(AreaCaptureFrame(slice: slice, target: target, previous: nil))
        XCTAssertEqual(frame.image.width, 24)
        XCTAssertEqual(frame.image.height, 24)
        XCTAssertTrue(frame.covers(target))
        XCTAssertEqual(try rgba(frame.image, x: 4, y: 6), [255, 0, 0, 255])
        XCTAssertEqual(try rgba(frame.image, x: 9, y: 9), [255, 0, 0, 255])
        XCTAssertEqual(try rgba(frame.image, x: 4, y: 10), [0, 0, 0, 0])
        XCTAssertEqual(try rgba(frame.image, x: 10, y: 6), [0, 0, 0, 0])
    }

    func testEnlargementPreservesOriginalPixelsAndAddsOnlyTheNewCoverage() throws {
        let display = CGRect(x: 0, y: 0, width: 12, height: 12)
        func target(_ rect: CGRect) throws -> AreaCaptureTarget {
            try XCTUnwrap(AreaCaptureTarget(displayID: 1, screenFrame: display, scale: 1, selection: rect))
        }

        let first = try target(CGRect(x: 2, y: 5, width: 4, height: 3))
        let red = try solidImage(width: 4, height: 3, color: .red)
        let initial = try XCTUnwrap(AreaCaptureFrame(slice: red, target: first, previous: nil))
        let next = try target(CGRect(x: 4, y: 5, width: 4, height: 3))
        let blue = try solidImage(width: 4, height: 3, color: .blue)
        let expanded = try XCTUnwrap(AreaCaptureFrame(slice: blue, target: next, previous: initial))

        XCTAssertEqual(try rgba(expanded.image, x: 4, y: 5), [255, 0, 0, 255])
        XCTAssertEqual(try rgba(expanded.image, x: 6, y: 5), [0, 0, 255, 255])
        XCTAssertTrue(expanded.covers(try target(CGRect(x: 2, y: 5, width: 6, height: 3))))
        XCTAssertFalse(expanded.covers(try target(CGRect(x: 2, y: 4, width: 6, height: 4))))
        XCTAssertNil(AreaCaptureFrame(slice: red, target: try target(display), previous: expanded))
    }

    func testLegacyCaptureCropsIntegralPointBoundsToExactRetinaPixels() throws {
        let exact = CGRect(x: 100.5, y: 50.5, width: 200.5, height: 100.5)
        let rounded = exact.integral
        let image = try solidImage(width: 402, height: 202, color: .blue)
        let crop = try XCTUnwrap(AreaCapture.cropLegacyImage(image, globalRect: exact, in: rounded, scale: 2))
        XCTAssertEqual(crop.width, 401)
        XCTAssertEqual(crop.height, 201)
    }

    private func solidImage(width: Int, height: Int, color: NSColor) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try XCTUnwrap(color.usingColorSpace(.deviceRGB)).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func rgba(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return rgba
    }
}
