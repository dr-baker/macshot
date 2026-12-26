import AppKit
import CoreImage
import QuartzCore
import XCTest

@MainActor
final class StitchAccordionTests: XCTestCase {
    func testEditableAccordionPixelsStayFlatInBothDirections() throws {
        for axis in [StitchAxis.horizontal, .vertical] {
            var document = try fixture(axis: axis, color: .white)
            let editable = try XCTUnwrap(StitchRenderer.render(document))
            document.style.visible = false
            let plain = try XCTUnwrap(StitchRenderer.render(document))
            XCTAssertEqual(bytes(editable), bytes(plain))
        }
    }

    func testRemovedPixelsNeverBecomeTheSeam() throws {
        for axis in [StitchAxis.horizontal, .vertical] {
            let image = ImageProbe.makeImage(width: 256, height: 256) { context in
                context.setFillColor(NSColor(white: 0.25, alpha: 1).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
                context.setFillColor(NSColor.red.cgColor)
                context.fill(axis == .horizontal ? CGRect(x: 0, y: 96, width: 256, height: 40)
                    : CGRect(x: 120, y: 0, width: 40, height: 256))
            }.cgImage(forProposedRect: nil, context: nil, hints: nil)!
            var doc = StitchDocument(pieces: [StitchPiece(image: image)])
            XCTAssertTrue(doc.collapse(axis: axis, from: 120, to: 160))
            doc.style.transition = .accordion
            let rendered = try XCTUnwrap(StitchRenderer.render(doc))
            let pixels = bytes(rendered)
            var coloredPixels = 0
            for offset in stride(from: 0, to: pixels.count, by: 4) {
                let red = pixels[offset], green = pixels[offset + 1], blue = pixels[offset + 2]
                if red != green || green != blue { coloredPixels += 1 }
            }
            XCTAssertEqual(coloredPixels, 0)
        }
    }

    func testHistoryRoundTripAndUndoPreserveAccordionSettings() throws {
        let original = try fixture(axis: .horizontal, color: .white)
        var edited = original
        edited.style.accordionWidth = 48
        edited.style.accordionPleats = 5
        edited.style.accordionPerspective = 22
        let encoded = try JSONEncoder().encode(XCTUnwrap(SavedStitchDocument(edited)))
        let saved = try JSONDecoder().decode(SavedStitchDocument.self, from: encoded)
        let restored = try XCTUnwrap(saved.restore())
        XCTAssertEqual(restored.style.transition, .accordion)
        XCTAssertEqual(restored.style.accordionWidth, 48)
        XCTAssertEqual(restored.style.accordionPleats, 5)
        XCTAssertEqual(restored.style.accordionPerspective, 22)
        XCTAssertEqual(bytes(try XCTUnwrap(StitchRenderer.render(restored))), bytes(try XCTUnwrap(StitchRenderer.render(edited))))
        let editor = ImageEditingView(frame: CGRect(x: 0, y: 0, width: 256, height: 240))
        editor.screenshotImage = NSImage(cgImage: try XCTUnwrap(StitchRenderer.render(original)), size: original.bounds.size)
        editor.applySelection(CGRect(origin: .zero, size: original.bounds.size))
        editor.installStitchDocument(original)
        XCTAssertTrue(editor.applyStitchDocument(edited))
        editor.undo()
        XCTAssertEqual(editor.stitchDocument?.style.accordionWidth, 30)
        XCTAssertEqual(editor.stitchDocument?.style.accordionPleats, 3)
        XCTAssertEqual(editor.stitchDocument?.style.accordionPerspective, 14)
        editor.redo()
        XCTAssertEqual(editor.stitchDocument?.style.accordionWidth, 48)
        XCTAssertEqual(editor.stitchDocument?.style.accordionPleats, 5)
        XCTAssertEqual(editor.stitchDocument?.style.accordionPerspective, 22)
    }

    func testSavedAccordionRejectsInvalidSettings() throws {
        let saved = try XCTUnwrap(SavedStitchDocument(fixture(axis: .horizontal, color: .white)))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        for (key, value) in [("accordionWidth", -1.0), ("accordionWidth", 81.0),
                             ("accordionPleats", 0.0), ("accordionPleats", 7.0), ("accordionPleats", 2.5),
                             ("accordionPerspective", -31.0), ("accordionPerspective", 31.0)] {
            var invalid = object
            invalid[key] = value
            let restored = try JSONDecoder().decode(SavedStitchDocument.self, from: JSONSerialization.data(withJSONObject: invalid))
            XCTAssertNil(restored.restore())
        }
    }

    func testModeSettingsAndPickerRemainReadable() throws {
        XCTAssertFalse(StitchTransition.accordion.usesBlur)
        XCTAssertFalse(StitchTransition.accordion.hasEditableColor)
        let picker = StitchSeamStylePicker(frame: CGRect(x: 0, y: 0, width: 344, height: StitchSeamStylePicker.preferredHeight))
        picker.layout()
        let buttons = picker.subviews.compactMap { $0 as? NSButton }
        XCTAssertEqual(buttons.count, 6)
        for button in buttons {
            XCTAssertTrue(picker.bounds.contains(button.frame))
            XCTAssertGreaterThanOrEqual(button.frame.width, 100)
        }
        for (index, a) in buttons.enumerated() {
            for b in buttons.dropFirst(index + 1) { XCTAssertTrue(a.frame.intersection(b.frame).isNull) }
        }
        let button = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "stitch.transition.accordion" })
        picker.selection = .accordion
        XCTAssertEqual(button.state, .on)
    }

    func testAnimationTransformsUseTheSamePerspectiveAsExportAtEveryKeyframe() throws {
        for axis in [StitchAxis.horizontal, .vertical] {
            var document = try fixture(axis: axis, color: .white)
            for index in document.pieces.indices { document.pieces[index].origin = CGPoint(x: document.pieces[index].origin.x - 17, y: document.pieces[index].origin.y + 23) }
            let size = CGSize(width: 420, height: 330)
            let source = try XCTUnwrap(StitchAccordionProjection.Source(document: document))
            let first = try XCTUnwrap(source.expandingProjection(progress: 0))
            let depth = try XCTUnwrap(first.faces.first).a.depth
            for progress in StitchAccordionAnimation.editorProgresses {
                let projection = try XCTUnwrap(source.expandingProjection(progress: progress))
                let output = projection.outputBounds
                let sx = size.width / output.width, sy = size.height / output.height
                for face in projection.faces {
                    let points = face.vertices.map { vertex in
                        let local = face.paperSample == nil ? vertex.source : vertex.rest
                        return CGPoint(x: local.x * sx, y: local.y * sy)
                    }
                    let rect = CGRect(x: points.map(\.x).min()!, y: points.map(\.y).min()!,
                                      width: points.map(\.x).max()! - points.map(\.x).min()!,
                                      height: points.map(\.y).max()! - points.map(\.y).min()!)
                    let transform = StitchAccordionCollapseView.transform(face: face, sourceRect: rect,
                        outputBounds: output, size: size, referenceDepth: depth)
                    for (point, vertex) in zip(points, face.vertices) {
                        let local = CGPoint(x: point.x - rect.minX, y: point.y - rect.minY)
                        let w = local.x * transform.m14 + local.y * transform.m24 + transform.m44
                        XCTAssertGreaterThan(w, 0)
                        let x = (local.x * transform.m11 + local.y * transform.m21 + transform.m41) / w
                        let y = (local.x * transform.m12 + local.y * transform.m22 + transform.m42) / w
                        XCTAssertEqual(x, (vertex.projected.x - output.minX) * sx, accuracy: 0.000001)
                        XCTAssertEqual(y, (vertex.projected.y - output.minY) * sy, accuracy: 0.000001)
                    }
                }
            }
        }
    }

    func testLayerAnimationDisplaysConnectedMeshSamplesAndDepthRanksOnOneTimeline() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion disables this animation")
        for axis in [StitchAxis.horizontal, .vertical] {
            let document = try fixture(axis: axis, color: .white)
            let texture = try XCTUnwrap(StitchRenderer.render(document))
            let source = try XCTUnwrap(StitchAccordionProjection.Source(document: document))
            let plans = try StitchAccordionAnimation.editorProgresses.map {
                try XCTUnwrap(source.expandingProjection(progress: $0))
            }
            let final = try XCTUnwrap(plans.last)
            let envelope = plans.reduce(CGRect.null) { $0.union($1.outputBounds) }
            let frame = CGRect(x: 45, y: 60, width: final.outputBounds.width * 0.8,
                height: final.outputBounds.height * 0.8)
            let effect = try XCTUnwrap(StitchAccordionCollapseView(texture: texture, document: document, frame: frame))
            effect.play { }
            defer { effect.layer?.sublayers?.forEach { $0.removeAllAnimations() } }
            let layers = try XCTUnwrap(effect.layer?.sublayers)
            let expectedTimes = StitchAccordionAnimation.editorKeyTimes.map { NSNumber(value: Double($0)) }
            let sx = effect.bounds.width / envelope.width, sy = effect.bounds.height / envelope.height
            var sharedPoints: [Int: [AnimationRestKey: CGPoint]] = [:]
            for layer in layers {
                let index = try XCTUnwrap(Int(try XCTUnwrap(layer.name).replacingOccurrences(of: "accordion.face.", with: "")))
                for key in ["transform", "opacity", "zPosition", "filters.paperLighting.inputRVector",
                            "filters.paperLighting.inputGVector", "filters.paperLighting.inputBVector"] {
                    let animation = try XCTUnwrap(layer.animation(forKey: key) as? CAKeyframeAnimation)
                    XCTAssertEqual(animation.calculationMode, .discrete)
                    XCTAssertEqual(animation.keyTimes, expectedTimes)
                    XCTAssertEqual(animation.duration, StitchAccordionAnimation.editorDuration)
                    XCTAssertNil(animation.timingFunctions,
                                 "Interpolation of independent face planes must not recreate disconnected motion")
                }
                let animation = try XCTUnwrap(layer.animation(forKey: "transform") as? CAKeyframeAnimation)
                let transforms = try XCTUnwrap(animation.values as? [NSValue])
                let depthAnimation = try XCTUnwrap(layer.animation(forKey: "zPosition") as? CAKeyframeAnimation)
                let ranks = try XCTUnwrap(depthAnimation.values as? [NSNumber])
                XCTAssertEqual(transforms.count, plans.count)
                let localPoints = final.faces[index].vertices.map { vertex in
                    let local = final.faces[index].paperSample == nil ? vertex.source : vertex.rest
                    return CGPoint(x: local.x * sx, y: local.y * sy)
                }
                let minX = localPoints.map(\.x).min()!, minY = localPoints.map(\.y).min()!
                for frameIndex in [0, 1, 10, 21, 32, plans.count - 1] {
                    let plan = plans[frameIndex]
                    let transform = transforms[frameIndex].caTransform3DValue
                    XCTAssertEqual(ranks[frameIndex].intValue, try XCTUnwrap(plan.drawingOrder.firstIndex(of: index)))
                    for (localPoint, vertex) in zip(localPoints, plan.faces[index].vertices) {
                        let maskBounds = try XCTUnwrap((layer.mask as? CAShapeLayer)?.path).boundingBoxOfPath
                        let local = CGPoint(x: localPoint.x - minX + maskBounds.minX, y: localPoint.y - minY + maskBounds.minY)
                        let w = local.x * transform.m14 + local.y * transform.m24 + transform.m44
                        let projected = CGPoint(
                            x: (local.x * transform.m11 + local.y * transform.m21 + transform.m41) / w,
                            y: (local.x * transform.m12 + local.y * transform.m22 + transform.m42) / w)
                        XCTAssertEqual(projected.x, (vertex.projected.x - envelope.minX) * sx, accuracy: 0.000001)
                        XCTAssertEqual(projected.y, (vertex.projected.y - envelope.minY) * sy, accuracy: 0.000001)
                        let key = AnimationRestKey(vertex.rest)
                        if let previous = sharedPoints[frameIndex]?[key] {
                            XCTAssertEqual(projected.x, previous.x, accuracy: 0.000001)
                            XCTAssertEqual(projected.y, previous.y, accuracy: 0.000001)
                        }
                        sharedPoints[frameIndex, default: [:]][key] = projected
                    }
                }
                XCTAssertEqual(layer.zPosition, CGFloat(try XCTUnwrap(final.drawingOrder.firstIndex(of: index))))
            }
        }
    }

    private struct AnimationRestKey: Hashable {
        let x: CGFloat
        let y: CGFloat
        init(_ point: CGPoint) { x = point.x; y = point.y }
    }

    func testFoldedPreviewSwitchesToFlatEditingWithoutChangingPixelsOrKeyboardOwnership() throws {
        let document = try fixture(axis: .horizontal, color: .white)
        let editor = ImageEditingView(frame: CGRect(origin: .zero, size: document.bounds.size))
        let window = NSWindow(contentRect: editor.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = editor
        defer { window.close() }
        editor.screenshotImage = NSImage(cgImage: try XCTUnwrap(StitchRenderer.render(document)), size: document.bounds.size)
        editor.applySelection(editor.bounds)
        editor.installStitchDocument(document)
        let controller = StitchEditorController(document: document, window: window)
        controller.attach(to: editor)
        defer { controller.suspend() }
        let paper = try XCTUnwrap(editor.subviews.compactMap { $0 as? StitchPaperPreviewView }.first)
        let canvas = try XCTUnwrap(editor.subviews.compactMap { $0 as? StitchCanvasView }.first)
        let original = bytes(try XCTUnwrap(editor.screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        XCTAssertTrue(editor.stitchPreviewEnabled)
        XCTAssertFalse(paper.isHidden)
        XCTAssertTrue(canvas.isHidden)
        controller.focus()
        XCTAssertTrue(window.firstResponder === editor)
        paper.onEdit?()
        XCTAssertFalse(editor.stitchPreviewEnabled)
        XCTAssertTrue(paper.isHidden)
        XCTAssertFalse(canvas.isHidden)
        XCTAssertTrue(window.firstResponder === canvas)
        editor.stitchPreviewEnabled = true
        XCTAssertTrue(window.firstResponder === editor, "Hiding the canvas must transfer command ownership first")
        XCTAssertEqual(bytes(try XCTUnwrap(editor.screenshotImage?.cgImage(forProposedRect: nil, context: nil, hints: nil))), original)
    }

    func testAnimationDoesNotTakeInputAndRejectsOversizedTextures() throws {
        let document = try fixture(axis: .vertical, color: .white)
        let texture = try XCTUnwrap(StitchRenderer.render(document))
        let oversized = try XCTUnwrap(ImageProbe.solidImage(width: 1601, height: 100)
            .cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertNil(StitchAccordionCollapseView(texture: oversized, document: document, frame: document.bounds))
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            XCTAssertNil(StitchAccordionCollapseView(texture: texture, document: document, frame: document.bounds))
            return
        }
        let effect = try XCTUnwrap(StitchAccordionCollapseView(texture: texture, document: document, frame: document.bounds))
        XCTAssertNil(effect.hitTest(CGPoint(x: 40, y: 40)))
        XCTAssertFalse(effect.acceptsFirstResponder)
        XCTAssertTrue(effect.isFlipped)
        effect.play { }
        let projection = try XCTUnwrap(StitchAccordionProjection(document: document))
        let faces = try XCTUnwrap(effect.layer?.sublayers)
        XCTAssertEqual(faces.count, projection.faces.count)
        XCTAssertTrue(faces.allSatisfy { $0.mask != nil && $0.animation(forKey: "transform") != nil })
        effect.layer?.sublayers?.forEach { $0.removeAllAnimations() }
    }

    func testAnimatedLightingMultipliesDarkPixelsAndPreservesSourceAlpha() throws {
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, "Reduce Motion disables this animation")
        let source = ImageProbe.solidImage(width: 12, height: 12,
            color: NSColor(srgbRed: 0.12, green: 0.2, blue: 0.3, alpha: 0.5).cgColor)
        let pixels = try XCTUnwrap(source.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let before = bytes(pixels)
        let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])
        for axis in [StitchAxis.horizontal, .vertical] {
            let document = try fixture(axis: axis, color: .white)
            let effect = try XCTUnwrap(StitchAccordionCollapseView(texture: pixels, document: document, frame: document.bounds))
            effect.play { }
            let projection = try XCTUnwrap(StitchAccordionProjection(document: document))
            for layer in try XCTUnwrap(effect.layer?.sublayers) {
                let index = try XCTUnwrap(Int(try XCTUnwrap(layer.name).replacingOccurrences(of: "accordion.face.", with: "")))
                let filter = try XCTUnwrap((layer.filters?.first as? CIFilter)?.copy() as? CIFilter)
                XCTAssertNotNil(layer.animation(forKey: "filters.paperLighting.inputRVector"))
                filter.setValue(CIImage(cgImage: pixels), forKey: kCIInputImageKey)
                let lit = try XCTUnwrap(context.createCGImage(try XCTUnwrap(filter.outputImage), from: CGRect(x: 0, y: 0, width: 12, height: 12)))
                let after = bytes(lit)
                for channel in 0..<3 {
                    XCTAssertEqual(CGFloat(after[channel]), min(CGFloat(before[3]), CGFloat(before[channel]) * projection.faces[index].shade), accuracy: 1)
                }
                XCTAssertEqual(after[3], before[3], "Lighting must preserve translucent source pixels")
            }
            effect.layer?.sublayers?.forEach { $0.removeAllAnimations() }
        }
    }

    func testPreviewMarginsDoNotMoveTheEditableDocumentAndRestoreOnExit() throws {
        let document = try fixture(axis: .horizontal, color: .white)
        let editor = EditorView(frame: CGRect(origin: .zero, size: document.bounds.size))
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 120, height: 100))
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 84, right: 50)
        scroll.contentView = CenteringClipView(frame: scroll.bounds)
        scroll.documentView = editor
        let window = NSWindow(contentRect: scroll.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.close() }
        editor.screenshotImage = NSImage(cgImage: try XCTUnwrap(StitchRenderer.render(document)), size: document.bounds.size)
        editor.applySelection(editor.bounds)
        editor.installStitchDocument(document)
        editor.beautifyEnabled = true
        editor.beautifyPadding = 32
        let originalFrame = editor.frame, originalBounds = editor.bounds, originalSelection = editor.selectionRect
        let controller = StitchEditorController(document: document, window: window)
        controller.attach(to: editor)
        defer { controller.suspend() }
        let projection = try XCTUnwrap(StitchAccordionProjection(document: document))
        let frame = StitchEditorController.paperOutputFrame(projection: projection,
            selection: originalSelection, isFlipped: editor.isFlipped).insetBy(dx: -12, dy: -12)
        XCTAssertEqual(editor.stitchPaperPresentationFrame, frame)
        XCTAssertEqual(scroll.contentInsets.top, max(0, frame.maxY - originalSelection.maxY))
        XCTAssertEqual(scroll.contentInsets.left, max(0, originalSelection.minX - frame.minX))
        XCTAssertEqual(scroll.contentInsets.bottom, 84 + max(0, originalSelection.minY - frame.minY))
        XCTAssertEqual(scroll.contentInsets.right, 50 + max(0, frame.maxX - originalSelection.maxX))
        XCTAssertEqual(editor.frame, originalFrame)
        XCTAssertEqual(editor.bounds, originalBounds)
        XCTAssertEqual(editor.selectionRect, originalSelection)
        editor.beautifyPadding = 48
        controller.annotationPreview = nil // The host refreshes presentation after a Background change.
        XCTAssertEqual(editor.stitchPaperPresentationFrame, frame, "Folded paper uses background choice without Beautify frame padding")
        editor.stitchPreviewEnabled = false
        XCTAssertEqual(scroll.contentInsets.top, 0)
        XCTAssertEqual(scroll.contentInsets.left, 0)
        XCTAssertEqual(scroll.contentInsets.bottom, 84)
        XCTAssertEqual(scroll.contentInsets.right, 50)
        XCTAssertNil(editor.stitchPaperPresentationFrame)
    }

    private func fixture(axis: StitchAxis, color: NSColor) throws -> StitchDocument {
        let image = try XCTUnwrap(ImageProbe.makeImage(width: 256, height: 256) { context in
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        }.cgImage(forProposedRect: nil, context: nil, hints: nil))
        var doc = StitchDocument(pieces: [StitchPiece(image: image)], background: .transparent)
        XCTAssertTrue(doc.collapse(axis: axis, from: 120, to: 136))
        doc.style.transition = .accordion
        return doc
    }

    private func bytes(_ image: CGImage) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        bytes.withUnsafeMutableBytes { data in
            let context = CGContext(data: data.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
