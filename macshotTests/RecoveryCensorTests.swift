import Cocoa
import XCTest

@MainActor
final class RecoveryCensorTests: XCTestCase {
    private func fixture(_ size: CGSize, scale: Int, clear: Bool = false) throws -> NSImage {
        let w = Int(size.width) * scale, h = Int(size.height) * scale
        let cg = try XCTUnwrap(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if !clear {
            cg.setFillColor(CGColor(gray: 1, alpha: 1))
            cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
            cg.setFillColor(CGColor(gray: 0, alpha: 1))
            for x in stride(from: 0, to: w, by: 5) {
                cg.fill(CGRect(x: x, y: 0, width: 2, height: h))
            }
        }
        return NSImage(cgImage: try XCTUnwrap(cg.makeImage()), size: size)
    }

    private func mark(_ rect: CGRect, mode: CensorMode, source: NSImage?, bounds: CGRect) -> Annotation {
        let a = Annotation(tool: .pixelate, startPoint: rect.origin, endPoint: CGPoint(x: rect.maxX, y: rect.maxY),
                           color: NSColor.red.withAlphaComponent(0.1), strokeWidth: 0)
        a.censorMode = mode
        a.sourceImage = source
        a.sourceImageBounds = bounds
        a.bakePixelate()
        return a
    }

    // Compare decoded save and copy PNGs without touching a pasteboard.
    private func bytes(_ image: NSImage) throws -> Data {
        let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let file = try XCTUnwrap(ImageEncoder.encodeWithCGImageDestination(cgImage: cg, type: "public.png", lossyQuality: nil))
        let copy = try XCTUnwrap(ImageEncoder.encodeClipboardPNG(cg))
        func decode(_ data: Data) throws -> Data {
            let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let pixels = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            XCTAssertEqual(pixels.width, cg.width)
            XCTAssertEqual(pixels.height, cg.height)
            let ctx = try XCTUnwrap(CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(pixels, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return Data(bytes: try XCTUnwrap(ctx.data), count: cg.width * cg.height * 4)
        }
        let result = try decode(file)
        XCTAssertEqual(result, try decode(copy))
        return result
    }

    func testBlurAndPixelateRasterizeOnlyOnceAtPointResolution() throws {
        let bounds = CGRect(x: -10.5, y: 30.25, width: 96, height: 80)
        let rect = CGRect(x: 2.25, y: 40.5, width: 51.25, height: 24.125)
        for mode in [CensorMode.blur, .pixelate] {
            var scales: [CGFloat] = []
            let source = NSImage(size: bounds.size, flipped: false) { _ in
                guard let context = NSGraphicsContext.current?.cgContext else { return false }
                scales.append(context.ctm.a)
                NSColor.red.setFill()
                CGRect(origin: .zero, size: bounds.size).fill()
                return true
            }
            let previous = NSGraphicsContext.current
            let image = try XCTUnwrap(mark(rect, mode: mode, source: source, bounds: bounds).bakedBlurNSImage)
            XCTAssertTrue(NSGraphicsContext.current === previous)
            XCTAssertEqual(scales, [1])
            XCTAssertEqual(image.size, rect.size)
            let cg = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(cg.width, mode == .blur ? 52 : 102)
            XCTAssertEqual(cg.height, mode == .blur ? 25 : 48)
            let bitmap = NSBitmapImageRep(cgImage: cg)
            let color = try XCTUnwrap(bitmap.colorAt(x: cg.width / 2, y: cg.height / 2)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(color.redComponent, 0.99)
            XCTAssertGreaterThan(color.alphaComponent, 0.99)
        }
    }

    func testShiftedExportAndReload() throws {
        let size = CGSize(width: 160, height: 84)
        for scale in [1, 2] {
            let tile = try fixture(size, scale: scale)
            let raw = try bytes(tile)
            for mode in [CensorMode.blur, .pixelate] {
                var reference: Data?
                for offset in [CGPoint.zero, CGPoint(x: 800, y: 300), CGPoint(x: -10, y: -8),
                               CGPoint(x: 30, y: 0), CGPoint(x: 90.5, y: 60.5)] {
                    if scale == 1 && offset.x == 90.5 { continue } // 1x selection snaps to whole pixels
                    let bounds = CGRect(origin: offset, size: size)
                    let view = EditorView()
                    view.screenshotImage = tile
                    view.applySelection(bounds)
                    let rect = bounds.insetBy(dx: 20, dy: 12)
                    let a = mark(rect, mode: mode, source: tile, bounds: bounds)
                    XCTAssertNotNil(a.bakedBlurNSImage)
                    view.annotations = [a]
                    let result = try bytes(XCTUnwrap(view.captureSelectedRegion()))
                    XCTAssertNotEqual(result, raw)
                    XCTAssertEqual(result, try bytes(XCTUnwrap(OverlayWindowController.captureRegion(in: view) { tile })))
                    // The effect must contain filtered pixels, not a black fallback.
                    let row = (20 * scale ..< 140 * scale).map { 4 * (42 * scale * 160 * scale + $0) }
                    XCTAssertTrue(row.contains { result[$0] > 0 && raw[$0] == 0 })
                    XCTAssertTrue(row.contains { result[$0] < 255 && raw[$0] == 255 })
                    // Freeze the bake and replace every pixel behind it.
                    let empty = try fixture(size, scale: scale, clear: true)
                    let frozen = try bytes(XCTUnwrap(OverlayWindowController.captureRegion(in: view) { empty }))
                    for y in 12 * scale ..< 72 * scale {
                        let left = 4 * (y * 160 * scale + 20 * scale)
                        let right = left + 4 * 120 * scale
                        XCTAssertEqual(result[left..<right], frozen[left..<right])
                    }
                    if let reference { XCTAssertEqual(result, reference, "\(mode) at \(offset)") }
                    else { reference = result }
                    let saved = try XCTUnwrap(AnnotationSerializer.encode([a]))
                    view.annotations = try XCTUnwrap(AnnotationSerializer.decode(saved, requireAll: true))
                    XCTAssertEqual(result, try bytes(XCTUnwrap(view.captureSelectedRegion())))
                    a.move(dx: 3, dy: 2)
                    a.bakePixelate()
                    view.annotations = [a]
                    XCTAssertNotEqual(result, try bytes(XCTUnwrap(view.captureSelectedRegion())))
                }
            }
        }
    }

    func testCrossScreenShapesRenderAboveCensors() throws {
        let selection = CGRect(x: -64, y: 300, width: 128, height: 64)
        let source = try fixture(selection.size, scale: 2)
        let view = EditorView()
        view.screenshotImage = source
        view.applySelection(selection)
        let shape = Annotation(tool: .filledRectangle, startPoint: CGPoint(x: -10, y: 320),
                               endPoint: CGPoint(x: 10, y: 340), color: .blue, strokeWidth: 0)
        let censor = mark(selection.insetBy(dx: 6, dy: 6), mode: .solid, source: nil, bounds: selection)
        view.annotations = [shape, censor]
        let result = try bytes(XCTUnwrap(OverlayWindowController.captureRegion(in: view) { source }))
        XCTAssertEqual(result, try bytes(XCTUnwrap(view.captureSelectedRegion())))
        let center = 4 * (64 * 256 + 128)
        XCTAssertEqual(Array(result[center ..< center + 4]), [0, 0, 255, 255])
        XCTAssertEqual(Array(result[center + 160 ..< center + 164]), [255, 0, 0, 255])
    }

    func testNarrowScrollMarksCanBakeBeyondSixteenThousandPoints() throws {
        let bounds = CGRect(x: 0, y: 0, width: 24, height: 16_393)
        let source = try fixture(bounds.size, scale: 1)
        for mode in [CensorMode.pixelate, .blur, .erase] {
            let rect = bounds.insetBy(dx: 4, dy: 4)
            let effect = mark(rect, mode: mode, source: source, bounds: bounds)
            XCTAssertEqual(effect.bakedBlurNSImage?.size, rect.size, "Failed to bake \(mode)")
        }
    }

    func testFailedOrTransparentBakeCoversEveryTouchedPixel() throws {
        let bounds = CGRect(x: 0, y: 0, width: 64, height: 32)
        for scale in [1, 2] {
            let clear = try fixture(bounds.size, scale: scale, clear: true)
            let view = EditorView()
            view.screenshotImage = clear
            view.applySelection(bounds)
            for mode in [CensorMode.pixelate, .blur, .erase, .solid] {
                for rect in [CGRect(x: -2, y: 2.25, width: 15.2, height: 21.5),
                             CGRect(x: 10.25, y: 3.25, width: 0.4, height: 17.1)] {
                    for source in [nil, clear] {
                        let a = mark(rect, mode: mode, source: source, bounds: bounds)
                        view.annotations = [a]
                        let output = try bytes(XCTUnwrap(view.captureSelectedRegion()))
                        let pixels = rect.applying(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale))).integral
                        var wrong = 0
                        for i in stride(from: 0, to: output.count, by: 4) {
                            let x = i / 4 % (64 * scale), y = 32 * scale - 1 - i / 4 / (64 * scale)
                            let covered = pixels.contains(CGPoint(x: x, y: y))
                            if output[i + 3] != (covered ? 255 : 0) { wrong += 1 }
                        }
                        XCTAssertEqual(wrong, 0, "\(mode) at \(rect), \(scale)x")
                    }
                }
            }
        }
    }

    func testCrossScreenAndOversizedFailures() throws {
        let bounds = CGRect(x: 800, y: 300, width: 64, height: 32)
        let tile = try fixture(bounds.size, scale: 2)
        let view = EditorView()
        view.screenshotImage = tile
        view.applySelection(bounds)
        XCTAssertTrue(OverlayWindowController.captureRegion(in: view) { tile } === tile)
        for mode in [CensorMode.blur, .pixelate, .erase] {
            let huge = CGRect(origin: bounds.origin, size: CGSize(width: 1e24, height: 1e24))
            let a = mark(huge, mode: mode, source: tile, bounds: bounds)
            XCTAssertNil(a.bakedBlurNSImage)
            view.annotations = [a]
            let image = try XCTUnwrap(OverlayWindowController.captureRegion(in: view) { tile })
            let output = try bytes(image)
            XCTAssertTrue(output.enumerated().allSatisfy { $0.element == ($0.offset % 4 == 3 ? 255 : 0) })
        }
    }

    func testSolidCoversOversizedAndFractionalCrossScreenMarksInColor() throws {
        for scale in [1, 2] {
            let size = CGSize(width: 64, height: 32)
            let raw = try fixture(size, scale: scale, clear: true)
            let view = EditorView()
            view.screenshotImage = raw
            let selection = CGRect(x: -35.25, y: 9.75, width: 64.4, height: 32.4)
            view.applySelection(selection)
            for width: CGFloat in [8, 1e24] {
                let rect = CGRect(x: selection.minX + 50, y: selection.minY + 6, width: width, height: 10)
                let a = mark(rect, mode: .solid, source: nil, bounds: selection)
                if width > 64 { XCTAssertNil(a.bakedBlurNSImage) }
                view.annotations = [a]
                let output = try bytes(XCTUnwrap(OverlayWindowController.captureRegion(in: view) { raw }))
                let end = width > 64 ? 64 : 58
                var wrong = 0
                for i in stride(from: 0, to: output.count, by: 4) {
                    let x = i / 4 % (64 * scale), y = 32 * scale - 1 - i / 4 / (64 * scale)
                    let covered = (50 * scale ..< end * scale).contains(x) && (6 * scale ..< 16 * scale).contains(y)
                    if output[i + 3] != (covered ? 255 : 0) || output[i] != output[i + 3] || output[i + 1] > 0 || output[i + 2] > 0 {
                        wrong += 1
                    }
                }
                XCTAssertEqual(wrong, 0)
            }
        }
    }

    func testOnlyActiveDragsUseTranslucentCensorPreviews() throws {
        for mode in [CensorMode.blur, .pixelate, .erase, .solid] {
            let a = Annotation(tool: .pixelate, startPoint: .zero, endPoint: CGPoint(x: 20, y: 20),
                               color: NSColor.red.withAlphaComponent(0.1), strokeWidth: 0)
            a.censorMode = mode
            let cg = try XCTUnwrap(CGContext(data: nil, width: 20, height: 20, bitsPerComponent: 8, bytesPerRow: 80,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            let context = NSGraphicsContext(cgContext: cg, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            a.draw(in: context, isCensorPreview: true)
            let data = try XCTUnwrap(cg.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertTrue((1...254).contains(data[843]))
            a.draw(in: context)
            XCTAssertEqual(data[843], 255)
        }
    }

    func testEraseAtPointResolutionIgnoresCoveredTileEdgeColumn() throws {
        let bounds = CGRect(x: -120, y: 40, width: 160, height: 90)
        let rect = CGRect(x: bounds.minX, y: bounds.minY + 20, width: 80, height: 32)
        let context = try XCTUnwrap(CGContext(data: nil, width: 160, height: 90, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        func erased() throws -> Data {
            let source = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: bounds.size)
            let a = mark(rect, mode: .erase, source: source, bounds: bounds)
            return try bytes(XCTUnwrap(a.bakedBlurNSImage))
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: bounds.size))
        let white = try erased()
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 20, width: 1, height: 32))
        XCTAssertEqual(try erased(), white)
    }

    func testPriorEraseDoesNotChangeFractionalFilterSamples() throws {
        let bounds = CGRect(x: 0, y: 0, width: 224, height: 128)
        let rect = CGRect(x: 20.4, y: 19.75, width: 183.62, height: 23.33)
        for mode in [CensorMode.blur, .pixelate] {
            let fresh = try fixture(bounds.size, scale: 2)
            let reused = try fixture(bounds.size, scale: 2)
            let erased = mark(bounds.insetBy(dx: 20, dy: 20), mode: .erase, source: reused, bounds: bounds)
            XCTAssertNotNil(erased.bakedBlurNSImage)
            let expected = mark(rect, mode: mode, source: fresh, bounds: bounds)
            let result = mark(rect, mode: mode, source: reused, bounds: bounds)
            XCTAssertEqual(try XCTUnwrap(result.toCodable().bakedBlurPNG),
                           try XCTUnwrap(expected.toCodable().bakedBlurPNG))
        }
    }

    func testOverlappingCensorsSurviveNudgeUndoAndEditableReloadOnP3() throws {
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 90)
        let p3 = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 400, height: 180, bitsPerComponent: 8,
            bytesPerRow: 0, space: p3, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [1, 0.2, 0, 1])))
        ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 180))
        ctx.setFillColor(try XCTUnwrap(CGColor(colorSpace: p3, components: [0, 0.9, 0.4, 1])))
        ctx.fill(CGRect(x: 200, y: 0, width: 200, height: 180))
        let source = NSImage(cgImage: try XCTUnwrap(ctx.makeImage()), size: bounds.size)
        let editor = EditorView(frame: bounds)
        defer { editor.reset() }
        editor.screenshotImage = source
        editor.applySelection(bounds, preparePixels: false)
        let modes: [CensorMode] = [.pixelate, .blur, .erase]
        let annotations = modes.enumerated().map { i, mode in
            mark(CGRect(x: 8 + i * 10, y: 20 + i * 8, width: 62, height: 28),
                 mode: mode, source: source, bounds: bounds)
        }
        editor.setAnnotations(annotations)
        func output() throws -> Data { try bytes(XCTUnwrap(editor.captureSelectedRegion())) }
        func bakes() throws -> [Data] {
            try editor.annotations.map { try bytes(XCTUnwrap($0.bakedBlurNSImage)) }
        }
        let before = try output()
        let left = try bakes()
        editor.selectAnnotations(annotations)
        editor.nudgeSelectedAnnotations(by: CGPoint(x: 100, y: 0))
        let moved = try output()
        let right = try bakes()
        for (a, b) in zip(left, right) { XCTAssertNotEqual(a, b) }
        editor.undo()
        XCTAssertEqual(try output(), before)
        editor.redo()
        XCTAssertEqual(try output(), moved)
        let data = try XCTUnwrap(AnnotationSerializer.encode(editor.annotations))
        editor.setAnnotations(try XCTUnwrap(AnnotationSerializer.decode(data, requireAll: true)))
        XCTAssertEqual(try bakes(), right)
        XCTAssertEqual(try output(), moved)
        editor.selectAnnotations(editor.annotations)
        editor.nudgeSelectedAnnotations(by: CGPoint(x: -100, y: 0))
        XCTAssertEqual(try bakes(), left)
        XCTAssertEqual(try output(), before)
    }
}
