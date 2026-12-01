import Cocoa
import SwiftUI

enum BeautifyMode: Int {
    case window = 0   // macOS window chrome with traffic lights
    case rounded = 1  // just rounded corners, no title bar
}

/// Mesh gradient definition for macOS 15+ (3×3 grid of control points with colors)
struct MeshGradientDef {
    let width: Int   // always 3
    let height: Int  // always 3
    let points: [SIMD2<Float>]   // 9 points (row-major)
    let colors: [NSColor]        // 9 colors
}

struct BeautifyStyle {
    let stops: [(NSColor, CGFloat)]  // (color, location 0..1) — used for linear gradients & macOS 14 fallback
    let angle: CGFloat               // degrees, 0 = left→right, 90 = bottom→top
    let meshDef: MeshGradientDef?    // non-nil = mesh gradient (macOS 15+)

    init(stops: [(NSColor, CGFloat)], angle: CGFloat = 135) {
        self.stops = stops
        self.angle = angle
        self.meshDef = nil
    }

    init(stops: [(NSColor, CGFloat)], angle: CGFloat = 135, mesh: MeshGradientDef) {
        self.stops = stops
        self.angle = angle
        self.meshDef = mesh
    }
}

struct BeautifyConfig {
    static let defaultPadding: CGFloat = 12
    static let defaultCornerRadius: CGFloat = 12
    static let defaultShadow: CGFloat = 12
    var mode: BeautifyMode = .window
    var styleIndex: Int = 0
    var padding: CGFloat = defaultPadding // 0..96
    var cornerRadius: CGFloat = defaultCornerRadius // 0..30
    var shadowRadius: CGFloat = defaultShadow // 0..100
    var bgRadius: CGFloat = 8      // 0..30 (outer background corner radius)
    var isWindowSnap: Bool = false  // true = selection came from window snap, skip synthetic title bar
    var customBackgroundImage: NSImage?  // custom image background (nil = use gradient)
    var backgroundBlur: CGFloat = 0     // 0..50 blur radius for custom background
    /// When false, the padding stays clear and the existing shadow is the only
    /// thing behind the image. Defaults on so a saved beautify keeps its fill.
    var backgroundEnabled: Bool = true
    /// Pre-rendered CGImage of custom background (with blur applied). Set via `prepareBackgroundCache()`.
    var cachedBackgroundCGImage: CGImage?

    /// Whether a custom background image is active
    var isCustomBackground: Bool { customBackgroundImage != nil }

    /// Pre-render the custom background image (with blur) into a CGImage for fast drawing.
    /// Call once when the image or blur changes, not on every draw.
    mutating func prepareBackgroundCache() {
        guard let bgImage = customBackgroundImage else {
            cachedBackgroundCGImage = nil
            return
        }
        var source = bgImage
        if backgroundBlur > 0,
           let cgImg = bgImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let ciImage = CIImage(cgImage: cgImg)
            if let filter = CIFilter(name: "CIGaussianBlur") {
                filter.setValue(ciImage, forKey: kCIInputImageKey)
                filter.setValue(backgroundBlur, forKey: kCIInputRadiusKey)
                let ciCtx = CIContext()
                if let output = filter.outputImage,
                   let blurredCG = ciCtx.createCGImage(output, from: ciImage.extent) {
                    source = NSImage(cgImage: blurredCG, size: bgImage.size)
                }
            }
        }
        cachedBackgroundCGImage = source.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }

    /// Convenience: the resolved style from styles array
    var style: BeautifyStyle {
        let count = BeautifyRenderer.styles.count
        let idx = ((styleIndex % count) + count) % count
        return BeautifyRenderer.styles[idx]
    }
}

class BeautifyRenderer {

    private static func meshStyle(points: [SIMD2<Float>], colors: [NSColor], fallbackStops: [(NSColor, CGFloat)], fallbackAngle: CGFloat = 135) -> BeautifyStyle {
        BeautifyStyle(
            stops: fallbackStops,
            angle: fallbackAngle,
            mesh: MeshGradientDef(width: 3, height: 3, points: points, colors: colors)
        )
    }

