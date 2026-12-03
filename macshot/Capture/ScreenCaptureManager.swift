import Cocoa
import ScreenCaptureKit

struct ScreenCapture {
    let screen: NSScreen
    let image: CGImage
}

nonisolated enum ScreenCaptureGeometry {
    struct PixelSize: Equatable {
        let width: Int
        let height: Int
    }

    static func pixelSize(pointSize: CGSize, scale: CGFloat) -> PixelSize? {
        guard pointSize.width.isFinite, pointSize.width > 0,
              pointSize.height.isFinite, pointSize.height > 0,
              scale.isFinite, scale > 0 else { return nil }
        let width = (pointSize.width * scale).rounded()
        let height = (pointSize.height * scale).rounded()
        guard width.isFinite, height.isFinite, width >= 1, height >= 1,
              width < CGFloat(Int.max), height < CGFloat(Int.max) else { return nil }
        return PixelSize(width: Int(width), height: Int(height))
    }

    /// ScreenCaptureKit crops use display-local points with the origin at the top left.
    static func sourceRect(captureRect: CGRect, screenFrame: CGRect) -> CGRect? {
        guard valid(captureRect), valid(screenFrame), screenFrame.contains(captureRect) else { return nil }
        return CGRect(x: captureRect.minX - screenFrame.minX,
                      y: screenFrame.maxY - captureRect.maxY,
                      width: captureRect.width, height: captureRect.height)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isNull && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0
            && rect.maxX.isFinite && rect.maxY.isFinite
    }
}

nonisolated enum ScreenCaptureCoverage {
    static func missingDisplayIDs(expected: [CGDirectDisplayID], captured: [CGDirectDisplayID]) -> [CGDirectDisplayID] {
        let capturedIDs = Set(captured)
        return expected.filter { !capturedIDs.contains($0) }
    }

    static func isComplete(expected: [CGDirectDisplayID], captured: [CGDirectDisplayID]) -> Bool {
        !expected.isEmpty && missingDisplayIDs(expected: expected, captured: captured).isEmpty
    }
}

class ScreenCaptureManager {

    struct ImmediateCaptureContext {
        let screens: [NSScreen]
        let screenFrames: [CGRect]
        let mouseLocation: NSPoint
        let cursor: CursorCapture?
    }

    nonisolated struct CursorCapture: Sendable {
        let image: CGImage
        let size: NSSize
        let hotSpot: NSPoint
    }

    // MARK: - SCShareableContent cache

    /// Cached shareable content to avoid repeated (slow) enumeration.
    private static var cachedContent: SCShareableContent?
    private static var cachedContentTime: Date = .distantPast
    /// Cache is valid for 2 seconds — long enough to survive the hotkey→capture gap,
    /// short enough that display changes are picked up.
    private static let cacheTTL: TimeInterval = 2.0

    /// Fetch shareable content, using a short-lived cache to avoid redundant enumeration.
    private static func shareableContent() async throws -> SCShareableContent {
        if let cached = cachedContent, Date().timeIntervalSince(cachedContentTime) < cacheTTL {
            return cached
        }
        let content = try await SCShareableContent.excludingDesktopWindows(
            true, onScreenWindowsOnly: true)
        cachedContent = content
        cachedContentTime = Date()
        return content
    }

    /// Pre-warm the shareable content cache so the next capture is instant.
    /// Call this when the menu bar opens or a hotkey is pressed — before the actual capture starts.
    static func prewarm() {
        Task {
            _ = try? await shareableContent()
        }
    }

    /// Synchronous WindowServer snapshot used by global hotkeys before macshot
    /// activates. This preserves transient UI such as menu extras, app menus,
    /// Raycast/Spotlight-style panels, and other windows that disappear as soon
    /// as focus changes.
    static func makeImmediateCaptureContext(screens: [NSScreen], cursorOverride: NSCursor? = nil) -> ImmediateCaptureContext {
        let mouseLocation = NSEvent.mouseLocation
        let includeCursor = UserDefaults.standard.bool(forKey: "captureCursor")
        let cursor: CursorCapture?
        if includeCursor {
            let current = cursorOverride ?? NSCursor.current
            let image = current.image
            if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                cursor = CursorCapture(image: cgImage, size: image.size, hotSpot: current.hotSpot)
            } else {
                cursor = nil
            }
        } else {
            cursor = nil
        }

