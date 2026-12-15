import Cocoa
import ScreenCaptureKit

// MARK: - ScrollCaptureController

/// Scroll capture engine:
///
/// - **On-demand screenshots** via ScreenCaptureKit in Dev and the legacy
///   WindowServer API in normal/offline builds. Each grab is a complete snapshot.
/// - **TIFF byte-by-byte comparison** — two consecutive identical TIFF representations
///   = content has truly stopped rendering. Zero tolerance, no false positives.
/// - **Timer-driven `captureAndCompare`** on a dedicated serial queue — consistent
///   timing, no main-thread contention.
/// - **Incremental stitching** — `ScrollStitcher` appends only the new rows of
///   each frame, keeping memory bounded (no storing all raw strips).
/// - **Row matching that ignores what doesn't scroll** — `ScrollFrameMatcher`
///   aligns only the columns that move, cancels fixed backgrounds and leaves out
///   navbars (opaque or translucent) and pinned banners.
/// - **`matchNotFoundCount`** tracking — surfaces errors to the user via callbacks
///   instead of silently failing.
/// - **Programmatic scrolling** via `CGEventCreateScrollWheelEvent2`.
/// - **Sticky content appears once** — new rows are taken from just above a
///   pinned bottom banner, so headers stay at the top and banners at the end;
///   fixed sidebars beside the scrolling column are cropped away.
/// - **Continuous grabs while scrolling** — frames are taken every 50 ms during
///   a scroll, so a mouse wheel's large silent jumps can't outrun the overlap.
/// - **Max height: 30,000 pixels** (configurable via UserDefaults).
@MainActor
final class ScrollCaptureController {

    // MARK: - Public state

    private(set) var stripCount: Int = 0
    private(set) var stitchedImage: CGImage?
    private(set) var stitchedPixelSize: CGSize = .zero
    private(set) var isActive: Bool = false
    private var isCancelled: Bool = false

    /// Current estimated total height of the final image (points).
    var estimatedTotalHeight: CGFloat {
        guard let merged = stitcher?.image else { return 0 }
        return CGFloat(merged.height) / backingScale
    }

    // MARK: - Callbacks

    var onStripAdded:  ((Int) -> Void)?
    enum Completion {
        case empty
        case failed(String)
        case complete(NSImage)
        case incomplete(NSImage, reason: String?, missingFooter: Bool)
    }

    var onSessionDone: ((Completion) -> Void)?
    var onAutoScrollStarted: (() -> Void)?
    var onPreviewUpdated: ((NSImage) -> Void)?

    // MARK: - Config

    var excludedWindowIDs: [CGWindowID] = []

    // MARK: - Settings

    private var autoScrollEnabled: Bool = false
    private var autoScrollSpeed: Int = 3
    private var maxScrollHeight: Int = 30000
    private var frozenDetectionEnabled: Bool = true

    // MARK: - Private

    private let captureRect: NSRect
    private let screen: NSScreen
    private let backingScale: CGFloat
    #if LOCAL_DEV
    private let captureScreenFrame: CGRect
    private var screenshotFilter: SCContentFilter?
    private var screenshotConfiguration: SCStreamConfiguration?
    private var screenshotExclusions: Set<CGWindowID> = []
    #endif

    // Dedicated serial queue for capture-and-compare (off main thread)
    private let captureQueue = DispatchQueue(label: "macshot.scrollcapture", qos: .userInitiated)

    // Frame state
    private var stitcher: ScrollStitcher?

    // Match tracking
    private var matchNotFoundCount: Int = 0
    private let maxMatchNotFound: Int = 8  // stop after 8 consecutive failures
    private var hasScrolledOnce: Bool = false
    private var consecutiveZeroShifts: Int = 0
    private let maxZeroShiftsBeforeStop: Int = 6

    // Scroll monitors (for manual scroll)
    private var scrollMonitorGlobal: Any?
    private var scrollMonitorLocal:  Any?

    // Auto-scroll
    private(set) var autoScrollActive: Bool = false
    private var autoScrollTask: Task<Void, Never>?

