import AppKit
import ScreenCaptureKit

/// A display-local, pixel-aligned portion of the desktop.
nonisolated struct AreaCaptureTarget: Sendable {
    let displayID: CGDirectDisplayID
    let screenFrame: CGRect
    let scale: CGFloat
    let localRect: CGRect

    init?(displayID: CGDirectDisplayID, screenFrame: CGRect, scale: CGFloat, selection: CGRect) {
        guard ScreenCaptureGeometry.pixelSize(pointSize: screenFrame.size, scale: scale) != nil else { return nil }
        let rect = selection.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
            .intersection(CGRect(origin: .zero, size: screenFrame.size))
        guard !rect.isEmpty, !rect.isNull else { return nil }
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale,
                            width: rect.width * scale, height: rect.height * scale).integral
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.scale = scale
        self.localRect = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                               width: pixels.width / scale, height: pixels.height / scale)
            .intersection(CGRect(origin: .zero, size: screenFrame.size))
    }

    var globalRect: CGRect { localRect.offsetBy(dx: screenFrame.minX, dy: screenFrame.minY) }
    var sourceRect: CGRect {
        CGRect(x: localRect.minX, y: screenFrame.height - localRect.maxY,
               width: localRect.width, height: localRect.height)
    }
    var fillsDisplay: Bool { localRect == CGRect(origin: .zero, size: screenFrame.size) }
}

nonisolated struct AreaCaptureFrame: Sendable {
    let image: CGImage
    let coverage: [CGRect]

    init(image: CGImage, coverage: [CGRect]) {
        self.image = image
        self.coverage = coverage
    }

    /// Keep the established display-coordinate canvas and preserve frozen pixels
    /// when a subsequent resize or move exposes more of the live desktop.
    init?(slice: CGImage, target: AreaCaptureTarget, previous: AreaCaptureFrame?) {
        guard let size = ScreenCaptureGeometry.pixelSize(pointSize: target.localRect.size, scale: target.scale),
              slice.width == size.width, slice.height == size.height else { return nil }
        if target.fillsDisplay && previous == nil {
            self.init(image: slice, coverage: [target.localRect])
            return
        }
        guard let dimensions = ScreenCaptureGeometry.pixelSize(pointSize: target.screenFrame.size, scale: target.scale),
              let colorSpace = slice.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: dimensions.width, height: dimensions.height,
                  bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = target.localRect
        context.interpolationQuality = .none
        context.draw(slice, in: CGRect(x: rect.minX * target.scale, y: rect.minY * target.scale,
                                      width: CGFloat(size.width), height: CGFloat(size.height)))
        if let previous {
            context.draw(previous.image, in: CGRect(x: 0, y: 0,
                width: CGFloat(dimensions.width), height: CGFloat(dimensions.height)))
        }
        guard let image = context.makeImage() else { return nil }
        self.init(image: image, coverage: (previous?.coverage ?? []).filter { !rect.contains($0) } + [rect])
    }

    func covers(_ target: AreaCaptureTarget) -> Bool {
        // A single captured rectangle usually covers the target. Adjacent
        // resize/move captures can jointly cover it, including at 1x scale.
        var uncovered = [target.localRect]
        for captured in coverage {
            uncovered = uncovered.flatMap { rect -> [CGRect] in
                let overlap = rect.intersection(captured)
                guard !overlap.isNull, !overlap.isEmpty else { return [rect] }
                return [
                    CGRect(x: rect.minX, y: rect.minY, width: overlap.minX - rect.minX, height: rect.height),
                    CGRect(x: overlap.maxX, y: rect.minY, width: rect.maxX - overlap.maxX, height: rect.height),
                    CGRect(x: overlap.minX, y: rect.minY, width: overlap.width, height: overlap.minY - rect.minY),
                    CGRect(x: overlap.minX, y: overlap.maxY, width: overlap.width, height: rect.maxY - overlap.maxY)
                ].filter { !$0.isEmpty }
            }
            if uncovered.isEmpty { return true }
        }
        return false
    }
}

@MainActor
final class AreaCapture {
    enum Request {
        case backdrop
        case selection
    }

    private let panelIDs: [CGWindowID]
    private let additionalWindowIDs: [CGWindowID]
    private let primaryTop: CGFloat
    private let timing: (@Sendable (String) -> Void)?
    private let initialCursor: ScreenCaptureManager.CursorCapture?
    private let initialPointer: CGPoint
    private var preparedContent: SCShareableContent?