        return ImmediateCaptureContext(
            screens: screens,
            screenFrames: screens.map(\.frame),
            mouseLocation: mouseLocation,
            cursor: cursor)
    }

    #if !LOCAL_DEV
    static func captureAllScreensImmediately(
        context: ImmediateCaptureContext,
        screens: [NSScreen],
        deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)? = nil
    ) async -> [ScreenCapture] {
        let targets = zip(context.screens, context.screenFrames).filter { screens.contains($0.0) }
        guard !targets.isEmpty else { return [] }
        timing?("captureAllScreensImmediately screens=\(targets.count)")
        let frames = targets.map(\.1)
        let primaryHeight = context.screenFrames.first?.height ?? 0
        let mouseLocation = context.mouseLocation
        let cursor = context.cursor
        let result = await DesktopCaptureRequests.shared.run(.legacyDesktop, until: deadline) { finish in
            finish(captureLegacyDesktop(frames: frames, primaryHeight: primaryHeight, cursor: cursor, mouseLocation: mouseLocation,
                deadline: deadline, timing: timing))
        }
        if let reason = result.unavailableReason { timing?("legacy desktop capture \(reason)") }
        guard let images = result.value else { return [] }
        return zip(targets, images).compactMap { target, image in
            image.map { ScreenCapture(screen: target.0, image: $0) }
        }
    }

    nonisolated private static func captureLegacyDesktop(
        frames: [CGRect],
        primaryHeight: CGFloat,
        cursor: CursorCapture?,
        mouseLocation: NSPoint,
        deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)?
    ) -> [CGImage?] {
        return frames.enumerated().map { index, frame in
            guard DispatchTime.now() < deadline else { return nil }
            let cgRect = CGRect(
                x: frame.origin.x,
                y: primaryHeight - frame.origin.y - frame.height,
                width: frame.width,
                height: frame.height)
            timing?("CGWindowListCreateImage begin screen=\(index)")
            guard
                let image = CGWindowListCreateImage(
                    cgRect, .optionAll, kCGNullWindowID, .bestResolution
                )
            else {
                timing?("CGWindowListCreateImage failed screen=\(index)")
                return nil
            }
            timing?("CGWindowListCreateImage end screen=\(index) pixels=\(image.width)x\(image.height)")
            if let cursor {
                timing?("draw cursor begin screen=\(index)")
                let finalImage = imageByDrawingCursor(
                    cursor, onto: image, screenFrame: frame, mouseLocation: mouseLocation)
                timing?("draw cursor end screen=\(index)")
                return finalImage
            }
            return image
        }
    }
    #endif

    /// SCScreenshotManager-based immediate capture (macOS 14+). Unlike
    /// `captureAllScreensImmediately` (which uses CGWindowListCreateImage and
    /// cannot exclude the WindowServer-composited cursor — notably the enlarged
    /// shake-to-find / accessibility pointer), SCK never paints the cursor when
    /// `showsCursor` is false, so the "Capture mouse cursor" toggle is honored
    /// for the enlarged cursor too.
    ///
    /// On macOS 26+, first uses the rect-based screenshot API. That avoids
    /// enumerating SCShareableContent in the hot path, while still freezing
    /// trigger-time pixels before the overlay is ordered front. If that fails,
    /// falls back to the older content-filter path, which fetches fresh
    /// shareable content so transient UI present at hotkey time — open menus,
    /// Spotlight/Raycast panels — is in the window list and gets captured.
    /// Returns nil if the supported capture paths cannot cover every display.
    /// Normal and offline builds can then use their legacy synchronous fallback.
    @available(macOS 14.0, *)
    static func captureAllScreensImmediatelySCK(
        screens: [NSScreen],
        priorityScreen: NSScreen? = nil,
        deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)? = nil,
        onCapture: ((ScreenCapture) -> Void)? = nil
    ) async -> [ScreenCapture]? {
        let showsCursor = UserDefaults.standard.bool(forKey: "captureCursor")
        #if LOCAL_DEV
        return await captureAllScreensImmediatelySCKModern(
            screens: screens, showsCursor: showsCursor, priorityScreen: priorityScreen, deadline: deadline,
            timing: timing, onCapture: onCapture)
        #else
        if #available(macOS 26.0, *) {
            return await captureAllScreensImmediatelySCKModern(
                screens: screens, showsCursor: showsCursor, priorityScreen: priorityScreen, deadline: deadline,
                timing: timing, onCapture: onCapture)
        }

        timing?("SCK immediate: shareable content begin")
        guard
            let content = await captureShareableContent(until: deadline, timing: timing)
        else {
            timing?("SCK immediate: shareable content failed — fallback")
            return nil
        }
        timing?("SCK immediate: shareable content end displays=\(content.displays.count) windows=\(content.windows.count)")

        var pairs: [(SCDisplay, NSScreen)] = []
        for display in content.displays {
            if let screen = screens.first(where: { nsScreen in
                let screenNumber =
                    nsScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                    as? CGDirectDisplayID
                return screenNumber == display.displayID
            }) {
                pairs.append((display, screen))
            }
        }
        guard !pairs.isEmpty else {
            timing?("SCK immediate: no display-screen pairs — fallback")
            return nil
        }

        let captures = await withTaskGroup(
            of: ScreenCapture?.self, returning: [ScreenCapture].self
        ) { group in
            for (index, pair) in pairs.enumerated() {
                let (display, screen) = pair
                group.addTask {
                    // Capture the whole display, excluding nothing: transient UI
                    // must be preserved. The cursor is controlled by showsCursor,
                    // not by the window list.
                    let filter = SCContentFilter(display: display, excludingWindows: [])
                    let config = SCStreamConfiguration()
                    let scale = Int(screen.backingScaleFactor)
                    config.width = display.width * scale
                    config.height = display.height * scale
                    config.showsCursor = showsCursor
                    config.captureResolution = .best
                    timing?("SCK immediate capture begin display=\(index)")
                    guard
                        let image = await captureFilteredDisplay(display.displayID,
                            filter: filter, configuration: config, until: deadline, timing: timing)
                    else {
                        timing?("SCK immediate capture failed display=\(index)")
                        return nil
                    }
                    timing?("SCK immediate capture end display=\(index) pixels=\(image.width)x\(image.height)")
                    return ScreenCapture(screen: screen, image: image)
                }
            }
            var results: [ScreenCapture] = []
            for await capture in group { if let capture = capture { results.append(capture) } }
            return results
        }

        // If SCK couldn't produce an image for every display, fall back rather
        // than show a partial capture.
        guard captures.count == pairs.count else {
            timing?("SCK immediate: partial captures \(captures.count)/\(pairs.count) — fallback")
            return nil
        }
        return captures
        #endif
    }

    @available(macOS 26.0, *)
    private static func captureAllScreensImmediatelySCKModern(
        screens: [NSScreen],
        showsCursor: Bool,
        priorityScreen: NSScreen?,
        deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)?,
        onCapture: ((ScreenCapture) -> Void)?
    ) async -> [ScreenCapture]? {
        guard let primaryScreen = screens.first else { return nil }
        var screens = screens
        if let priorityScreen, let index = screens.firstIndex(where: { $0 === priorityScreen }), index > 0 {
            let screen = screens.remove(at: index)
            screens.insert(screen, at: 0)
        }
        let expectedIDs = screens.compactMap(displayID)
        guard expectedIDs.count == screens.count else { return nil }

        // Preserve completed rect captures. Their overlays may already be on screen.
        let rectCaptures = await captureAllScreensImmediatelySCKRect(
            showsCursor: showsCursor, deadline: deadline, timing: timing, onCapture: onCapture,
            screens: screens, primaryHeight: primaryScreen.frame.maxY)
        guard !Task.isCancelled else { return nil }
        let capturedIDs = rectCaptures.compactMap { displayID($0.screen) }
        let missingIDs = Set(ScreenCaptureCoverage.missingDisplayIDs(expected: expectedIDs, captured: capturedIDs))
        guard !missingIDs.isEmpty else { return rectCaptures }

        timing?("SCK immediate fallback: shareable content begin missing=\(missingIDs.count)")
        guard let content = await captureShareableContent(until: deadline, timing: timing) else {
            timing?("SCK immediate fallback: shareable content failed")
            return nil
        }
        guard !Task.isCancelled else { return nil }
        let overlayIDs: [CGWindowID] = await MainActor.run {
            NSApp.windows.compactMap { window in
                guard window is OverlayWindow, window.isVisible else { return nil }
                return CGWindowID(exactly: window.windowNumber)
            }
        }
        let excludedWindows = content.windows.filter { overlayIDs.contains($0.windowID) }
        guard Set(overlayIDs).isSubset(of: Set(excludedWindows.map(\.windowID))) else {
            timing?("SCK immediate fallback: visible overlays could not be excluded")
            return nil
        }

        let pairs: [(SCDisplay, NSScreen)] = screens.compactMap { screen in
            guard let id = displayID(screen), missingIDs.contains(id),
                  let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
            return (display, screen)
        }
        guard pairs.count == missingIDs.count else {
            timing?("SCK immediate fallback: missing displays are no longer available")
            return nil
        }

        var captures = rectCaptures
        for (display, screen) in pairs {
            guard !Task.isCancelled, DispatchTime.now() < deadline else { break }
            guard let size = ScreenCaptureGeometry.pixelSize(pointSize: screen.frame.size, scale: screen.backingScaleFactor) else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let config = SCStreamConfiguration()
            config.width = size.width
            config.height = size.height
            config.showsCursor = showsCursor
            config.captureResolution = .best
            timing?("SCK immediate fallback capture begin display=\(display.displayID)")
            guard let image = await captureFilteredDisplay(display.displayID,
                filter: filter, configuration: config, until: deadline, timing: timing),
                image.width == size.width, image.height == size.height,
                !isUnderPaintedCapture(image) else {
                timing?("SCK immediate fallback capture failed display=\(display.displayID)")
                continue
            }
            guard !Task.isCancelled else { break }
            let capture = ScreenCapture(screen: screen, image: image)
            captures.append(capture)
            timing?("SCK immediate fallback capture end display=\(display.displayID) pixels=\(image.width)x\(image.height)")
            onCapture?(capture)
        }
        guard ScreenCaptureCoverage.isComplete(expected: expectedIDs, captured: captures.compactMap { displayID($0.screen) }) else {
            timing?("SCK immediate fallback: incomplete captures \(captures.count)/\(screens.count)")
            return nil
        }
        return captures
    }

    private static func displayID(_ screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    @available(macOS 26.0, *)
    private static func captureAllScreensImmediatelySCKRect(
        showsCursor: Bool,
        deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)? = nil,
        onCapture: ((ScreenCapture) -> Void)? = nil,
        screens: [NSScreen],
        primaryHeight: CGFloat
    ) async -> [ScreenCapture] {
        timing?("SCK rect immediate: begin screens=\(screens.count)")
        // SCScreenshotManager.captureScreenshot(rect:) takes CoreGraphics display
        // space: origin at the TOP-left of the primary display, y down. NSScreen
        // frames are AppKit space: origin at the BOTTOM-left of the primary, y up.
        // The two only coincide for the primary display — non-primary screens
        // captured with the raw AppKit frame come back vertically shifted with a
        // black stripe where the rect fell off the display (#291, #294).
        // NOTE: capture displays SEQUENTIALLY, not concurrently.
        // On macOS 26 replayd serialises concurrent SCScreenshotManager requests
        // anyway, and charges ~1.3s per queued request instead of ~380ms. On a
        // 4-display Mac that is 3.9s concurrent vs 1.5s sequential (2.5x).
        // Capture the cursor's display first and hand each capture back through
        // onCapture the moment it lands, so the overlay on the display the user
        // is looking at goes interactive after ONE capture, not after all of them.
        var captures: [ScreenCapture] = []
        for (index, screen) in screens.enumerated() {
            guard !Task.isCancelled else { break }
            let appKitFrame = screen.frame
            let rect = CGRect(
                x: appKitFrame.origin.x,
                y: primaryHeight - appKitFrame.maxY,
                width: appKitFrame.width,
                height: appKitFrame.height)
            let width = Int(rect.width * screen.backingScaleFactor)
            let height = Int(rect.height * screen.backingScaleFactor)
            timing?("SCK rect capture begin screen=\(index) rect=\(Int(rect.origin.x)),\(Int(rect.origin.y)) \(Int(rect.width))x\(Int(rect.height))")
            let rectDeadline = DesktopCaptureRequests.rectangleDeadline(within: deadline)
            var image: CGImage?
            if screens.count == 1, !showsCursor {
                let attempt = await DesktopCaptureRequests.shared.run(.desktopRectangle, until: rectDeadline) {
                    (finish: @escaping @Sendable (CGImage?) -> Void) in
                    SCScreenshotManager.captureImage(in: rect) { image, error in
                        finish(error == nil ? image : nil)
                    }
                }
                if let reason = attempt.unavailableReason {
                    timing?("SCK rect capture \(reason) screen=\(index) — trying content filter")
                    break
                }
                if let snapshot = attempt.value ?? nil,
                   snapshot.width == width, snapshot.height == height,
                   snapshot.bitsPerComponent == 8, snapshot.colorSpace?.model == .rgb,
                   !isUnderPaintedCapture(snapshot) {
                    image = snapshot
                }
            }
            if image == nil {
                let attempt = await DesktopCaptureRequests.shared.run(.desktopRectangle, until: rectDeadline) {
                    (finish: @escaping @Sendable ((image: CGImage?, error: Error?)) -> Void) in
                    let config = SCScreenshotConfiguration()
                    config.width = width
                    config.height = height
                    config.showsCursor = showsCursor
                    config.ignoreShadows = false
                    config.displayIntent = .local
                    config.dynamicRange = .sdr
                    SCScreenshotManager.captureScreenshot(rect: rect, configuration: config) { output, error in
                        finish((output?.sdrImage ?? output?.hdrImage, error))
                    }
                }
                if let reason = attempt.unavailableReason {
                    timing?("SCK configured rect capture \(reason) screen=\(index) — trying content filter")
                    break
                }
                guard
                    let result = attempt.value,
                    result.error == nil,
                    let configuredImage = result.image
                else {
                    let reason = attempt.value?.error?.localizedDescription ?? "no image returned"
                    timing?("SCK rect capture failed screen=\(index) error=\(reason)")
                    continue
                }
                // Some Retina setups return a full-size buffer painted only in its top-left.
                // Let the content-filter fallback retry that display.
                guard !isUnderPaintedCapture(configuredImage) else {
                    timing?("SCK rect capture under-painted screen=\(index), fallback")
                    continue
                }
                image = configuredImage
            }
            guard !Task.isCancelled else { break }
            guard let image else { continue }
            timing?("SCK rect capture end screen=\(index) pixels=\(image.width)x\(image.height)")
            let capture = ScreenCapture(screen: screen, image: image)
            captures.append(capture)
            onCapture?(capture)
        }
        timing?("SCK rect immediate: end")
        return captures
    }

    /// True when a display capture has transparent pixels in its top-right,
    /// bottom-left and bottom-right corners and inside its bottom-right
    /// quadrant. A display is opaque everywhere, so this means the buffer is
    /// larger than what was painted into it. The quadrant probe keeps a
    /// display whose corners alone come back clear (rounded corners) from
    /// being sent down the slower fallback on every capture.
    /// Reads four pixels, not the whole buffer.
    nonisolated static func isUnderPaintedCapture(_ image: CGImage) -> Bool {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return true }
        let probes = [(width - 1, 0), (0, height - 1), (width - 1, height - 1),
                      (width * 3 / 4, height * 3 / 4)]
        return probes.allSatisfy { alpha(of: image, x: $0.0, y: $0.1) == 0 }
    }

    /// Alpha of one pixel, `y` counted from the top. Nil if it can't be read.
    nonisolated private static func alpha(of image: CGImage, x: Int, y: Int) -> UInt8? {
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        return drawn ? rgba[3] : nil
    }

    @available(macOS 14.0, *)
    nonisolated private static func captureShareableContent(
        until deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)?
    ) async -> SCShareableContent? {
        let result = await DesktopCaptureRequests.shared.run(.shareableContent, until: deadline) {
            (finish: @escaping @Sendable (SCShareableContent?) -> Void) in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
                finish(error == nil ? content : nil)
            }
        }
        if let reason = result.unavailableReason { timing?("SCK shareable content \(reason)") }
        return result.value ?? nil
    }

    @available(macOS 14.0, *)
    nonisolated private static func captureFilteredDisplay(
        _ displayID: CGDirectDisplayID,
        filter: SCContentFilter,
        configuration: SCStreamConfiguration,
        until deadline: DispatchTime,
        timing: (@Sendable (String) -> Void)?
    ) async -> CGImage? {
        let result = await DesktopCaptureRequests.shared.run(.filteredDisplay(displayID), until: deadline) {
            (finish: @escaping @Sendable (CGImage?) -> Void) in
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) { image, error in
                finish(error == nil ? image : nil)
            }
        }
        if let reason = result.unavailableReason { timing?("SCK filtered capture \(reason) display=\(displayID)") }
        return result.value ?? nil
    }

    static func makeDisplayPreviewImage(from image: CGImage, maxPixelDimension: Int = 1400) -> CGImage {
        let maxDimension = max(image.width, image.height)
        guard maxDimension > maxPixelDimension else { return image }

        let scale = CGFloat(maxPixelDimension) / CGFloat(maxDimension)
        let width = max(1, Int(CGFloat(image.width) * scale))
        let height = max(1, Int(CGFloat(image.height) * scale))
        let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return image
        }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage() ?? image
    }

    nonisolated static func imageByDrawingCursor(
        _ cursor: CursorCapture, onto image: CGImage, screenFrame: CGRect, mouseLocation: NSPoint
    ) -> CGImage {
        guard screenFrame.contains(mouseLocation) else { return image }

        guard
            let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: image.width,
                height: image.height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }

        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: imageRect)

        let scaleX = CGFloat(image.width) / screenFrame.width
        let scaleY = CGFloat(image.height) / screenFrame.height

        let localMouse = NSPoint(
            x: mouseLocation.x - screenFrame.minX,
            y: mouseLocation.y - screenFrame.minY)
        let cursorRect = CGRect(
            x: (localMouse.x - cursor.hotSpot.x) * scaleX,
            y: (localMouse.y - cursor.hotSpot.y) * scaleY,
            width: cursor.size.width * scaleX,
            height: cursor.size.height * scaleY)
        context.draw(cursor.image, in: cursorRect)

        return context.makeImage() ?? image
    }

    static func captureAllScreens(
        excludingWindowNumbers: [CGWindowID] = [],
        timing: (@Sendable (String) -> Void)? = nil,
        completion: @escaping ([ScreenCapture]) -> Void
    ) {
        Task {
            do {
                timing?("captureAllScreens Task entered")
                // When excluding windows, fetch fresh content so newly-created
                // windows (e.g. thumbnails spawned after the cache was built) are
                // present in the window list and can actually be excluded.
                let content: SCShareableContent
                if !excludingWindowNumbers.isEmpty {
                    timing?("SCShareableContent fresh begin")
                    content = try await SCShareableContent.excludingDesktopWindows(
                        true, onScreenWindowsOnly: true)
                    timing?("SCShareableContent fresh end displays=\(content.displays.count) windows=\(content.windows.count)")
                } else {
                    timing?("SCShareableContent cached begin")
                    content = try await shareableContent()
                    timing?("SCShareableContent cached end displays=\(content.displays.count) windows=\(content.windows.count)")
                }
                let displays = content.displays
                timing?("captureAllScreens NSScreen.screens begin")
                let screens = NSScreen.screens
                timing?("captureAllScreens NSScreen.screens end count=\(screens.count)")

                // Resolve window numbers to SCWindow objects for exclusion
                timing?("resolve excluded windows begin count=\(excludingWindowNumbers.count)")
                let excludedSCWindows: [SCWindow] = excludingWindowNumbers.compactMap { wid in
                    content.windows.first(where: { CGWindowID($0.windowID) == wid })
                }
                timing?("resolve excluded windows end matched=\(excludedSCWindows.count)")

                // Build display-screen pairs
                timing?("build display-screen pairs begin displays=\(displays.count)")
                var pairs: [(SCDisplay, NSScreen)] = []
                for display in displays {
                    if let screen = screens.first(where: { nsScreen in
                        let screenNumber =
                            nsScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                            as? CGDirectDisplayID
                        return screenNumber == display.displayID
                    }) {
                        pairs.append((display, screen))
                    }
                }
                timing?("build display-screen pairs end pairs=\(pairs.count)")

                // Capture all displays concurrently
                timing?("SCScreenshot capture group begin pairs=\(pairs.count)")
                let captures = await withTaskGroup(
                    of: ScreenCapture?.self, returning: [ScreenCapture].self
                ) { group in
                    for (index, pair) in pairs.enumerated() {
                        let (display, screen) = pair
                        group.addTask {
                            if #available(macOS 14.0, *) {
                                // SCScreenshotManager: single-shot API, no stream overhead
                                timing?("SCScreenshotManager capture begin display=\(index)")
                                let filter = SCContentFilter(
                                    display: display, excludingWindows: excludedSCWindows)
                                let config = SCStreamConfiguration()
                                let scale = Int(screen.backingScaleFactor)
                                config.width = display.width * scale
                                config.height = display.height * scale
                                config.showsCursor = UserDefaults.standard.bool(
                                    forKey: "captureCursor")
                                config.captureResolution = .best

                                guard
                                    let image = try? await SCScreenshotManager.captureImage(
                                        contentFilter: filter, configuration: config
                                    )
                                else {
                                    timing?("SCScreenshotManager capture failed display=\(index)")
                                    return nil
                                }
                                timing?("SCScreenshotManager capture end display=\(index) pixels=\(image.width)x\(image.height)")
                                return ScreenCapture(screen: screen, image: image)
                            } else {
                                #if !LOCAL_DEV
                                // macOS 13.x: use CGWindowListCreateImage which returns
                                // a CGImage directly — no pixel buffer format ambiguity.
                                // Convert the AppKit screen frame (bottom-left origin) to the
                                // CGDisplay coordinate space (top-left origin) for the capture rect.
                                let mainHeight =
                                    NSScreen.screens.first?.frame.height ?? screen.frame.height
                                let cgRect = CGRect(
                                    x: screen.frame.origin.x,
                                    y: mainHeight - screen.frame.origin.y - screen.frame.height,
                                    width: screen.frame.width,
                                    height: screen.frame.height)
                                timing?("fallback CGWindowListCreateImage begin display=\(index)")
                                let captured: CGImage?
                                if excludingWindowNumbers.isEmpty {
                                    captured = CGWindowListCreateImage(cgRect, .optionAll, kCGNullWindowID, .bestResolution)
                                } else {
                                    // Keep WindowServer's front-to-back ordering, including desktop
                                    // windows, while removing the HUD and any other excluded panels.
                                    guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                                        as? [[String: Any]] else { return nil }
                                    guard let included = ScreenCaptureWindowExclusions.includedWindowNumbers(
                                        in: windows, excluding: excludingWindowNumbers),
                                        let windowArray = ScreenCaptureWindowExclusions.windowArray(for: included) else { return nil }
                                    captured = CGImage(windowListFromArrayScreenBounds: cgRect, windowArray: windowArray, imageOption: .bestResolution)
                                }
                                guard let image = captured else {
                                    timing?("fallback CGWindowListCreateImage failed display=\(index)")
                                    return nil
                                }
                                timing?("fallback CGWindowListCreateImage end display=\(index) pixels=\(image.width)x\(image.height)")
                                return ScreenCapture(screen: screen, image: image)
                                #else
                                return nil
                                #endif
                            }
                        }
                    }
                    var results: [ScreenCapture] = []
                    for await capture in group {
                        if let capture = capture {
                            results.append(capture)
                        }
                    }
                    return results
                }
                timing?("SCScreenshot capture group end captures=\(captures.count)")

                #if LOCAL_DEV
                guard pairs.count == screens.count, captures.count == pairs.count else {
                    timing?("captureAllScreens incomplete captures=\(captures.count) screens=\(screens.count)")
                    await MainActor.run { completion([]) }
                    return
                }
                #endif
                await MainActor.run { completion(captures) }
            } catch {
                timing?("captureAllScreens error \(error.localizedDescription)")
                #if DEBUG
                    NSLog("macshot: screen capture error: \(error.localizedDescription)")
                #endif
                await MainActor.run { completion([]) }
            }
        }
    }

    // MARK: - Single window capture (with transparency)

    /// Captures a single window by its CGWindowID, returning an image with transparent corners.
    /// On macOS 14+, uses `desktopIndependentWindow` filter for clean transparent background.
    /// On macOS 12–13, uses `CGWindowListCreateImage` targeting the specific window.
    static func captureWindow(windowID: CGWindowID, screen: NSScreen) async -> CGImage? {
        #if LOCAL_DEV
        guard let content = try? await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true),
              let window = content.windows.first(where: { $0.windowID == windowID }) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let size = ScreenCaptureGeometry.pixelSize(pointSize: filter.contentRect.size, scale: CGFloat(filter.pointPixelScale)) else { return nil }
        let config = SCStreamConfiguration()
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        config.captureResolution = .best
        return try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        #else
        func captureViaWindowList() -> CGImage? {
            CGWindowListCreateImage(.null, .optionIncludingWindow, windowID, .bestResolution)
        }

        if #available(macOS 14.0, *) {
            guard
                let content = try? await SCShareableContent.excludingDesktopWindows(
                    false, onScreenWindowsOnly: true)
            else { return captureViaWindowList() }
            guard
                let scWindow = content.windows.first(where: { CGWindowID($0.windowID) == windowID })
            else { return captureViaWindowList() }

            let filter: SCContentFilter
            if #available(macOS 14.2, *) {
                filter = SCContentFilter(desktopIndependentWindow: scWindow)
            } else {
                guard
                    let display = content.displays.first(where: {
                        let screenID =
                            screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")]
                            as? CGDirectDisplayID
                        return screenID != nil && $0.displayID == screenID!
                    }) ?? content.displays.first
                else { return captureViaWindowList() }
                let otherWindows = content.windows.filter { CGWindowID($0.windowID) != windowID }
                filter = SCContentFilter(display: display, excludingWindows: otherWindows)
            }

            let config = SCStreamConfiguration()
            let scale = Int(screen.backingScaleFactor)
            config.width = Int(scWindow.frame.width) * scale
            config.height = Int(scWindow.frame.height) * scale
            config.showsCursor = false
            config.captureResolution = .best

            guard
                let image = try? await SCScreenshotManager.captureImage(
                    contentFilter: filter, configuration: config
                )
            else { return captureViaWindowList() }
            return image
        } else {
            // macOS 13.x: CGWindowListCreateImage targeting the specific window
            return captureViaWindowList()
        }
        #endif
    }
}