    // Manual scroll throttle
    private let manualCaptureInterval: TimeInterval = 0.05
    private var lastScrollEventTime: TimeInterval = 0
    private var burstTimer: Timer?
    /// Keep grabbing this long after the last scroll event: a mouse wheel's
    /// smooth-scroll animation keeps moving the page without further events.
    private let burstTail: TimeInterval = 0.6
    private var pendingCaptureTask: Task<Void, Never>?
    private var settlementTimer: Timer?
    private let settlementInterval: TimeInterval = 0.25
    private var manualScrollGeneration: UInt64 = 0

    // Guard: only one capture at a time
    private var isCapturing: Bool = false

    // Target app for scroll events
    private var targetAppPID: pid_t = 0

    // CGWindowList capture config
    private var targetWindowID: CGWindowID = kCGNullWindowID
    private var captureRectCG: CGRect = .zero  // CG coordinates (top-left origin)

    // MARK: - Init

    init(captureRect: NSRect, screen: NSScreen) {
        self.captureRect = captureRect
        self.screen      = screen
        self.backingScale = screen.backingScaleFactor
        #if LOCAL_DEV
        self.captureScreenFrame = screen.frame
        #endif
    }

    // MARK: - Session

    func startSession() async {
        guard !isActive, !isCancelled else { return }

        let ud = UserDefaults.standard
        autoScrollEnabled = ud.object(forKey: "scrollAutoScrollEnabled") as? Bool ?? false
        autoScrollSpeed = ud.object(forKey: "scrollAutoScrollSpeed") as? Int ?? 3
        maxScrollHeight = ud.object(forKey: "scrollMaxHeight") as? Int ?? 30000
        frozenDetectionEnabled = ud.object(forKey: "scrollFrozenDetection") as? Bool ?? true

        // Target window lookup and scroll events use global, top-left display coordinates.
        let primaryScreenH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        captureRectCG = CGRect(
            x: captureRect.origin.x,
            y: primaryScreenH - captureRect.maxY,
            width: captureRect.width,
            height: captureRect.height
        )

        // Find the target window under the capture region
        resolveTargetWindow()
        resolveTargetApp()

        // Capture first settled frame
        guard let firstFrame = await captureSettledFrame() else {
            if !isCancelled { endSession(interruption: L("Capture failed · try another region")) }
            return
        }
        guard !isCancelled else { return }

        isActive = true
        stitcher = ScrollStitcher(firstFrame: firstFrame, handlesPinnedContent: frozenDetectionEnabled)
        matchNotFoundCount = 0
        hasScrolledOnce = false
        consecutiveZeroShifts = 0
        stripCount = 1

        stitchedImage = firstFrame
        stitchedPixelSize = CGSize(width: CGFloat(firstFrame.width), height: CGFloat(firstFrame.height))
        emitPreview()
        onStripAdded?(stripCount)

        if autoScrollEnabled {
            startAutoScroll()
        } else {
            startManualScrollMonitors()
        }
    }

    // A later aligned frame clears a transient failure. Stop or Copy while
    // the last section is still unresolved must offer the partial result.
    private var unresolvedFrame = false

    func stopSession() {
        endSession(interruption: unresolvedFrame ? L("Macshot could not add the next section.") : nil)
    }

    private func endSession(interruption: String?) {
        // Stop can arrive before the first frame, or again during delivery.
        // Tear down once, retaining only the committed image for the callback.
        guard !isCancelled else { return }
        let capture = stitcher
        cancelSession()
        guard let capture else {
            onSessionDone?(interruption.map(Completion.failed) ?? .empty)
            return
        }
        onSessionDone?(Self.finish(capture, scale: backingScale, interruption: interruption))
    }

    static func finish(_ stitcher: ScrollStitcher, scale: CGFloat, interruption: String?) -> Completion {
        // A refused append leaves the last committed frame and its footer intact.
        // If the footer itself fails twice, only the preview is recoverable.
        let finished = stitcher.finish() ?? stitcher.finish()
        let cg = finished ?? stitcher.image
        let size = CGSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
        let image = NSImage(cgImage: cg, size: size)
        if interruption != nil || finished == nil {
            return .incomplete(image, reason: interruption, missingFooter: finished == nil)
        }
        return .complete(image)
    }