    init(panelIDs: [CGWindowID], additionalWindowIDs: [CGWindowID],
         primaryTop: CGFloat, timing: (@Sendable (String) -> Void)?) {
        self.panelIDs = panelIDs
        self.additionalWindowIDs = additionalWindowIDs
        self.primaryTop = primaryTop
        self.timing = timing
        // Read the pointer before the live selector installs its crosshair.
        let systemCursor = UserDefaults.standard.bool(forKey: "captureCursor") ? NSCursor.currentSystem : nil
        let context = ScreenCaptureManager.makeImmediateCaptureContext(screens: [], cursorOverride: systemCursor)
        self.initialCursor = context.cursor
        self.initialPointer = context.mouseLocation
    }

    func capture(
        _ request: Request,
        targets: [AreaCaptureTarget],
        previous: [CGDirectDisplayID: AreaCaptureFrame] = [:],
        popoverIDs: [CGWindowID] = [],
        deadline: DispatchTime,
        onFrame: (CGDirectDisplayID, AreaCaptureFrame) -> Void
    ) async {
        guard !targets.isEmpty else { return }
        let cursor = initialCursor
        let pointer = initialPointer
        var excludedIDs = Set(ScreenCaptureWindowExclusions.combining(panelIDs, additionalWindowIDs, popoverIDs, PopoverHelper.captureWindowIDs))
        if #available(macOS 14.0, *) {
            let channel: DesktopCaptureRequests.Channel = request == .backdrop ? .shareableContent : .areaShareableContent
            var content = preparedContent
            if content == nil {
                content = await shareableContent(channel: channel, deadline: deadline, waitForPrevious: request == .selection)
            }
            guard !Task.isCancelled else { return }
            excludedIDs.formUnion(PopoverHelper.captureWindowIDs)
            // A panel may have been ordered front while the first enumeration
            // was in flight. Retry once with a fresh window list in that case.
            let visible = visibleWindowIDs(in: excludedIDs)
            if let current = content, !visible.isSubset(of: Set(current.windows.map(\.windowID))) {
                content = await shareableContent(channel: channel, deadline: deadline, waitForPrevious: request == .selection)
            }
            guard !Task.isCancelled, let content else {
                timing?("area \(request): shareable content unavailable")
                return
            }
            preparedContent = content
            excludedIDs.formUnion(PopoverHelper.captureWindowIDs)
            let excluded = content.windows.filter { excludedIDs.contains($0.windowID) }
            guard visibleWindowIDs(in: excludedIDs).isSubset(of: Set(excluded.map(\.windowID))) else {
                preparedContent = nil
                timing?("area \(request): capture controls could not be excluded")
                return
            }
            for target in targets {
                guard !Task.isCancelled, DispatchTime.now() < deadline else { return }
                guard let display = content.displays.first(where: { $0.displayID == target.displayID }),
                      CGSize(width: display.width, height: display.height) == target.screenFrame.size,
                      let size = ScreenCaptureGeometry.pixelSize(pointSize: target.localRect.size, scale: target.scale) else { continue }
                let filter = SCContentFilter(display: display, excludingWindows: excluded)
                if #available(macOS 14.2, *) { filter.includeMenuBar = true }
                let config = SCStreamConfiguration()
                config.sourceRect = target.sourceRect
                config.width = size.width
                config.height = size.height
                config.captureResolution = .best
                config.showsCursor = false
                let channel: DesktopCaptureRequests.Channel = request == .backdrop
                    ? .filteredDisplay(target.displayID) : .areaSelection(target.displayID)
                timing?("area \(request) begin display=\(target.displayID) pixels=\(size.width)x\(size.height)")
                let prior = previous[target.displayID]
                let result = await DesktopCaptureRequests.shared.run(
                    channel, until: deadline, waitForPrevious: request == .selection
                ) {
                    (finish: @escaping @Sendable (AreaCaptureFrame?) -> Void) in
                    SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                        finish(image.flatMap { image in
                            guard !ScreenCaptureManager.isUnderPaintedCapture(image) else { return nil }
                            let pixels = cursor.map {
                                ScreenCaptureManager.imageByDrawingCursor($0, onto: image,
                                    screenFrame: target.globalRect, mouseLocation: pointer)
                            } ?? image
                            return AreaCaptureFrame(slice: pixels, target: target, previous: prior)
                        })
                    }
                }
                guard !Task.isCancelled else { return }
                let frame = result.value ?? nil
                if let frame { onFrame(target.displayID, frame) }
                let outcome = result.unavailableReason ?? (frame == nil ? "no image" : "ready")
                timing?("area \(request) end display=\(target.displayID) \(outcome)")
            }
            return
        }

        #if !LOCAL_DEV
        let excludedWindows = Array(excludedIDs)
        let primaryTop = primaryTop
        let result = await DesktopCaptureRequests.shared.run(
            request == .backdrop ? .legacyDesktop : .legacyAreaSelection, until: deadline,
            waitForPrevious: request == .selection
        ) { finish in
            guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]],
                  let included = ScreenCaptureWindowExclusions.includedWindowNumbers(in: windows, excluding: excludedWindows),
                  let windowArray = ScreenCaptureWindowExclusions.windowArray(for: included) else {
                finish([CGDirectDisplayID: AreaCaptureFrame]())
                return
            }
            var frames: [CGDirectDisplayID: AreaCaptureFrame] = [:]
            for target in targets where DispatchTime.now() < deadline {
                let rect = target.globalRect
                let cgRect = CGRect(x: rect.minX, y: primaryTop - rect.maxY, width: rect.width, height: rect.height)
                let rounded = cgRect.integral
                guard let image = CGImage(windowListFromArrayScreenBounds: rounded, windowArray: windowArray,
                                          imageOption: .bestResolution),
                      let cropped = Self.cropLegacyImage(image, globalRect: cgRect, in: rounded, scale: target.scale)
                else { continue }
                let pixels = cursor.map {
                    ScreenCaptureManager.imageByDrawingCursor($0, onto: cropped, screenFrame: rect, mouseLocation: pointer)
                } ?? cropped
                frames[target.displayID] = AreaCaptureFrame(slice: pixels, target: target, previous: previous[target.displayID])
            }
            finish(frames)
        }
        guard !Task.isCancelled else { return }
        for (display, frame) in result.value ?? [:] { onFrame(display, frame) }
        #endif
    }

    private func visibleWindowIDs(in ids: Set<CGWindowID>) -> Set<CGWindowID> {
        Set(NSApp.windows.compactMap { window in
            guard window.isVisible, let id = CGWindowID(exactly: window.windowNumber), ids.contains(id) else { return nil }
            return id
        })
    }

    @available(macOS 14.0, *)
    private func shareableContent(
        channel: DesktopCaptureRequests.Channel, deadline: DispatchTime, waitForPrevious: Bool
    ) async -> SCShareableContent? {
        let result = await DesktopCaptureRequests.shared.run(channel, until: deadline, waitForPrevious: waitForPrevious) {
            (finish: @escaping @Sendable (SCShareableContent?) -> Void) in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: false) { content, _ in finish(content) }
        }
        return result.value ?? nil
    }

    nonisolated static func cropLegacyImage(_ image: CGImage, globalRect: CGRect, in bounds: CGRect, scale: CGFloat) -> CGImage? {
        let pixels = CGRect(x: ((globalRect.minX - bounds.minX) * scale).rounded(),
                            y: ((globalRect.minY - bounds.minY) * scale).rounded(),
                            width: (globalRect.width * scale).rounded(), height: (globalRect.height * scale).rounded())
        if pixels == CGRect(x: 0, y: 0, width: image.width, height: image.height) { return image }
        return image.cropping(to: pixels)
    }
}