    static let styles: [BeautifyStyle] = {
        var s: [BeautifyStyle] = []

        // Mesh gradients — macOS 15+ only (18 = 3 rows of 6)
        // Bold colors, high contrast between neighbors, aggressive point displacement
        if #available(macOS 15.0, *) {
            let c = { (r: CGFloat, g: CGFloat, b: CGFloat) in NSColor(calibratedRed: r, green: g, blue: b, alpha: 1) }
            s.append(contentsOf: [
                // Row 1
                // Ultraviolet — vivid purple/magenta with electric blue
                meshStyle( points: [
                    SIMD2(0, 0),    SIMD2(0.7, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.3),  SIMD2(0.25, 0.7), SIMD2(1, 0.6),
                    SIMD2(0, 1),    SIMD2(0.65, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.55, 0.10, 0.95), c(0.80, 0.15, 0.80), c(1.0, 0.30, 0.55),
                    c(0.30, 0.15, 0.98), c(0.90, 0.40, 0.90), c(1.0, 0.50, 0.60),
                    c(0.15, 0.20, 0.95), c(0.50, 0.25, 0.95), c(0.85, 0.35, 0.70),
                ], fallbackStops: [
                    (c(0.55, 0.10, 0.95), 0), (c(0.90, 0.40, 0.90), 0.5), (c(0.85, 0.35, 0.70), 1),
                ]),
                // Inferno — hot pink/red smashing into orange/yellow
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.3, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.65), SIMD2(0.75, 0.35), SIMD2(1, 0.5),
                    SIMD2(0, 1),    SIMD2(0.4, 1),   SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.25, 0.40), c(1.0, 0.50, 0.20), c(1.0, 0.85, 0.25),
                    c(0.95, 0.15, 0.50), c(1.0, 0.65, 0.30), c(1.0, 0.90, 0.40),
                    c(0.85, 0.10, 0.35), c(1.0, 0.40, 0.25), c(1.0, 0.75, 0.20),
                ], fallbackStops: [
                    (c(1.0, 0.25, 0.40), 0), (c(1.0, 0.65, 0.30), 0.5), (c(1.0, 0.85, 0.25), 1),
                ]),
                // Deep Ocean — rich blue/teal with bright cyan burst
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.6, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.4),  SIMD2(0.3, 0.65), SIMD2(1, 0.55),
                    SIMD2(0, 1),    SIMD2(0.7, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.05, 0.15, 0.60), c(0.10, 0.40, 0.90), c(0.05, 0.20, 0.70),
                    c(0.08, 0.25, 0.75), c(0.20, 0.90, 0.95), c(0.10, 0.50, 0.85),
                    c(0.03, 0.10, 0.45), c(0.08, 0.35, 0.80), c(0.05, 0.18, 0.55),
                ], fallbackStops: [
                    (c(0.05, 0.15, 0.60), 0), (c(0.20, 0.90, 0.95), 0.5), (c(0.05, 0.18, 0.55), 1),
                ]),
                // Candy Floss — saturated pink/peach/lavender
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.45, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.6),  SIMD2(0.7, 0.4),  SIMD2(1, 0.55),
                    SIMD2(0, 1),    SIMD2(0.35, 1),  SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.60, 0.70), c(1.0, 0.75, 0.55), c(0.95, 0.55, 0.75),
                    c(0.95, 0.50, 0.80), c(1.0, 0.85, 0.70), c(0.80, 0.55, 0.95),
                    c(0.85, 0.45, 0.90), c(0.95, 0.70, 0.80), c(0.70, 0.50, 0.98),
                ], fallbackStops: [
                    (c(1.0, 0.60, 0.70), 0), (c(1.0, 0.85, 0.70), 0.5), (c(0.70, 0.50, 0.98), 1),
                ]),
                // Emerald Fire — vivid green clashing with hot orange
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.55, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.5),  SIMD2(0.25, 0.55), SIMD2(1, 0.4),
                    SIMD2(0, 1),    SIMD2(0.6, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.10, 0.85, 0.40), c(0.30, 0.95, 0.50), c(0.90, 0.75, 0.15),
                    c(0.05, 0.70, 0.35), c(0.60, 0.90, 0.30), c(1.0, 0.60, 0.15),
                    c(0.08, 0.55, 0.30), c(0.40, 0.80, 0.25), c(1.0, 0.45, 0.10),
                ], fallbackStops: [
                    (c(0.10, 0.85, 0.40), 0), (c(0.60, 0.90, 0.30), 0.5), (c(1.0, 0.45, 0.10), 1),
                ]),
                // Electric Dusk — neon pink/orange sunset over deep blue
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.5, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.35), SIMD2(0.65, 0.55), SIMD2(1, 0.4),
                    SIMD2(0, 1),    SIMD2(0.45, 1),  SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.50, 0.30), c(1.0, 0.35, 0.50), c(0.90, 0.25, 0.70),
                    c(1.0, 0.65, 0.20), c(0.85, 0.30, 0.60), c(0.45, 0.15, 0.80),
                    c(0.15, 0.10, 0.50), c(0.10, 0.12, 0.55), c(0.08, 0.08, 0.40),
                ], fallbackStops: [
                    (c(1.0, 0.50, 0.30), 0), (c(0.85, 0.30, 0.60), 0.5), (c(0.08, 0.08, 0.40), 1),
                ], fallbackAngle: 180),

                // Row 2
                // Plasma — magenta/cyan/yellow high-energy
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.25, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.7),  SIMD2(0.8, 0.3),  SIMD2(1, 0.5),
                    SIMD2(0, 1),    SIMD2(0.55, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.95, 0.20, 0.60), c(1.0, 0.50, 0.15), c(1.0, 0.90, 0.20),
                    c(0.70, 0.10, 0.90), c(0.20, 0.85, 0.85), c(0.50, 0.95, 0.40),
                    c(0.25, 0.15, 0.95), c(0.15, 0.60, 0.95), c(0.10, 0.90, 0.70),
                ], fallbackStops: [
                    (c(0.95, 0.20, 0.60), 0), (c(0.20, 0.85, 0.85), 0.5), (c(0.25, 0.15, 0.95), 1),
                ]),
                // Silk Storm — whites/grays with vivid color pockets
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.65, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.45), SIMD2(0.3, 0.6),  SIMD2(1, 0.55),
                    SIMD2(0, 1),    SIMD2(0.5, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.92, 0.90, 0.95), c(0.70, 0.80, 0.98), c(0.55, 0.60, 0.98),
                    c(0.95, 0.85, 0.88), c(0.85, 0.75, 0.95), c(0.50, 0.70, 0.95),
                    c(0.98, 0.92, 0.88), c(0.90, 0.82, 0.90), c(0.65, 0.75, 0.95),
                ], fallbackStops: [
                    (c(0.92, 0.90, 0.95), 0), (c(0.85, 0.75, 0.95), 0.5), (c(0.65, 0.75, 0.95), 1),
                ]),
                // Opal — orange/teal/violet iridescent clash
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.7, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.4),  SIMD2(0.25, 0.65), SIMD2(1, 0.5),
                    SIMD2(0, 1),    SIMD2(0.6, 1),   SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.60, 0.15), c(1.0, 0.85, 0.30), c(0.20, 0.90, 0.90),
                    c(0.95, 0.40, 0.40), c(0.65, 0.70, 0.95), c(0.15, 0.75, 0.95),
                    c(0.60, 0.15, 0.85), c(0.40, 0.35, 0.95), c(0.20, 0.55, 0.95),
                ], fallbackStops: [
                    (c(1.0, 0.60, 0.15), 0), (c(0.65, 0.70, 0.95), 0.5), (c(0.60, 0.15, 0.85), 1),
                ]),
                // Nebula — deep purple/blue with hot pink explosion
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.55, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.55), SIMD2(0.3, 0.4),  SIMD2(1, 0.65),
                    SIMD2(0, 1),    SIMD2(0.7, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.10, 0.05, 0.40), c(0.30, 0.08, 0.60), c(0.08, 0.15, 0.55),
                    c(0.50, 0.10, 0.65), c(1.0, 0.30, 0.55), c(0.15, 0.30, 0.80),
                    c(0.65, 0.15, 0.50), c(0.35, 0.20, 0.70), c(0.10, 0.40, 0.75),
                ], fallbackStops: [
                    (c(0.10, 0.05, 0.40), 0), (c(1.0, 0.30, 0.55), 0.5), (c(0.10, 0.40, 0.75), 1),
                ]),
                // Sunset Blaze — intense orange/red to deep indigo
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.5, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.35), SIMD2(0.4, 0.55), SIMD2(1, 0.4),
                    SIMD2(0, 1),    SIMD2(0.6, 1),   SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.85, 0.25), c(1.0, 0.55, 0.15), c(1.0, 0.30, 0.25),
                    c(1.0, 0.50, 0.10), c(0.90, 0.25, 0.40), c(0.55, 0.12, 0.60),
                    c(0.12, 0.08, 0.35), c(0.10, 0.06, 0.45), c(0.08, 0.05, 0.35),
                ], fallbackStops: [
                    (c(1.0, 0.85, 0.25), 0), (c(0.90, 0.25, 0.40), 0.5), (c(0.08, 0.05, 0.35), 1),
                ], fallbackAngle: 180),
                // Lagoon — vivid teal/cyan/deep blue tropical
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.4, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.5),  SIMD2(0.7, 0.6),  SIMD2(1, 0.45),
                    SIMD2(0, 1),    SIMD2(0.35, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.10, 0.95, 0.70), c(0.20, 0.95, 0.90), c(0.15, 0.65, 0.98),
                    c(0.05, 0.80, 0.55), c(0.15, 0.90, 0.85), c(0.25, 0.50, 0.95),
                    c(0.03, 0.55, 0.40), c(0.08, 0.70, 0.65), c(0.10, 0.35, 0.85),
                ], fallbackStops: [
                    (c(0.10, 0.95, 0.70), 0), (c(0.15, 0.90, 0.85), 0.5), (c(0.10, 0.35, 0.85), 1),
                ]),

                // Row 3 — maximum drama
                // Molten Core — black with searing orange/white-hot center
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.6, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.5),  SIMD2(0.35, 0.45), SIMD2(1, 0.6),
                    SIMD2(0, 1),    SIMD2(0.5, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.08, 0.05, 0.05), c(0.20, 0.05, 0.02), c(0.10, 0.03, 0.05),
                    c(0.30, 0.08, 0.02), c(1.0, 0.70, 0.15), c(0.45, 0.10, 0.03),
                    c(0.05, 0.03, 0.03), c(0.85, 0.35, 0.05), c(0.08, 0.04, 0.04),
                ], fallbackStops: [
                    (c(0.08, 0.05, 0.05), 0), (c(1.0, 0.70, 0.15), 0.5), (c(0.08, 0.04, 0.04), 1),
                ]),
                // Aurora Borealis — green/cyan curtains over dark sky
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.35, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.6),  SIMD2(0.75, 0.35), SIMD2(1, 0.55),
                    SIMD2(0, 1),    SIMD2(0.45, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.05, 0.90, 0.50), c(0.10, 0.95, 0.80), c(0.20, 0.70, 0.95),
                    c(0.08, 0.70, 0.40), c(0.15, 0.85, 0.70), c(0.30, 0.50, 0.90),
                    c(0.03, 0.08, 0.18), c(0.05, 0.10, 0.25), c(0.04, 0.06, 0.20),
                ], fallbackStops: [
                    (c(0.05, 0.90, 0.50), 0), (c(0.15, 0.85, 0.70), 0.5), (c(0.04, 0.06, 0.20), 1),
                ], fallbackAngle: 180),
                // Prism Burst — rainbow refraction: every color at full saturation
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.3, 0),   SIMD2(1, 0),
                    SIMD2(0, 0.55), SIMD2(0.7, 0.5),  SIMD2(1, 0.45),
                    SIMD2(0, 1),    SIMD2(0.4, 1),   SIMD2(1, 1),
                ], colors: [
                    c(0.20, 0.40, 1.0),  c(1.0, 0.60, 0.10), c(1.0, 0.25, 0.50),
                    c(0.10, 0.85, 0.70), c(1.0, 0.95, 0.50), c(0.90, 0.20, 0.80),
                    c(0.15, 0.90, 0.35), c(0.95, 0.80, 0.15), c(0.60, 0.10, 0.95),
                ], fallbackStops: [
                    (c(0.20, 0.40, 1.0), 0), (c(1.0, 0.95, 0.50), 0.5), (c(0.60, 0.10, 0.95), 1),
                ]),
                // Velvet Night — dark burgundy/plum with rose-gold glow
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.55, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.55), SIMD2(0.3, 0.4),  SIMD2(1, 0.5),
                    SIMD2(0, 1),    SIMD2(0.65, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.25, 0.05, 0.15), c(0.40, 0.08, 0.20), c(0.30, 0.06, 0.25),
                    c(0.35, 0.10, 0.18), c(0.95, 0.65, 0.50), c(0.45, 0.12, 0.35),
                    c(0.20, 0.05, 0.15), c(0.60, 0.30, 0.30), c(0.25, 0.08, 0.22),
                ], fallbackStops: [
                    (c(0.25, 0.05, 0.15), 0), (c(0.95, 0.65, 0.50), 0.5), (c(0.25, 0.08, 0.22), 1),
                ]),
                // Cosmic Reef — deep space with teal/coral/gold nebula clouds
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.65, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.4),  SIMD2(0.25, 0.65), SIMD2(1, 0.55),
                    SIMD2(0, 1),    SIMD2(0.55, 1),  SIMD2(1, 1),
                ], colors: [
                    c(0.06, 0.04, 0.20), c(0.15, 0.60, 0.70), c(0.08, 0.08, 0.30),
                    c(0.90, 0.45, 0.30), c(0.10, 0.10, 0.25), c(0.20, 0.50, 0.80),
                    c(1.0, 0.80, 0.25),  c(0.06, 0.06, 0.22), c(0.12, 0.35, 0.65),
                ], fallbackStops: [
                    (c(0.06, 0.04, 0.20), 0), (c(0.90, 0.45, 0.30), 0.4), (c(1.0, 0.80, 0.25), 1),
                ]),
                // Ember Glow — searing warm gradient: gold/coral/crimson
                meshStyle(points: [
                    SIMD2(0, 0),    SIMD2(0.45, 0),  SIMD2(1, 0),
                    SIMD2(0, 0.6),  SIMD2(0.7, 0.4),  SIMD2(1, 0.5),
                    SIMD2(0, 1),    SIMD2(0.35, 1),  SIMD2(1, 1),
                ], colors: [
                    c(1.0, 0.85, 0.35), c(1.0, 0.65, 0.25), c(1.0, 0.50, 0.30),
                    c(1.0, 0.55, 0.20), c(0.95, 0.40, 0.35), c(0.90, 0.30, 0.45),
                    c(0.80, 0.20, 0.25), c(0.90, 0.30, 0.30), c(0.75, 0.15, 0.40),
                ], fallbackStops: [
                    (c(1.0, 0.85, 0.35), 0), (c(0.95, 0.40, 0.35), 0.5), (c(0.75, 0.15, 0.40), 1),
                ]),
            ])
        }

        // Linear gradients
        s.append(contentsOf: [
            // Warm / sunset / orange
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 1.00, green: 0.60, blue: 0.15, alpha: 1), 0),
                (NSColor(calibratedRed: 0.98, green: 0.35, blue: 0.30, alpha: 1), 0.45),
                (NSColor(calibratedRed: 0.85, green: 0.18, blue: 0.45, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.98, green: 0.82, blue: 0.68, alpha: 1), 0),
                (NSColor(calibratedRed: 0.95, green: 0.60, blue: 0.55, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.90, green: 0.25, blue: 0.10, alpha: 1), 0),
                (NSColor(calibratedRed: 0.95, green: 0.55, blue: 0.05, alpha: 1), 0.5),
                (NSColor(calibratedRed: 1.00, green: 0.85, blue: 0.20, alpha: 1), 1),
            ], angle: 135),

            // Blues / cool
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.10, green: 0.70, blue: 0.95, alpha: 1), 0),
                (NSColor(calibratedRed: 0.22, green: 0.40, blue: 0.90, alpha: 1), 0.55),
                (NSColor(calibratedRed: 0.35, green: 0.20, blue: 0.80, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.72, green: 0.90, blue: 0.98, alpha: 1), 0),
                (NSColor(calibratedRed: 0.50, green: 0.75, blue: 0.95, alpha: 1), 1),
            ], angle: 160),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.05, green: 0.15, blue: 0.55, alpha: 1), 0),
                (NSColor(calibratedRed: 0.15, green: 0.35, blue: 0.85, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.30, green: 0.60, blue: 0.95, alpha: 1), 1),
            ], angle: 150),

            // Pink / purple / vibrant
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.98, green: 0.40, blue: 0.55, alpha: 1), 0),
                (NSColor(calibratedRed: 0.90, green: 0.30, blue: 0.70, alpha: 1), 0.4),
                (NSColor(calibratedRed: 0.60, green: 0.25, blue: 0.90, alpha: 1), 0.75),
                (NSColor(calibratedRed: 0.35, green: 0.30, blue: 0.95, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.95, green: 0.25, blue: 0.45, alpha: 1), 0),
                (NSColor(calibratedRed: 0.92, green: 0.50, blue: 0.55, alpha: 1), 1),
            ], angle: 150),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.75, green: 0.65, blue: 0.95, alpha: 1), 0),
                (NSColor(calibratedRed: 0.90, green: 0.78, blue: 0.98, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.98, green: 0.20, blue: 0.60, alpha: 1), 0),
                (NSColor(calibratedRed: 0.90, green: 0.50, blue: 0.15, alpha: 1), 0.3),
                (NSColor(calibratedRed: 0.20, green: 0.90, blue: 0.60, alpha: 1), 0.6),
                (NSColor(calibratedRed: 0.25, green: 0.50, blue: 0.98, alpha: 1), 1),
            ], angle: 135),

            // Greens / nature
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.05, green: 0.45, blue: 0.30, alpha: 1), 0),
                (NSColor(calibratedRed: 0.10, green: 0.60, blue: 0.40, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.50, alpha: 1), 1),
            ], angle: 150),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.10, green: 0.75, blue: 0.50, alpha: 1), 0),
                (NSColor(calibratedRed: 0.15, green: 0.55, blue: 0.80, alpha: 1), 0.35),
                (NSColor(calibratedRed: 0.40, green: 0.30, blue: 0.85, alpha: 1), 0.65),
                (NSColor(calibratedRed: 0.70, green: 0.25, blue: 0.75, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.55, green: 0.90, blue: 0.20, alpha: 1), 0),
                (NSColor(calibratedRed: 0.30, green: 0.75, blue: 0.35, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.15, green: 0.60, blue: 0.45, alpha: 1), 1),
            ], angle: 135),

            // Multicolor / dreamy
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.55, green: 0.85, blue: 0.98, alpha: 1), 0),
                (NSColor(calibratedRed: 0.75, green: 0.60, blue: 0.95, alpha: 1), 0.35),
                (NSColor(calibratedRed: 0.95, green: 0.45, blue: 0.70, alpha: 1), 0.7),
                (NSColor(calibratedRed: 0.98, green: 0.55, blue: 0.40, alpha: 1), 1),
            ], angle: 150),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.95, green: 0.30, blue: 0.30, alpha: 1), 0),
                (NSColor(calibratedRed: 0.95, green: 0.70, blue: 0.20, alpha: 1), 0.25),
                (NSColor(calibratedRed: 0.30, green: 0.85, blue: 0.40, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.30, green: 0.60, blue: 0.95, alpha: 1), 0.75),
                (NSColor(calibratedRed: 0.70, green: 0.30, blue: 0.90, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.15, green: 0.10, blue: 0.35, alpha: 1), 0),
                (NSColor(calibratedRed: 0.45, green: 0.20, blue: 0.60, alpha: 1), 0.4),
                (NSColor(calibratedRed: 0.85, green: 0.40, blue: 0.50, alpha: 1), 0.7),
                (NSColor(calibratedRed: 0.95, green: 0.70, blue: 0.40, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.40, green: 0.90, blue: 0.85, alpha: 1), 0),
                (NSColor(calibratedRed: 0.50, green: 0.65, blue: 0.98, alpha: 1), 0.35),
                (NSColor(calibratedRed: 0.80, green: 0.50, blue: 0.95, alpha: 1), 0.65),
                (NSColor(calibratedRed: 0.95, green: 0.60, blue: 0.80, alpha: 1), 1),
            ], angle: 120),

            // Dark / moody
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.05, green: 0.05, blue: 0.15, alpha: 1), 0),
                (NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.30, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.20, green: 0.15, blue: 0.45, alpha: 1), 1),
            ], angle: 150),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.02, green: 0.05, blue: 0.12, alpha: 1), 0),
                (NSColor(calibratedRed: 0.05, green: 0.15, blue: 0.30, alpha: 1), 0.4),
                (NSColor(calibratedRed: 0.10, green: 0.35, blue: 0.50, alpha: 1), 0.75),
                (NSColor(calibratedRed: 0.15, green: 0.50, blue: 0.55, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.03, green: 0.03, blue: 0.03, alpha: 1), 0),
                (NSColor(calibratedRed: 0.15, green: 0.15, blue: 0.15, alpha: 1), 1),
            ], angle: 135),

            // Clean / neutral / light
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.96, green: 0.96, blue: 0.97, alpha: 1), 0),
                (NSColor(calibratedRed: 0.90, green: 0.91, blue: 0.93, alpha: 1), 1),
            ], angle: 160),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.98, green: 0.96, blue: 0.90, alpha: 1), 0),
                (NSColor(calibratedRed: 0.95, green: 0.90, blue: 0.80, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.30, green: 0.35, blue: 0.42, alpha: 1), 0),
                (NSColor(calibratedRed: 0.45, green: 0.50, blue: 0.58, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.60, green: 0.65, blue: 0.72, alpha: 1), 1),
            ], angle: 135),
            BeautifyStyle(stops: [
                (NSColor(calibratedRed: 0.15, green: 0.15, blue: 0.18, alpha: 1), 0),
                (NSColor(calibratedRed: 0.25, green: 0.25, blue: 0.30, alpha: 1), 0.5),
                (NSColor(calibratedRed: 0.35, green: 0.35, blue: 0.40, alpha: 1), 1),
            ], angle: 150),
        ])

        // Extra non-mesh gradients
        let c = { (r: CGFloat, g: CGFloat, b: CGFloat) in NSColor(calibratedRed: r, green: g, blue: b, alpha: 1) }
        s.append(contentsOf: [
            BeautifyStyle(stops: [(c(0.0, 0.6, 0.4), 0), (c(0.1, 0.85, 0.6), 0.5), (c(0.0, 0.5, 0.3), 1)], angle: 135),
            BeautifyStyle(stops: [(c(0.7, 0.1, 0.2), 0), (c(0.9, 0.2, 0.3), 0.5), (c(0.55, 0.05, 0.15), 1)], angle: 150),
            BeautifyStyle(stops: [(c(0.1, 0.15, 0.5), 0), (c(0.2, 0.3, 0.75), 0.5), (c(0.05, 0.1, 0.4), 1)], angle: 120),
            BeautifyStyle(stops: [(c(0.85, 0.75, 0.55), 0), (c(0.95, 0.88, 0.7), 0.5), (c(0.75, 0.65, 0.45), 1)], angle: 135),
            BeautifyStyle(stops: [(c(0.95, 0.95, 0.95), 0), (c(1.0, 1.0, 1.0), 0.5), (c(0.92, 0.92, 0.92), 1)], angle: 180),
            BeautifyStyle(stops: [(c(0.05, 0.05, 0.05), 0), (c(0.12, 0.12, 0.12), 0.5), (c(0.0, 0.0, 0.0), 1)], angle: 180),
        ])

        return s
    }()

    // MARK: - Render

    static func render(image: NSImage, config: BeautifyConfig) -> NSImage {
        // Snapped windows always use the dedicated renderer (no synthetic chrome needed)
        if config.isWindowSnap {
            return renderSnappedWindow(image: image, config: config)
        }
        switch config.mode {
        case .window:
            return renderWindow(image: image, config: config)
        case .rounded:
            return renderRounded(image: image, config: config)
        }
    }

    /// A rasterized Beautify background and point-based frame settings, ready for a render queue.
    nonisolated struct PaperBackground: @unchecked Sendable {
        let pixels: CGImage
        let imageSize: NSSize
        let contentSize: NSSize
        let padding: CGFloat
        let shadowRadius: CGFloat
        let shadowAlpha: CGFloat
        let shadowOffset: CGFloat
        let contactRadius: CGFloat
        let contactAlpha: CGFloat
        let contactOffset: CGFloat
    }

    nonisolated struct PaperShadow: Sendable {
        let radius: CGFloat
        let alpha: CGFloat
        let offset: CGFloat
        let contactRadius: CGFloat
        let contactAlpha: CGFloat
        let contactOffset: CGFloat
    }

    nonisolated static let stitchPaperShadow = PaperShadow(radius: 10, alpha: 0.18, offset: 4,
        contactRadius: 2, contactAlpha: 0.14, contactOffset: 1)

    /// Projected paper uses its own alpha outline and the selected Beautify background.
    /// Window chrome would paint over the perspective cutouts, so it is never added here.
    static func renderPaper(image: NSImage, config: BeautifyConfig) -> NSImage? {
        guard let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let background = preparePaperBackground(imageSize: image.size, pixelWidth: pixels.width,
                  pixelHeight: pixels.height, config: config),
              let finished = renderPaper(image: pixels, background: background) else { return nil }
        return NSImage(cgImage: finished, size: background.imageSize)
    }

    /// SwiftUI mesh gradients and NSImage drawing stay on the main actor during preparation.
    static func preparePaperBackground(imageSize: NSSize, pixelWidth: Int, pixelHeight: Int,
                                       config: BeautifyConfig) -> PaperBackground? {
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0, pixelWidth > 0, pixelHeight > 0,
              config.padding.isFinite, config.padding >= 0,
              config.shadowRadius.isFinite, config.shadowRadius >= 0 else { return nil }
        let size = NSSize(width: imageSize.width + config.padding * 2,
                          height: imageSize.height + config.padding * 2)
        let scaleX = CGFloat(pixelWidth) / imageSize.width
        let scaleY = CGFloat(pixelHeight) / imageSize.height
        let rawWidth = (size.width * scaleX).rounded()
        let rawHeight = (size.height * scaleY).rounded()
        guard rawWidth.isFinite, rawHeight.isFinite, rawWidth > 0, rawHeight > 0,
              rawWidth <= 32_000, rawHeight <= 32_000,
              rawWidth * rawHeight <= StitchDocument.maximumPixels,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: Int(rawWidth), height: Int(rawHeight),
                  bitsPerComponent: 8, bytesPerRow: Int(rawWidth) * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var frozenConfig = config
        if frozenConfig.backgroundEnabled, frozenConfig.customBackgroundImage != nil, frozenConfig.cachedBackgroundCGImage == nil {
            frozenConfig.prepareBackgroundCache()
        }
        if frozenConfig.backgroundEnabled, frozenConfig.customBackgroundImage != nil, frozenConfig.cachedBackgroundCGImage == nil { return nil }
        let mesh = frozenConfig.backgroundEnabled
            ? prerenderBackground(config: frozenConfig, width: Int(rawWidth), height: Int(rawHeight)) : nil
        context.scaleBy(x: rawWidth / size.width, y: rawHeight / size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        paintCanvasBackground(in: NSRect(origin: .zero, size: size), config: frozenConfig,
                               context: context, prerenderedMesh: mesh)
        NSGraphicsContext.restoreGraphicsState()
        guard let pixels = context.makeImage() else { return nil }
        return PaperBackground(pixels: pixels, imageSize: size, contentSize: imageSize,
            padding: config.padding, shadowRadius: config.shadowRadius,
            shadowAlpha: shadowAlpha(for: config.shadowRadius), shadowOffset: shadowOffset(for: config.shadowRadius),
            contactRadius: contactShadowBlur(for: config.shadowRadius),
            contactAlpha: contactShadowAlpha(for: config.shadowRadius),
            contactOffset: contactShadowOffset(for: config.shadowRadius))
    }

    /// The folded sheet has a fixed physical shadow and compact breathing room.
    /// Background choice and background blur are the only inherited Beautify settings.
    static func prepareStitchPaperBackground(imageSize: NSSize, pixelWidth: Int, pixelHeight: Int,
                                            config: BeautifyConfig) -> PaperBackground? {
        guard config.backgroundBlur.isFinite, (0...50).contains(config.backgroundBlur) else { return nil }
        let backgroundConfig = ScreenshotPresentation.paperBackgroundConfig(config)
        guard let background = preparePaperBackground(imageSize: imageSize,
            pixelWidth: pixelWidth, pixelHeight: pixelHeight, config: backgroundConfig) else { return nil }
        let shadow = stitchPaperShadow
        return PaperBackground(pixels: background.pixels, imageSize: background.imageSize,
            contentSize: background.contentSize, padding: background.padding,
            shadowRadius: shadow.radius, shadowAlpha: shadow.alpha, shadowOffset: shadow.offset,
            contactRadius: shadow.contactRadius, contactAlpha: shadow.contactAlpha, contactOffset: shadow.contactOffset)
    }

    private nonisolated static let paperShadowContext = CIContext(options: [.cacheIntermediates: false])

    /// Draw alpha-derived shadows only. The paper's translucent edges are composited once.
    nonisolated static func renderPaper(image: CGImage, background: PaperBackground) -> CGImage? {
        let width = background.pixels.width, height = background.pixels.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                  bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let pixelRect = CGRect(x: 0, y: 0, width: width, height: height)
        context.draw(background.pixels, in: pixelRect)
        let scaleX = CGFloat(width) / background.imageSize.width
        let scaleY = CGFloat(height) / background.imageSize.height
        let paperRect = CGRect(x: background.padding * scaleX, y: background.padding * scaleY,
            width: background.contentSize.width * scaleX, height: background.contentSize.height * scaleY)

        if background.shadowRadius > 0 {
            let paper = CIImage(cgImage: image).transformed(by: CGAffineTransform(
                a: paperRect.width / CGFloat(image.width), b: 0, c: 0,
                d: paperRect.height / CGFloat(image.height), tx: paperRect.minX, ty: paperRect.minY))
            func drawShadow(radius: CGFloat, alpha: CGFloat, offset: CGFloat) -> Bool {
                let black = paper.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
                    "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ])
                let shadow = black.transformed(by: CGAffineTransform(translationX: 0, y: -offset * scaleY))
                    .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius * scaleX])
                    .cropped(to: pixelRect)
                guard let pixels = paperShadowContext.createCGImage(shadow, from: pixelRect,
                    format: .RGBA8, colorSpace: colorSpace) else { return false }
                context.draw(pixels, in: pixelRect)
                return true
            }
            guard drawShadow(radius: background.shadowRadius, alpha: background.shadowAlpha,
                             offset: background.shadowOffset),
                  drawShadow(radius: background.contactRadius, alpha: background.contactAlpha,
                             offset: background.contactOffset) else { return nil }
        }
        context.draw(image, in: paperRect)
        return context.makeImage()
    }

    /// Where `render(image:config:)` draws the source image inside its output.
    /// Every style insets it by the padding; the window style's title bar sits
    /// above it, so the content is not centered in that output.
    static func contentRect(forImageSize size: NSSize, config: BeautifyConfig) -> NSRect {
        NSRect(x: config.padding, y: config.padding, width: size.width, height: size.height)
    }

    static func shadowAlpha(for radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        let t = min(max(radius / 100, 0), 1)
        return 0.42 + t * 0.38
    }

    static func contactShadowAlpha(for radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        let t = min(max(radius / 100, 0), 1)
        return 0.20 + t * 0.30
    }

    static func shadowOffset(for radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        return min(4 + radius * 0.35, 18)
    }

    static func contactShadowOffset(for radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        return min(2 + radius * 0.12, 10)
    }

    static func contactShadowBlur(for radius: CGFloat) -> CGFloat {
        guard radius > 0 else { return 0 }
        return min(4 + radius * 0.18, 16)
    }

    /// Fill the beautify canvas, or leave it clear when the background is off.
    private static func paintCanvasBackground(in rect: NSRect, config: BeautifyConfig, context: CGContext, prerenderedMesh: CGImage?) {
        guard config.backgroundEnabled else {
            context.clear(rect)
            return
        }
        drawGradientBackground(in: rect, config: config, context: context, prerenderedMesh: prerenderedMesh)
    }

    /// Draw a rounded-clipped image with its drop shadow cast from the image's
    /// OWN rounded edge — no separate opaque caster fill. This avoids the thin
    /// rim that the fill-a-rounded-rect approach leaves around the screenshot
    /// (a white/black hairline at the rounded edge with shadow > 0).
    ///
    /// Technique: each shadow pass sets the CG shadow, opens a transparency
    /// layer, draws the rounded image into it, and closes the layer — so the
    /// shadow emanates from the composited rounded alpha exactly. A final pass
    /// draws the image with no shadow (crisp). `context` is the current CGContext.
    static func drawRoundedImageWithShadow(_ image: NSImage, clipPath: NSBezierPath, in rect: NSRect,
                                           shadowRadius: CGFloat, context: CGContext) {
        func drawRoundedImage() {
            context.saveGState()
            clipPath.addClip()
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1.0)
            context.restoreGState()
        }

        if shadowRadius > 0 {
            // Ambient shadow pass
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -shadowOffset(for: shadowRadius)),
                blur: shadowRadius,
                color: NSColor.black.withAlphaComponent(shadowAlpha(for: shadowRadius)).cgColor)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawRoundedImage()
            context.endTransparencyLayer()
            context.restoreGState()

            // Contact (tighter) shadow pass
            context.saveGState()
            context.setShadow(
                offset: CGSize(width: 0, height: -contactShadowOffset(for: shadowRadius)),
                blur: contactShadowBlur(for: shadowRadius),
                color: NSColor.black.withAlphaComponent(contactShadowAlpha(for: shadowRadius)).cgColor)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            drawRoundedImage()
            context.endTransparencyLayer()
            context.restoreGState()
        }

        // Crisp image on top, no shadow.
        drawRoundedImage()
    }

    static func drawShadowedPath(_ path: NSBezierPath, radius: CGFloat) {
        guard radius > 0 else { return }

        // Used by window mode, where the caster IS the opaque light window body,
        // so a white fill matches the window's own edge. (Plain mode uses
        // drawRoundedImageWithShadow instead, which casts the shadow from the
        // screenshot's rounded alpha so there is no caster rim at all.)
        NSGraphicsContext.saveGraphicsState()
        let contact = NSShadow()
        contact.shadowColor = NSColor.black.withAlphaComponent(contactShadowAlpha(for: radius))
        contact.shadowBlurRadius = contactShadowBlur(for: radius)
        contact.shadowOffset = NSSize(width: 0, height: -contactShadowOffset(for: radius))
        contact.set()
        NSColor.white.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        let ambient = NSShadow()
        ambient.shadowColor = NSColor.black.withAlphaComponent(shadowAlpha(for: radius))
        ambient.shadowBlurRadius = radius
        ambient.shadowOffset = NSSize(width: 0, height: -shadowOffset(for: radius))
        ambient.set()
        NSColor.white.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Pre-render the mesh gradient for a given size (call before entering NSImage drawing handlers
    /// to avoid calling @MainActor-isolated SwiftUI ImageRenderer from a non-isolated closure).
    static func prerenderBackground(config: BeautifyConfig, width: Int, height: Int) -> CGImage? {
        if config.isCustomBackground { return nil }
        let style = config.style
        if #available(macOS 15.0, *), let mesh = style.meshDef {
            return renderMeshGradient(mesh, width: width, height: height)
        }
        return nil
    }

    /// Draw just the background gradient (or custom image) into a rect (for live overlay preview).
    /// Pass `prerenderedMesh` from `prerenderBackground()` when calling from inside an NSImage drawing handler.
    static func drawGradientBackground(in rect: NSRect, config: BeautifyConfig, context: CGContext, prerenderedMesh: CGImage? = nil) {
        // Custom image background
        if config.isCustomBackground {
            // Use pre-rendered CGImage if available (fast path for live preview)
            if let cached = config.cachedBackgroundCGImage {
                let imgW = CGFloat(cached.width)
                let imgH = CGFloat(cached.height)
                let scaleX = rect.width / imgW
                let scaleY = rect.height / imgH
                let fillScale = max(scaleX, scaleY)
                let drawW = imgW * fillScale
                let drawH = imgH * fillScale
                let drawRect = CGRect(
                    x: rect.minX + (rect.width - drawW) / 2,
                    y: rect.minY + (rect.height - drawH) / 2,
                    width: drawW, height: drawH)
                context.saveGState()
                context.clip(to: rect)
                context.draw(cached, in: drawRect)
                context.restoreGState()
                return
            }
            // Fallback: no cache (e.g. final render), process from NSImage
            if let bgImage = config.customBackgroundImage {
                var imageToDraw = bgImage
                if config.backgroundBlur > 0, let cgImg = bgImage.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    let ciImage = CIImage(cgImage: cgImg)
                    if let filter = CIFilter(name: "CIGaussianBlur") {
                        filter.setValue(ciImage, forKey: kCIInputImageKey)
                        filter.setValue(config.backgroundBlur, forKey: kCIInputRadiusKey)
                        let ciCtx = CIContext()
                        if let output = filter.outputImage,
                           let blurredCG = ciCtx.createCGImage(output, from: ciImage.extent) {
                            imageToDraw = NSImage(cgImage: blurredCG, size: bgImage.size)
                        }
                    }
                }
                let imgSize = imageToDraw.size
                let scaleX = rect.width / imgSize.width
                let scaleY = rect.height / imgSize.height
                let fillScale = max(scaleX, scaleY)
                let drawW = imgSize.width * fillScale
                let drawH = imgSize.height * fillScale
                let drawRect = NSRect(
                    x: rect.minX + (rect.width - drawW) / 2,
                    y: rect.minY + (rect.height - drawH) / 2,
                    width: drawW, height: drawH)
                context.saveGState()
                context.clip(to: rect)
                imageToDraw.draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
                context.restoreGState()
                return
            }
        }

        // Use pre-rendered mesh gradient if provided
        if let meshImage = prerenderedMesh {
            context.draw(meshImage, in: rect)
            return
        }

        let style = config.style

        // Mesh gradient path (macOS 15+) — only reached from callers that don't pre-render (e.g. overlay preview)
        if #available(macOS 15.0, *), let mesh = style.meshDef {
            if let cgImage = renderMeshGradient(mesh, width: Int(rect.width), height: Int(rect.height)) {
                context.draw(cgImage, in: rect)
                return
            }
        }

        // Linear gradient fallback
        let colors = style.stops.map { $0.0.cgColor } as CFArray
        var locations = style.stops.map { $0.1 }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!

        guard let gradient = CGGradient(colorsSpace: cs, colors: colors, locations: &locations) else { return }

        // Convert angle (degrees) to start/end points within the rect
        let radians = style.angle * .pi / 180
        let dx = cos(radians)
        let dy = sin(radians)
        let cx = rect.midX
        let cy = rect.midY
        // Project to rect edges
        let halfW = rect.width / 2
        let halfH = rect.height / 2
        let scale = max(abs(dx) > 0.001 ? halfW / abs(dx) : .greatestFiniteMagnitude,
                        abs(dy) > 0.001 ? halfH / abs(dy) : .greatestFiniteMagnitude)
        let len = min(scale, hypot(halfW, halfH))
        let start = CGPoint(x: cx - dx * len, y: cy - dy * len)
        let end = CGPoint(x: cx + dx * len, y: cy + dy * len)

        context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    /// Render a SwiftUI MeshGradient offscreen into a CGImage (macOS 15+).
    /// Must be called from the main thread (uses SwiftUI ImageRenderer).
    @available(macOS 15.0, *)
    static func renderMeshGradient(_ mesh: MeshGradientDef, width: Int, height: Int) -> CGImage? {
        let w = max(width, 1)
        let h = max(height, 1)

        let swiftUIColors = mesh.colors.map { Color(nsColor: $0) }
        let view = MeshGradient(
            width: mesh.width,
            height: mesh.height,
            points: mesh.points,
            colors: swiftUIColors
        )
        .frame(width: CGFloat(w), height: CGFloat(h))

        return MainActor.assumeIsolated {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1.0
            return renderer.cgImage
        }
    }

    /// Render a mesh gradient swatch for the picker (cached-friendly small size)
    @available(macOS 15.0, *)
    static func renderMeshSwatch(_ mesh: MeshGradientDef, size: CGFloat) -> NSImage? {
        guard let cgImage = renderMeshGradient(mesh, width: Int(size * 2), height: Int(size * 2)) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: size, height: size))
    }

    // MARK: - Window mode (macOS title bar chrome)

    /// Quartz can restrict a gradient and Gaussian shadows to small rectangular
    /// clips. An even-odd path spanning the canvas still shades its bounding box.
    /// The opaque window body covers the center, including behind translucent captures.
    private static func visibleBackdrop(in canvas: CGRect, behind interior: CGRect, context: CGContext) -> [CGRect] {
        let transform = context.ctm
        guard transform.b == 0, transform.c == 0, !interior.isEmpty else { return [canvas] }
        let target = context.convertToDeviceSpace(interior)
        guard target.width >= 2, target.height >= 2, target.width * target.height >= 262_144 else { return [canvas] }
        // Round inward to device pixels so neighboring clips meet without
        // gaps or double-blending, even with fractional padding and scale.
        let left = ceil(target.minX), bottom = ceil(target.minY)
        let hidden = context.convertToUserSpace(CGRect(x: left, y: bottom,
            width: floor(target.maxX) - left, height: floor(target.maxY) - bottom)).intersection(canvas)
        guard !hidden.isEmpty, !hidden.isNull else { return [canvas] }
        return [
            CGRect(x: canvas.minX, y: canvas.minY, width: canvas.width, height: hidden.minY - canvas.minY),
            CGRect(x: canvas.minX, y: hidden.maxY, width: canvas.width, height: canvas.maxY - hidden.maxY),
            CGRect(x: canvas.minX, y: hidden.minY, width: hidden.minX - canvas.minX, height: hidden.height),
            CGRect(x: hidden.maxX, y: hidden.minY, width: canvas.maxX - hidden.maxX, height: hidden.height),
        ].filter { !$0.isEmpty }
    }

    static func renderWindow(image: NSImage, config: BeautifyConfig, skipHiddenBackdrop: Bool = true) -> NSImage {
        let imgSize = image.size
        let padding = config.padding
        let windowCornerRadius = config.cornerRadius
        let shadowRadius = config.shadowRadius
        let titleBarHeight: CGFloat = 28

        let windowWidth = imgSize.width
        let windowHeight = imgSize.height + titleBarHeight

        let totalWidth = windowWidth + padding * 2
        let totalHeight = windowHeight + padding * 2

        // Pre-render mesh gradient outside the drawing handler to avoid @MainActor isolation issues
        let prerenderedMesh = config.backgroundEnabled
            ? prerenderBackground(config: config, width: Int(totalWidth), height: Int(totalHeight))
            : nil

        var success = false
        let result = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else {
                return true
            }

            let bgRect = NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
            let windowX = padding, windowY = padding
            let windowRect = NSRect(x: padding, y: padding, width: windowWidth, height: windowHeight)
            let windowPath = NSBezierPath(roundedRect: windowRect, xRadius: windowCornerRadius, yRadius: windowCornerRadius)
            let interior = windowRect.insetBy(dx: windowCornerRadius + 1, dy: windowCornerRadius + 1)
            let strips = skipHiddenBackdrop ? visibleBackdrop(in: bgRect, behind: interior, context: context) : [bgRect]
            for strip in strips {
                context.saveGState()
                context.clip(to: strip)
                paintCanvasBackground(in: bgRect, config: config, context: context, prerenderedMesh: prerenderedMesh)
                if shadowRadius > 0 { drawShadowedPath(windowPath, radius: shadowRadius) }
                context.restoreGState()
            }

            // Draw window background clipped
            context.saveGState()
            windowPath.addClip()

            NSColor(white: 0.97, alpha: 1.0).setFill()
            NSBezierPath(rect: windowRect).fill()

            // Title bar
            let titleBarRect = NSRect(x: windowX, y: windowY + windowHeight - titleBarHeight, width: windowWidth, height: titleBarHeight)
            NSColor(white: 0.94, alpha: 1.0).setFill()
            NSBezierPath(rect: titleBarRect).fill()

            // Separator
            NSColor(white: 0.82, alpha: 1.0).setFill()
            NSBezierPath(rect: NSRect(x: windowX, y: titleBarRect.minY - 0.5, width: windowWidth, height: 0.5)).fill()

            // Traffic lights
            let buttonY = titleBarRect.midY
            let buttonRadius: CGFloat = 6
            let buttonStartX = windowX + 14
            let buttonSpacing: CGFloat = 20

            let trafficLights: [(NSColor, NSColor)] = [
                (NSColor(calibratedRed: 1.0, green: 0.38, blue: 0.35, alpha: 1.0),
                 NSColor(calibratedRed: 0.85, green: 0.25, blue: 0.22, alpha: 1.0)),
                (NSColor(calibratedRed: 1.0, green: 0.75, blue: 0.25, alpha: 1.0),
                 NSColor(calibratedRed: 0.85, green: 0.60, blue: 0.15, alpha: 1.0)),
                (NSColor(calibratedRed: 0.30, green: 0.80, blue: 0.35, alpha: 1.0),
                 NSColor(calibratedRed: 0.20, green: 0.65, blue: 0.25, alpha: 1.0)),
            ]

            for (i, (fill, ring)) in trafficLights.enumerated() {
                let cx = buttonStartX + CGFloat(i) * buttonSpacing
                let circleRect = NSRect(x: cx - buttonRadius, y: buttonY - buttonRadius, width: buttonRadius * 2, height: buttonRadius * 2)
                fill.setFill()
                NSBezierPath(ovalIn: circleRect).fill()
                ring.setStroke()
                let border = NSBezierPath(ovalIn: circleRect.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 0.5
                border.stroke()
            }

            // Screenshot image
            let imageRect = contentRect(forImageSize: imgSize, config: config)
            image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)

            context.restoreGState()

            success = true
            return true
        }
        if !success {
            // Force the drawing handler to run so we can check `success`
            _ = result.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return success ? result : image
    }

    // MARK: - Snapped window mode (native window chrome, no synthetic title bar)

    /// Renders a snapped window: the image already contains the native window chrome
    /// (title bar, traffic lights, rounded corners). We just place it on the gradient
    /// background with a drop shadow — no synthetic elements needed.
    private static func renderSnappedWindow(image: NSImage, config: BeautifyConfig) -> NSImage {
        let imgSize = image.size
        let padding = config.padding
        let shadowRadius = config.shadowRadius
        // macOS window corner radius is 10pt
        let nativeCornerRadius: CGFloat = 10

        let totalWidth = imgSize.width + padding * 2
        let totalHeight = imgSize.height + padding * 2

        // Pre-render mesh gradient outside the drawing handler to avoid @MainActor isolation issues
        let prerenderedMesh = config.backgroundEnabled
            ? prerenderBackground(config: config, width: Int(totalWidth), height: Int(totalHeight))
            : nil

        var success = false
        let result = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return true }

            // Gradient background. With it off, the window's own alpha shapes the shadow.
            let bgRect = NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
            context.saveGState()
            paintCanvasBackground(in: bgRect, config: config, context: context, prerenderedMesh: prerenderedMesh)
            context.restoreGState()

            let imageRect = contentRect(forImageSize: imgSize, config: config)

            // Draw the window image with shadow on top of the gradient.
            // The image has transparent corners, so the gradient shows through naturally.
            if shadowRadius > 0 {
                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -contactShadowOffset(for: shadowRadius)),
                    blur: contactShadowBlur(for: shadowRadius),
                    color: NSColor.black.withAlphaComponent(contactShadowAlpha(for: shadowRadius)).cgColor)
                image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                context.restoreGState()

                context.saveGState()
                context.setShadow(
                    offset: CGSize(width: 0, height: -shadowOffset(for: shadowRadius)),
                    blur: shadowRadius,
                    color: NSColor.black.withAlphaComponent(shadowAlpha(for: shadowRadius)).cgColor)
                image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                context.restoreGState()
            }
            image.draw(in: imageRect, from: .zero, operation: .sourceOver, fraction: 1.0)

            success = true
            return true
        }
        if !success {
            _ = result.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return success ? result : image
    }

    // MARK: - Rounded mode (just rounded corners, no title bar)

    private static func renderRounded(image: NSImage, config: BeautifyConfig) -> NSImage {
        let imgSize = image.size
        let padding = config.padding
        let cornerRadius = config.cornerRadius
        let shadowRadius = config.shadowRadius

        let totalWidth = imgSize.width + padding * 2
        let totalHeight = imgSize.height + padding * 2

        // Pre-render mesh gradient outside the drawing handler to avoid @MainActor isolation issues
        let prerenderedMesh = config.backgroundEnabled
            ? prerenderBackground(config: config, width: Int(totalWidth), height: Int(totalHeight))
            : nil

        var success = false
        let result = NSImage(size: NSSize(width: totalWidth, height: totalHeight), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else {
                return true
            }

            // Gradient background — fill entire canvas, no outer rounding.
            // With the background off, the padding stays clear and the shadow remains.
            let bgRect = NSRect(x: 0, y: 0, width: totalWidth, height: totalHeight)
            context.saveGState()
            paintCanvasBackground(in: bgRect, config: config, context: context, prerenderedMesh: prerenderedMesh)
            context.restoreGState()

            let imageRect = contentRect(forImageSize: imgSize, config: config)
            let clipPath = NSBezierPath(roundedRect: imageRect, xRadius: cornerRadius, yRadius: cornerRadius)
            drawRoundedImageWithShadow(image, clipPath: clipPath, in: imageRect,
                                       shadowRadius: shadowRadius, context: context)

            success = true
            return true
        }
        if !success {
            _ = result.cgImage(forProposedRect: nil, context: nil, hints: nil)
        }
        return success ? result : image
    }
}