    func cancelSession() {
        // Cancellation is also valid while the initial settled frame is being
        // captured, before `isActive` becomes true. The cancelled flag keeps
        // that asynchronous startup from installing monitors after the UI has
        // already been dismissed.
        isCancelled = true
        isActive = false
        stitcher = nil
        stitchedImage = nil

        autoScrollTask?.cancel(); autoScrollTask = nil
        settlementTimer?.invalidate(); settlementTimer = nil
        burstTimer?.invalidate(); burstTimer = nil
        pendingCaptureTask?.cancel(); pendingCaptureTask = nil
        if let m = scrollMonitorGlobal { NSEvent.removeMonitor(m); scrollMonitorGlobal = nil }
        if let m = scrollMonitorLocal  { NSEvent.removeMonitor(m); scrollMonitorLocal  = nil }
        autoScrollActive = false
        #if LOCAL_DEV
        screenshotFilter = nil
        screenshotConfiguration = nil
        #endif
    }

    // MARK: - Target window/app management

    /// Finds the window ID under the capture region center for targeted capture.
    private func resolveTargetWindow() {
        let centerX = captureRectCG.midX
        let centerY = captureRectCG.midY

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let excluded = Set(excludedWindowIDs)
        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let winID = info[kCGWindowNumber as String] as? Int,
                  !excluded.contains(CGWindowID(winID))
            else { continue }

            let x = boundsDict["X"] ?? 0
            let y = boundsDict["Y"] ?? 0
            let w = boundsDict["Width"] ?? 0
            let h = boundsDict["Height"] ?? 0
            let cgRect = CGRect(x: x, y: y, width: w, height: h)

            if cgRect.contains(CGPoint(x: centerX, y: centerY)) {
                targetWindowID = CGWindowID(winID)
                return
            }
        }
    }

    private func resolveTargetApp() {
        let centerX = captureRectCG.midX
        let centerY = captureRectCG.midY

        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return }

        let excluded = Set(excludedWindowIDs)
        for info in windowList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let winID = info[kCGWindowNumber as String] as? Int,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  !excluded.contains(CGWindowID(winID))
            else { continue }

            let x = boundsDict["X"] ?? 0
            let y = boundsDict["Y"] ?? 0
            let w = boundsDict["Width"] ?? 0
            let h = boundsDict["Height"] ?? 0
            let cgRect = CGRect(x: x, y: y, width: w, height: h)

            if cgRect.contains(CGPoint(x: centerX, y: centerY)) {
                targetAppPID = pid
                return
            }
        }
    }

    private func activateTargetApp() {
        guard targetAppPID != 0 else { return }
        NSRunningApplication(processIdentifier: targetAppPID)?.activate(options: [])
    }

    // MARK: - Frame capture

    #if LOCAL_DEV
    private enum FrameCaptureError: LocalizedError {
        case displayChanged
        case invalidRegion
        case exclusionsUnavailable
        case exclusionsChanged
        case unexpectedSize

        var errorDescription: String? {
            switch self {
            case .displayChanged: return "The selected display changed or is no longer available."
            case .invalidRegion: return "The selected region is no longer on this display."
            case .exclusionsUnavailable: return "The capture controls could not be excluded from the screenshot."
            case .exclusionsChanged: return "The capture controls changed while the screenshot was being taken."
            case .unexpectedSize: return "The screenshot has an unexpected pixel size."
            }
        }
    }

    private func currentWindowExclusions() -> Set<CGWindowID> {
        let captureUI = NSApp.windows.compactMap { window -> CGWindowID? in
            guard window.isVisible,
                  window is OverlayWindow || window is ScrollCaptureHUDPanel || window is ScrollCapturePreviewPanel else { return nil }
            return CGWindowID(exactly: window.windowNumber)
        }
        return Set(ScreenCaptureWindowExclusions.combining(excludedWindowIDs, captureUI))
    }

    /// Enumerate fresh content at startup and whenever the visible capture UI changes.
    /// The session owns the filter/configuration so settlement polling does not enumerate.
    private func prepareScreenshot(excluding exclusions: Set<CGWindowID>) async throws {
        guard screenshotFilter == nil || screenshotExclusions != exclusions else { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard !isCancelled else { throw CancellationError() }
        guard let screenID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              let display = content.displays.first(where: { $0.displayID == screenID }),
              CGFloat(display.width) == captureScreenFrame.width,
              CGFloat(display.height) == captureScreenFrame.height else { throw FrameCaptureError.displayChanged }
        guard let sourceRect = ScreenCaptureGeometry.sourceRect(captureRect: captureRect, screenFrame: captureScreenFrame),
              let size = ScreenCaptureGeometry.pixelSize(pointSize: captureRect.size, scale: backingScale) else { throw FrameCaptureError.invalidRegion }

        let excludedWindows = content.windows.filter { exclusions.contains($0.windowID) }
        let visibleExclusions = Set(NSApp.windows.compactMap { window -> CGWindowID? in
            guard window.isVisible, let number = CGWindowID(exactly: window.windowNumber), exclusions.contains(number) else { return nil }
            return number
        })
        guard visibleExclusions.isSubset(of: Set(excludedWindows.map(\.windowID))) else { throw FrameCaptureError.exclusionsUnavailable }

        let config = SCStreamConfiguration()
        config.sourceRect = sourceRect
        config.width = size.width
        config.height = size.height
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsDisplay = true
        config.scalesToFit = true
        screenshotConfiguration = config
        screenshotFilter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        screenshotExclusions = exclusions
    }

    private func captureFrame() async -> CGImage? {
        do {
            for _ in 0..<2 {
                try Task.checkCancellation()
                guard !isCancelled else { return nil }
                guard screen.frame == captureScreenFrame, screen.backingScaleFactor == backingScale else { throw FrameCaptureError.displayChanged }
                let exclusions = currentWindowExclusions()
                try await prepareScreenshot(excluding: exclusions)
                guard currentWindowExclusions() == exclusions else { continue }
                guard let filter = screenshotFilter, let config = screenshotConfiguration else { throw FrameCaptureError.invalidRegion }
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                try Task.checkCancellation()
                guard !isCancelled else { return nil }
                guard screen.frame == captureScreenFrame, screen.backingScaleFactor == backingScale else { throw FrameCaptureError.displayChanged }
                // A newly shown HUD must never enter stitching through an in-flight grab.
                guard currentWindowExclusions() == exclusions else { continue }
                guard image.width == config.width, image.height == config.height else { throw FrameCaptureError.unexpectedSize }
                return image
            }
            throw FrameCaptureError.exclusionsChanged
        } catch {
            guard !isCancelled, !Task.isCancelled else { return nil }
            failCapture(error)
            return nil
        }
    }

    private func failCapture(_ error: Error) {
        endSession(interruption: L("Capture failed · try another region") + ": " + error.localizedDescription)
    }
    #else

    /// Captures the screen region using CGWindowListCreateImage.
    /// Returns a complete, compositor-finished snapshot — no stream management needed.
    private func captureFrame() -> CGImage? {
        let excludeSet = Set(excludedWindowIDs)
        let listOption: CGWindowListOption = [.optionOnScreenBelowWindow]
        let windowID = excludeSet.isEmpty ? kCGNullWindowID : (excludeSet.first ?? kCGNullWindowID)

        let imageOption: CGWindowImageOption = [.boundsIgnoreFraming]

        guard let image = CGWindowListCreateImage(
            captureRectCG, listOption, windowID, imageOption
        ) else { return nil }

        return image
    }
    #endif

    /// Captures a settled frame: grabs frames until two consecutive TIFF representations
    /// match byte-for-byte. Used for initial capture and manual scroll mode.
    private func captureSettledFrame() async -> CGImage? {
        var previousTIFF: Data? = nil
        var previousCG: CGImage? = nil
        var waitNs: UInt64 = 10_000_000  // 10ms

        for _ in 0..<30 {
            guard !isCancelled else { return nil }
            #if LOCAL_DEV
            let frame = await captureFrame()
            guard !isCancelled, !Task.isCancelled else { return nil }
            #else
            let frame = captureFrame()
            #endif
            guard let cg = frame else {
                try? await Task.sleep(nanoseconds: 30_000_000)
                continue
            }

            let tiffData: Data? = await withCheckedContinuation { cont in
                captureQueue.async {
                    let bitmapRep = NSBitmapImageRep(cgImage: cg)
                    cont.resume(returning: bitmapRep.tiffRepresentation)
                }
            }
            guard !isCancelled else { return nil }
            #if LOCAL_DEV
            guard !Task.isCancelled else { return nil }
            #endif
            guard let currentTIFF = tiffData else {
                try? await Task.sleep(nanoseconds: waitNs)
                waitNs = min(waitNs * 3 / 2, 80_000_000)
                continue
            }

            if let prevTIFF = previousTIFF, currentTIFF == prevTIFF {
                return cg
            }

            previousTIFF = currentTIFF
            previousCG = cg
            try? await Task.sleep(nanoseconds: waitNs)
            waitNs = min(waitNs * 3 / 2, 80_000_000)
        }

        return previousCG
    }

    // MARK: - Auto-scroll

    private func startAutoScroll() {
        autoScrollActive = true
        onAutoScrollStarted?()

        let primaryScreenH = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cursorX = captureRect.midX
        let cursorY = primaryScreenH - captureRect.midY
        CGWarpMouseCursorPosition(CGPoint(x: cursorX, y: cursorY))

        activateTargetApp()

        let linesPerTick: Int32
        switch autoScrollSpeed {
        case 1: linesPerTick = 1
        case 2: linesPerTick = 1
        case 4: linesPerTick = 2
        default: linesPerTick = 1
        }

        let burstCount: Int
        switch autoScrollSpeed {
        case 1: burstCount = 1
        case 2: burstCount = 2
        case 4: burstCount = 4
        default: burstCount = 3
        }

        autoScrollTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            #if LOCAL_DEV
            guard !Task.isCancelled else { return }
            #endif
            guard let self = self, self.isActive, self.autoScrollActive else { return }
            await self.autoScrollLoop(linesPerTick: linesPerTick, burstCount: burstCount)
        }
    }

    /// Core auto-scroll loop: scroll → captureAndCompare → repeat.
    private func autoScrollLoop(linesPerTick: Int32, burstCount: Int) async {
        while isActive && autoScrollActive {
            guard !Task.isCancelled else { return }
            // The previous manual screenshot may still be awaiting SCK. Do not
            // scroll past its content while that frame is in flight.
            if isCapturing {
                try? await Task.sleep(nanoseconds: 20_000_000)
                continue
            }
            // Post scroll event(s)
            for _ in 0..<burstCount {
                if let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                       wheel1: -linesPerTick, wheel2: 0, wheel3: 0) {
                    // Post at the session tap, not the HID tap. Mouse utilities
                    // such as Mac Mouse Fix and LinearMouse rewrite wheel
                    // events at the HID tap and would apply the user's "reverse
                    // direction" setting to this synthetic event too, scrolling
                    // the page up instead of down (#186).
                    event.post(tap: .cgSessionEventTap)
                }
            }

            isCapturing = true
            let success = await captureAndCompare()
            isCapturing = false
            guard isActive, autoScrollActive, !Task.isCancelled else { return }

            if !success {
                matchNotFoundCount += 1
                if matchNotFoundCount >= maxMatchNotFound {
                    stopSession()
                    return
                }
            } else {
                matchNotFoundCount = 0
            }

            // Check max height
            if let merged = stitcher?.image, maxScrollHeight > 0 {
                if merged.height >= maxScrollHeight {
                    stopSession()
                    return
                }
            }

            // Small breathing room
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The core capture-and-compare cycle.
    /// Waits for pixel-perfect settlement via TIFF comparison, then computes the scroll
    /// offset via Vision and merges new content into the accumulated image.
    /// Returns true if a match was found, false if no shift detected.
    private func captureAndCompare(scrollGeneration: UInt64? = nil) async -> Bool {
        // Initial delay for scroll animation to begin
        try? await Task.sleep(nanoseconds: 50_000_000)  // 50ms

        // Wait for settlement: poll frames until two consecutive TIFFs match
        var previousTIFF: Data? = nil
        var settledCG: CGImage? = nil
        var waitNs: UInt64 = 12_000_000

        for _ in 0..<30 {
            guard isActive else { return false }
            #if LOCAL_DEV
            guard !Task.isCancelled else { return false }
            let frame = await captureFrame()
            guard isActive, !isCancelled, !Task.isCancelled else { return false }
            #else
            let frame = captureFrame()
            #endif
            guard let cg = frame else {
                unresolvedFrame = true
                try? await Task.sleep(nanoseconds: 30_000_000)
                continue
            }

            let tiffData: Data? = await withCheckedContinuation { cont in
                captureQueue.async {
                    let bitmapRep = NSBitmapImageRep(cgImage: cg)
                    cont.resume(returning: bitmapRep.tiffRepresentation)
                }
            }
            guard isActive, !Task.isCancelled else { return false }
            if let scrollGeneration, scrollGeneration != manualScrollGeneration { return false }
            guard let currentTIFF = tiffData else {
                unresolvedFrame = true
                try? await Task.sleep(nanoseconds: waitNs)
                waitNs = min(waitNs * 3 / 2, 80_000_000)
                continue
            }

            if let prevTIFF = previousTIFF, currentTIFF == prevTIFF {
                settledCG = cg
                break
            }

            previousTIFF = currentTIFF
            try? await Task.sleep(nanoseconds: waitNs)
            waitNs = min(waitNs * 3 / 2, 80_000_000)
        }

        guard isActive, !Task.isCancelled else { return false }
        if let scrollGeneration {
            guard !autoScrollActive, scrollGeneration == manualScrollGeneration else { return false }
        }
        guard let currentFrame = settledCG else {
            unresolvedFrame = true
            return false
        }
        switch process(currentFrame) {
        case .appended:
            consecutiveZeroShifts = 0
            return true
        case .noMovement:
            consecutiveZeroShifts += 1
            if hasScrolledOnce && consecutiveZeroShifts >= maxZeroShiftsBeforeStop {
                stopSession()
            }
            return false
        case .pending, .noMatch, .renderFailed:
            return false
        }
    }

    // MARK: - Stitching

    /// Feeds a frame to the stitcher and reports new strips.
    /// The mouse pointer's area in a captured frame (pixels, top-left origin),
    /// generous enough for the large accessibility pointer sizes.
    private func pointerRect(in frame: CGImage) -> CGRect? {
        let mouse = NSEvent.mouseLocation
        guard captureRect.insetBy(dx: -40, dy: -40).contains(mouse) else { return nil }
        let scale = CGFloat(frame.width) / max(1, captureRect.width)
        let x = (mouse.x - captureRect.minX) * scale, y = (captureRect.maxY - mouse.y) * scale
        // The hotspot is the arrow's tip: the pointer extends down and right.
        return CGRect(x: x - 8 * scale, y: y - 8 * scale, width: 48 * scale, height: 56 * scale)
    }

    private func process(_ frame: CGImage) -> ScrollStitcher.Outcome {
        guard let stitcher else { return .noMatch }
        let pointer = pointerRect(in: frame)
        var outcome = stitcher.add(frame, pointer: pointer)
        if outcome == .renderFailed {
            // Retry the same frame once before scrolling any further.
            outcome = stitcher.add(frame, pointer: pointer)
        }
        unresolvedFrame = outcome == .noMatch
        switch outcome {
        case .renderFailed:
            endSession(interruption: L("Macshot could not add the next section."))
        case .pending, .noMovement, .noMatch:
            break
        case .appended:
            hasScrolledOnce = true
            stripCount += 1
            stitchedImage = stitcher.image
            stitchedPixelSize = CGSize(width: CGFloat(stitcher.image.width), height: CGFloat(stitcher.image.height))
            emitPreview()
            onStripAdded?(stripCount)
        }
        return outcome
    }

    private func stopAutoScroll() {
        autoScrollActive = false
        autoScrollTask?.cancel(); autoScrollTask = nil
    }

    func toggleAutoScroll() {
        if autoScrollActive {
            stopAutoScroll()
            startManualScrollMonitors()
        } else {
            if let m = scrollMonitorGlobal { NSEvent.removeMonitor(m); scrollMonitorGlobal = nil }
            if let m = scrollMonitorLocal  { NSEvent.removeMonitor(m); scrollMonitorLocal  = nil }
            settlementTimer?.invalidate(); settlementTimer = nil
            burstTimer?.invalidate(); burstTimer = nil
            manualScrollGeneration &+= 1
            startAutoScroll()
        }
    }

    // MARK: - Manual scroll

    private func startManualScrollMonitors() {
        scrollMonitorGlobal = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] _ in
            self?.onManualScrollEvent()
        }
        scrollMonitorLocal = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            self?.onManualScrollEvent()
            return event
        }
    }

    /// A trackpad sends a stream of scroll events, but a mouse wheel sends one
    /// per notch and then animates the page silently. Grabbing only on events
    /// let a fast wheel move the page past the overlap between grabs (#484), so
    /// keep grabbing on a timer until the page has been still for a moment.
    private func onManualScrollEvent() {
        guard isActive, !autoScrollActive else { return }
        manualScrollGeneration &+= 1
        lastScrollEventTime = ProcessInfo.processInfo.systemUptime
        settlementTimer?.invalidate()
        settlementTimer = nil
        guard burstTimer == nil else { return }
        grabAndProcess()
        guard isActive else { return }
        burstTimer = Timer.scheduledTimer(withTimeInterval: manualCaptureInterval, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.isActive else { timer.invalidate(); return }
                if ProcessInfo.processInfo.systemUptime - self.lastScrollEventTime > self.burstTail {
                    timer.invalidate()
                    self.burstTimer = nil
                    let generation = self.manualScrollGeneration
                    self.settlementTimer = Timer.scheduledTimer(withTimeInterval: self.settlementInterval,
                                                                 repeats: false) { [weak self] _ in
                        Task { @MainActor in await self?.settledCapture(scrollGeneration: generation) }
                    }
                    return
                }
                self.grabAndProcess()
            }
        }
    }

    /// Capture frames during active scrolling without waiting for pixel settlement.
    private func grabAndProcess() {
        guard isActive, !autoScrollActive, !isCapturing else { return }
        #if LOCAL_DEV
        guard pendingCaptureTask == nil else { return }
        isCapturing = true
        pendingCaptureTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isCapturing = false
                self.pendingCaptureTask = nil
            }
            guard let frame = await self.captureFrame(),
                  self.isActive, !self.isCancelled, !Task.isCancelled else { return }
            _ = self.process(frame)
        }
        #else
        guard let frame = captureFrame() else {
            unresolvedFrame = true
            return
        }
        _ = process(frame)
        #endif
    }

    private func settledCapture(scrollGeneration: UInt64) async {
        if let pendingCaptureTask { await pendingCaptureTask.value }
        guard isActive, !isCapturing, !autoScrollActive,
              scrollGeneration == manualScrollGeneration else { return }
        isCapturing = true
        defer { isCapturing = false }

        _ = await captureAndCompare(scrollGeneration: scrollGeneration)
    }

    // MARK: - Preview

    private func emitPreview() {
        guard let cg = stitcher?.image, let callback = onPreviewUpdated else { return }
        let ptSize = CGSize(width: CGFloat(cg.width) / backingScale,
                            height: CGFloat(cg.height) / backingScale)
        callback(NSImage(cgImage: cg, size: ptSize))
    }
}