/// Drives the same selector for desktop shortcuts and clients such as Add Capture.
@MainActor
final class LiveAreaCaptureSession {
    private let controllers: [OverlayWindowController]
    private let capture: AreaCapture
    private let onFailure: (Bool) -> Void
    private let timing: (@Sendable (String) -> Void)?
    private var frames: [CGDirectDisplayID: AreaCaptureFrame] = [:]
    private var backdropTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?
    private var focusTask: Task<Void, Never>?
    private var isShowing = false

    init?(
        controllers: [OverlayWindowController], priorityScreen: NSScreen?, primaryTop: CGFloat,
        additionallyExcluding: [CGWindowID] = [], timing: (@Sendable (String) -> Void)? = nil,
        onFailure: @escaping (Bool) -> Void
    ) {
        let panelIDs = controllers.map(\.windowNumber)
        guard !controllers.isEmpty, !panelIDs.contains(kCGNullWindowID), !panelIDs.contains(CGWindowID.max),
              controllers.allSatisfy({ $0.displayID != nil }) else { return nil }
        self.controllers = controllers.filter { $0.screen === priorityScreen } + controllers.filter { $0.screen !== priorityScreen }
        self.capture = AreaCapture(panelIDs: panelIDs, additionalWindowIDs: additionallyExcluding,
                                   primaryTop: primaryTop, timing: timing)
        self.timing = timing
        self.onFailure = onFailure
    }

