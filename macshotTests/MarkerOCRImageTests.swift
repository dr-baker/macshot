import AppKit
import XCTest

@MainActor
final class MarkerOCRImageTests: XCTestCase {
    // Use the original TIFF route as an independent reference for rounding,
    // representation choice, interpolation and the bytes sent to the OCR service.
    private func check(_ image: NSImage, bounds: CGRect, selection: CGRect,
                       file: StaticString = #filePath, line: UInt = #line) throws {
        let reference = NSImage(size: selection.size, flipped: false) { _ in
            let rect = CGRect(x: bounds.origin.x - selection.origin.x,
                              y: bounds.origin.y - selection.origin.y,
                              width: bounds.width, height: bounds.height)
            image.draw(in: rect, from: .zero, operation: .copy, fraction: 1)
            return true
        }
        let data = try XCTUnwrap(reference.tiffRepresentation)
        let expected = try XCTUnwrap(NSBitmapImageRep(data: data)?.cgImage)
        let result = try XCTUnwrap(MarkerToolHandler.makeOCRImage(image, drawnIn: bounds, selection: selection),
                                   file: file, line: line)
        XCTAssertEqual(result.width, expected.width, file: file, line: line)
        XCTAssertEqual(result.height, expected.height, file: file, line: line)
        XCTAssertEqual(result.colorSpace?.name, expected.colorSpace?.name, file: file, line: line)
        XCTAssertEqual(try XCTUnwrap(OCRServicePixels.pack(result)).data,
                       try XCTUnwrap(OCRServicePixels.pack(expected)).data, file: file, line: line)
    }

    func testShiftedRetinaImageAndClipping() throws {
        let image = ImageProbe.quadrantImage(width: 240, height: 160)
        image.size = CGSize(width: 120, height: 80)
        let bounds = CGRect(x: 800, y: 300, width: 120, height: 80)
        let ambient = try XCTUnwrap(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ambient.scaleBy(x: 2, y: 2)
        let outer = NSGraphicsContext(cgContext: ambient, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = outer
        for rect in [bounds, CGRect(x: 804, y: 327, width: 80, height: 50),
                     CGRect(x: 795, y: 296, width: 30, height: 27), bounds.offsetBy(dx: 150, dy: 0)] {
            try check(image, bounds: bounds, selection: rect)
            XCTAssertTrue(NSGraphicsContext.current === outer)
            XCTAssertEqual(ambient.ctm, CGAffineTransform(scaleX: 2, y: 2))
        }
        let shifted = bounds.offsetBy(dx: 1_000_000, dy: -2_000_000)
        try check(image, bounds: shifted, selection: shifted)
    }

    func testFractionalSelectionWithTranslucentDisplayP3Stripes() throws {
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try XCTUnwrap(CGContext(data: nil, width: 480, height: 360, bitsPerComponent: 8,
            bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try XCTUnwrap(CGColor(colorSpace: space, components: [0.8, 0.1, 0.9, 0.65])))
        for x in stride(from: 0, to: 480, by: 5) {
            context.fill(CGRect(x: x, y: 40, width: 3, height: 280))
        }
        let image = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: CGSize(width: 240, height: 180))
        let bounds = CGRect(origin: .zero, size: image.size)
        for width in [CGFloat(70).nextDown, 70, CGFloat(70).nextUp, 70.01, 0.001] {
            try check(image, bounds: bounds, selection: CGRect(x: 133.9, y: 17.49, width: width, height: 108.5))
        }
    }

    func testRepresentationChoiceAndEmptyDrawing() throws {
        let size = CGSize(width: 40, height: 30)
        let bounds = CGRect(origin: .zero, size: size)
        let image = NSImage(size: size)
        for scale in [1, 2] {
            let source = ImageProbe.solidImage(width: 40 * scale, height: 30 * scale,
                                               color: CGColor(gray: scale == 1 ? 0.2 : 0.8, alpha: 1))
            let rep = NSBitmapImageRep(cgImage: try XCTUnwrap(source.cgImage(forProposedRect: nil, context: nil, hints: nil)))
            rep.size = size
            image.addRepresentation(rep)
        }
        try check(image, bounds: bounds, selection: bounds)
        let empty = NSImage(size: size, flipped: false) { _ in false }
        try check(empty, bounds: bounds, selection: bounds)
    }

    func testTallSelectionAndLiveScrollDimensions() throws {
        let image = ImageProbe.quadrantImage(width: 16, height: 80_000)
        image.size = CGSize(width: 8, height: 40_000)
        let bounds = CGRect(origin: .zero, size: image.size)
        try check(image, bounds: bounds, selection: bounds)

        // Check sizing without allocating a 1.5 GB bitmap.
        let size = try XCTUnwrap(MarkerToolHandler.ocrPixelSize(for: CGSize(width: 3840, height: 100_000)))
        XCTAssertEqual(size.width, 3840)
        XCTAssertEqual(size.height, 100_000)
    }

    func testInvalidGeometry() {
        let image = ImageProbe.quadrantImage()
        let bounds = CGRect(origin: .zero, size: image.size)
        for rect in [CGRect.zero, CGRect(x: CGFloat.nan, y: 0, width: 1, height: 1),
                     CGRect(x: 0, y: 0, width: -1, height: 1),
                     CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 1)] {
            XCTAssertNil(MarkerToolHandler.makeOCRImage(image, drawnIn: bounds, selection: rect))
            XCTAssertNil(MarkerToolHandler.makeOCRImage(image, drawnIn: rect, selection: bounds))
        }
        for size in [CGSize(width: 32768, height: 32768), CGSize(width: 1e30, height: 1),
                     CGSize(width: 1e15, height: 1e15), CGSize(width: 1, height: CGFloat.nan)] {
            XCTAssertNil(MarkerToolHandler.ocrPixelSize(for: size))
        }
    }
}