    func show(deadline: DispatchTime) {
        isShowing = true
        let displays = controllers.compactMap { $0.areaTarget(for: $0.screen.frame) }
        let fetch: @MainActor @Sendable () async -> Void = { [weak self, capture, timing] in
            timing?("area background screenshot begin")
            await capture.capture(.backdrop, targets: displays, deadline: deadline) { display, frame in
                guard let self, !Task.isCancelled else { return }
                self.frames[display] = frame
                self.controllers.first { $0.displayID == display }?.setScreenshot(frame.image)
            }
            timing?("area background screenshot end")
            if !Task.isCancelled { self?.focusSelector() }
        }
        if #available(macOS 26.0, *) {
            // Submit the background request before any panel takes focus.
            backdropTask = Task.immediate(operation: fetch)
        } else {
            backdropTask = Task(operation: fetch)
        }
        for controller in controllers.reversed() {
            controller.enableLiveSelection { [weak self, weak controller] rect, ready in
                guard let self, let controller else { return }
                self.resolvePixels(for: controller, rect: rect, ready: ready)
            }
            controller.showOverlay(makeKey: false)
        }

        // Ordering a nonactivating panel is safe while a popup menu tracks.
        // Taking key focus closes the menu. Keep its pixels in the first
        // screenshot while offering pointer selection immediately.
        focusTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Self.hasOnScreenPopupMenu(), !Task.isCancelled else { return }
            await self?.focusSelector()
        }
    }

    func cancel() {
        isShowing = false
        focusTask?.cancel()
        focusTask = nil
        backdropTask?.cancel()
        backdropTask = nil
        selectionTask?.cancel()
        selectionTask = nil
    }

    private func focusSelector() {
        guard isShowing, !controllers.contains(where: \.isKeyOverlay) else { return }
        let pointer = NSEvent.mouseLocation
        let screen = controllers.first { $0.screen.frame.contains(pointer) } ?? controllers.first
        screen?.makeKey()
    }

    nonisolated private static func hasOnScreenPopupMenu() -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]]
        else { return true }
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        return windows.contains { $0[kCGWindowLayer as String] as? Int == menuLevel }
    }

    private func resolvePixels(for controller: OverlayWindowController, rect: CGRect, ready: @escaping () -> Void) {
        guard selectionTask == nil else { return }
        let origin = controller.screen.frame.origin
        let globalRect = rect.offsetBy(dx: origin.x, dy: origin.y)
        let targets = controllers.compactMap { $0.areaTarget(for: globalRect) }
        guard !targets.isEmpty else {
            onFailure(false)
            return
        }
        let missing = targets.filter { frames[$0.displayID]?.covers($0) != true }
        // A full-display choice on a single monitor is the same request.
        // Avoid sending an identical screenshot to the OS on a quick F press.
        let matchingBackdrop = controllers.count == 1 && missing.first?.fillsDisplay == true ? backdropTask : nil
        if matchingBackdrop == nil {
            backdropTask?.cancel()
            backdropTask = nil
        }
        guard !missing.isEmpty else {
            timing?("area selection uses captured pixels")
            ready()
            return
        }

        // A new budget starts at release, independent of how long the user
        // dragged. A smaller area gets its own request channel immediately.
        let deadline = DesktopCaptureRequests.selectionDeadline(displayCount: missing.count)
        let popovers = PopoverHelper.captureWindowIDs
        PopoverHelper.dismiss(restoreFocus: false)
        for overlay in controllers { overlay.setAreaCaptureWaiting(true, showProgress: overlay === controller) }
        selectionTask = Task { [weak self, weak controller, capture] in
            if let matchingBackdrop { await matchingBackdrop.value }
            guard let currentFrames = self?.frames, !Task.isCancelled else { return }
            let missing = missing.filter { currentFrames[$0.displayID]?.covers($0) != true }
            var results: [CGDirectDisplayID: AreaCaptureFrame] = [:]
            if !missing.isEmpty { self?.timing?("area selection requesting \(missing.count) display region(s)") }
            await capture.capture(.selection, targets: missing, previous: currentFrames, popoverIDs: popovers, deadline: deadline) {
                results[$0] = $1
            }
            guard let self, let controller, !Task.isCancelled else { return }
            self.selectionTask = nil
            guard results.count == missing.count else {
                self.onFailure(DispatchTime.now() >= deadline)
                return
            }
            for overlay in self.controllers {
                if let display = overlay.displayID, let frame = results[display] {
                    self.frames[display] = frame
                    let fullDisplay = overlay.areaTarget(for: overlay.screen.frame)
                    overlay.setScreenshot(frame.image, fillsDisplay: fullDisplay.map { frame.covers($0) } == true)
                }
                overlay.setAreaCaptureWaiting(false)
            }
            controller.makeKey()
            self.timing?("area selection pixels ready")
            ready()
        }
    }
}
