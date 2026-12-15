import CoreGraphics
import Foundation

/// Samples the already-composited screenshot and explicitly retained, sanitized
/// cut textures. It never reaches back into the source captures.
nonisolated enum StitchAccordionWarp {
    nonisolated struct PaperColor: Sendable {
        /// Premultiplied sRGB components in 0...1, matching the raster renderer.
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        var cgColor: CGColor {
            CGColor(srgbRed: alpha > 0 ? red / alpha : 0,
                    green: alpha > 0 ? green / alpha : 0,
                    blue: alpha > 0 ? blue / alpha : 0, alpha: alpha)
        }
    }

    /// Shared by the layer preview and the native renderer. Only a small window
    /// around a seam in the composited image is rasterized, never the source captures.
    static func paperColor(image: CGImage, sample: CGPoint, documentBounds: CGRect) -> PaperColor? {
        guard let window = sampleWindow(sample: sample, bounds: documentBounds,
                                        width: image.width, height: image.height),
              let crop = image.cropping(to: CGRect(x: window.x, y: window.y,
                                                  width: window.width, height: window.height)),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: window.width, height: window.height,
                  bitsPerComponent: 8, bytesPerRow: window.width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        // CGImage cropping uses pixel rows. Translating the full image in a
        // small Quartz context would sample its mirrored vertical window.
        context.draw(crop, in: CGRect(x: 0, y: 0, width: window.width, height: window.height))
        return dominantColor(data.assumingMemoryBound(to: UInt8.self), width: window.width,
                             window: SampleWindow(x: 0, y: 0, width: window.width, height: window.height))
    }

    static func render(_ image: CGImage, projection: StitchAccordionProjection) -> CGImage? {
        guard projection.hasProjectedOutput else { return image }
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 30_000, height <= 30_000,
              width * height <= 100_000_000,
              let dimensions = projection.outputPixelDimensions(pixelWidth: width, pixelHeight: height),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let source = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                  bytesPerRow: width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let destination = CGContext(data: nil, width: dimensions.width, height: dimensions.height, bitsPerComponent: 8,
                  bytesPerRow: dimensions.width * 4, space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let sourceData = source.data, let destinationData = destination.data else { return nil }
        source.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        nonisolated(unsafe) let input = sourceData.assumingMemoryBound(to: UInt8.self)
        nonisolated(unsafe) let output = destinationData.assumingMemoryBound(to: UInt8.self)
        let bounds = projection.documentBounds
        let outputBounds = projection.outputBounds
        let outputWidth = dimensions.width, outputHeight = dimensions.height
        let scaleX = CGFloat(width) / bounds.width, scaleY = CGFloat(height) / bounds.height
        let textureDensity = min(scaleX, scaleY)
        var textures: [ObjectIdentifier: TextureRaster] = [:]
        var textureScales: [ObjectIdentifier: CGFloat] = [:]
        var texturePixels = 0
        for face in projection.faces {
            guard let texture = face.paperTexture else { continue }
            guard texture.isValid, face.vertices.allSatisfy({ vertex in
                guard let uv = vertex.paperUV else { return false }
                return uv.x.isFinite && uv.y.isFinite && (0...1).contains(uv.x) && (0...1).contains(uv.y)
            }) else { return nil }
            let identity = ObjectIdentifier(texture.image)
            guard let materialDensity = materialDensity(face) else { return nil }
            textureScales[identity] = max(textureScales[identity] ?? 0, min(1, textureDensity / materialDensity))
        }
        for face in projection.faces {
            guard let texture = face.paperTexture else { continue }
            let identity = ObjectIdentifier(texture.image)
            guard textures[identity] == nil, let scale = textureScales[identity] else { continue }
            guard let size = textureRasterDimensions(width: texture.image.width, height: texture.image.height,
                                                     outputDensity: scale) else { return nil }
            texturePixels += size.width * size.height
            guard texturePixels <= 100_000_000,
                  let raster = TextureRaster(image: texture.image, width: size.width, height: size.height,
                                             colorSpace: colorSpace) else { return nil }
            textures[identity] = raster
        }
        var colors: [SampleWindow: PaperColor] = [:]
        nonisolated(unsafe) let rasterFaces = projection.faces.compactMap { face -> RasterFace? in
            guard face.isFrontFacing || face.paperSample != nil else { return nil }
            let paperColor: PaperColor?
            if face.paperTexture == nil, let sample = face.paperSample {
                guard let window = sampleWindow(sample: sample, bounds: bounds, width: width, height: height) else { return nil }
                if let existing = colors[window] { paperColor = existing }
                else {
                    let color = dominantColor(input, width: width, window: window)
                    colors[window] = color; paperColor = color
                }
            } else { paperColor = nil }
            let a = CGPoint(x: (face.a.projected.x - outputBounds.minX) * scaleX,
                            y: (face.a.projected.y - outputBounds.minY) * scaleY)
            let b = CGPoint(x: (face.b.projected.x - outputBounds.minX) * scaleX,
                            y: (face.b.projected.y - outputBounds.minY) * scaleY)
            let c = CGPoint(x: (face.c.projected.x - outputBounds.minX) * scaleX,
                            y: (face.c.projected.y - outputBounds.minY) * scaleY)
            let denominator = (b.y - c.y) * (a.x - c.x) + (c.x - b.x) * (a.y - c.y)
            guard denominator.isFinite, abs(denominator) > 0.000000001 else { return nil }
            let x0 = max(0, Int(floor(min(a.x, b.x, c.x) - 0.5)))
            let x1 = min(outputWidth - 1, Int(ceil(max(a.x, b.x, c.x) + 0.5)))
            let y0 = max(0, Int(floor(min(a.y, b.y, c.y) - 0.5)))
            let y1 = min(outputHeight - 1, Int(ceil(max(a.y, b.y, c.y) + 0.5)))
            guard x1 >= x0, y1 >= y0 else { return nil }
            let texture = face.paperTexture.flatMap { textures[ObjectIdentifier($0.image)] }
            return RasterFace(face: face, paperColor: paperColor, texture: texture, a: a, b: b, c: c, denominator: denominator,
                              edgeA: abs(denominator) / hypot(b.x - c.x, b.y - c.y),
                              edgeB: abs(denominator) / hypot(c.x - a.x, c.y - a.y),
                              edgeC: abs(denominator) / hypot(a.x - b.x, a.y - b.y),
                              x0: x0, x1: x1, y0: y0, y1: y1)
        }
        guard !rasterFaces.isEmpty else { return nil }
        let enteringOrder = rasterFaces.indices.sorted {
            rasterFaces[$0].y0 != rasterFaces[$1].y0
                ? rasterFaces[$0].y0 < rasterFaces[$1].y0 : $0 < $1
        }
        // Each band owns its output rows and a scanline of depth. Textures and
        // triangle order are immutable until all bands finish.
        let maxBands = min(ProcessInfo.processInfo.activeProcessorCount, 12)
        let bandCount = outputWidth * outputHeight < 131_072 ? 1 : min(maxBands, (outputHeight + 31) / 32)
        DispatchQueue.concurrentPerform(iterations: bandCount) { band in
            let firstRow = band * outputHeight / bandCount
            let endRow = (band + 1) * outputHeight / bandCount
            var nextFace = 0, activeFaces: [Int] = []
            // Resolve occlusion with a single scanline of depth, rather than a second
            // full-canvas image or a canvas allocation for every folded face.
            var nearestDepth = [CGFloat](repeating: .infinity, count: outputWidth)
            for y in firstRow..<endRow {
                for x in 0..<outputWidth { nearestDepth[x] = .infinity }
                activeFaces.removeAll { rasterFaces[$0].y1 < y }
                while nextFace < enteringOrder.count, rasterFaces[enteringOrder[nextFace]].y0 <= y {
                    let entering = enteringOrder[nextFace]
                    if rasterFaces[entering].y1 >= y { activeFaces.append(entering) }
                    nextFace += 1
                }
                for index in activeFaces {
                    rasterFaces[index].render(row: y, output: output + y * outputWidth * 4,
                                              depth: &nearestDepth, source: input, width: width, height: height,
                                              origin: bounds.origin, scaleX: scaleX, scaleY: scaleY)
                }
            }
        }
        // Raw sample pointers borrow decoded CGContext storage. Keep every
        // owning context alive through the final scanline in optimized builds.
        return withExtendedLifetime((source, textures)) { destination.makeImage() }
    }

    /// A bounded preview or animation never decodes a native cut strip into a
    /// second full-size buffer. Native-density Copy keeps every captured pixel.
    static func textureRasterDimensions(width: Int, height: Int,
                                        outputDensity: CGFloat) -> (width: Int, height: Int)? {
        guard width > 0, height > 0, width <= 30_000, height <= 30_000,
              width * height <= 100_000_000, outputDensity.isFinite, outputDensity > 0 else { return nil }
        let scale = min(1, outputDensity)
        func extent(_ value: CGFloat) -> Int {
            // UV/rest arithmetic can turn an exact 120px extent into
            // 120.00000000000016. An extra pixel changes the texture's sampling
            // grid. Snap numerical noise before preserving genuine fractions.
            let nearest = value.rounded()
            let snapped = abs(value - nearest) < 0.0000001 ? nearest : value
            return max(1, Int(ceil(snapped)))
        }
        return (extent(CGFloat(width) * scale), extent(CGFloat(height) * scale))
    }

    /// Already-bounded animation materials have fewer pixels per physical paper
    /// point. Their density keeps the rasterizer from downsampling them twice.
    private static func materialDensity(_ face: StitchAccordionProjection.Face) -> CGFloat? {
        guard let texture = face.paperTexture else { return nil }
        guard let a = face.a.paperUV, let b = face.b.paperUV, let c = face.c.paperUV else { return nil }
        let restWidth = max(face.a.rest.x, face.b.rest.x, face.c.rest.x) - min(face.a.rest.x, face.b.rest.x, face.c.rest.x)
        let restHeight = max(face.a.rest.y, face.b.rest.y, face.c.rest.y) - min(face.a.rest.y, face.b.rest.y, face.c.rest.y)
        let uvWidth = max(a.x, b.x, c.x) - min(a.x, b.x, c.x)
        let uvHeight = max(a.y, b.y, c.y) - min(a.y, b.y, c.y)
        guard restWidth > 0, restHeight > 0, uvWidth > 0, uvHeight > 0 else { return nil }
        let density = min(texture.source.width * uvWidth / restWidth, texture.source.height * uvHeight / restHeight)
        return density.isFinite && density > 0 ? density : nil
    }

    /// The CGContext retains the decoded buffer for the entire render. Faces
    /// share one raster per material image even when their source crops differ.
    private nonisolated struct TextureRaster {
        let context: CGContext
        let width: Int
        let height: Int
        let scaleX: CGFloat
        let scaleY: CGFloat
        let pixels: UnsafePointer<UInt8>

        init?(image: CGImage, width: Int, height: Int, colorSpace: CGColorSpace) {
            guard let context = CGContext(data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            self.context = context
            self.width = width; self.height = height
            scaleX = CGFloat(width) / CGFloat(image.width)
            scaleY = CGFloat(height) / CGFloat(image.height)
            pixels = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
        }
    }

    private nonisolated struct SampleWindow: Hashable {
        let x: Int
        let y: Int
        let width: Int
        let height: Int
    }

    private static func sampleWindow(sample: CGPoint, bounds: CGRect, width: Int, height: Int) -> SampleWindow? {
        guard sample.x.isFinite, sample.y.isFinite, bounds.minX.isFinite, bounds.minY.isFinite,
              bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0,
              width > 0, height > 0, width <= 30_000, height <= 30_000 else { return nil }
        let sx = CGFloat(width) / bounds.width, sy = CGFloat(height) / bounds.height
        let px = (sample.x - bounds.minX) * sx, py = (sample.y - bounds.minY) * sy
        guard px.isFinite, py.isFinite else { return nil }
        let x = Int(max(0, min(CGFloat(width - 1), px))), y = Int(max(0, min(CGFloat(height - 1), py)))
        let rx = Int(max(2, min(96, ceil(24 * sx)))), ry = Int(max(2, min(96, ceil(24 * sy))))
        let x0 = max(0, x - rx), y0 = max(0, y - ry)
        return SampleWindow(x: x0, y: y0, width: min(width, x + rx) - x0, height: min(height, y + ry) - y0)
    }

    private nonisolated struct ColorBucket {
        var count = 0
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
    }

    /// A bounded local mode estimator rejects contrasting text and borders.
    /// Alpha participates in the mode, so empty canvas stays transparent.
    private static func dominantColor(_ pixels: UnsafePointer<UInt8>, width: Int, window: SampleWindow) -> PaperColor {
        var buckets: [UInt32: ColorBucket] = [:]
        let nx = min(25, window.width), ny = min(25, window.height)
        for row in 0..<ny {
            let y = window.y + min(window.height - 1, Int((CGFloat(row) + 0.5) * CGFloat(window.height) / CGFloat(ny)))
            for column in 0..<nx {
                let x = window.x + min(window.width - 1, Int((CGFloat(column) + 0.5) * CGFloat(window.width) / CGFloat(nx)))
                let offset = (y * width + x) * 4
                let alpha = CGFloat(pixels[offset + 3])
                func quantized(_ value: UInt8) -> UInt32 {
                    UInt32(alpha > 0 ? min(255, CGFloat(value) * 255 / alpha) / 16 : 0)
                }
                let key = quantized(pixels[offset]) << 12 | quantized(pixels[offset + 1]) << 8
                    | quantized(pixels[offset + 2]) << 4 | UInt32(pixels[offset + 3] / 16)
                var bucket = buckets[key, default: ColorBucket()]
                bucket.count += 1
                bucket.red += CGFloat(pixels[offset]); bucket.green += CGFloat(pixels[offset + 1])
                bucket.blue += CGFloat(pixels[offset + 2]); bucket.alpha += alpha
                buckets[key] = bucket
            }
        }
        let selected = buckets.sorted { $0.key < $1.key }.max { $0.value.count < $1.value.count }!.value
        let divisor = CGFloat(selected.count) * 255
        return PaperColor(red: selected.red / divisor, green: selected.green / divisor,
                          blue: selected.blue / divisor, alpha: selected.alpha / divisor)
    }

    private nonisolated struct RasterFace {
        let face: StitchAccordionProjection.Face
        let paperColor: PaperColor?
        let texture: TextureRaster?
        let a: CGPoint
        let b: CGPoint
        let c: CGPoint
        let denominator: CGFloat
        let edgeA: CGFloat
        let edgeB: CGFloat
        let edgeC: CGFloat
        let x0: Int
        let x1: Int
        let y0: Int
        let y1: Int

        /// Each weight is linear in x. Clip the row to the intersection of the
        /// three half-planes, leaving room for exterior antialiasing. Round out
        /// and let the original coverage test decide ties at shared edges.
        private func span(at y: CGFloat) -> ClosedRange<Int>? {
            var lo = CGFloat(x0) + 0.5, hi = CGFloat(x1) + 0.5
            func clip(slope: CGFloat, intercept: CGFloat, edge: CGFloat, bit: Int) {
                guard abs(slope) > 1e-12 else { return }
                let limit = face.boundaryEdges & bit == 0 ? -1e-8 : -0.501 / edge
                let x = c.x + (limit - intercept) / slope
                if slope > 0 { lo = max(lo, x) }
                else { hi = min(hi, x) }
            }
            let dxA = (b.y - c.y) / denominator, dxB = (c.y - a.y) / denominator
            let base = weights(CGPoint(x: c.x, y: y))
            clip(slope: dxA, intercept: base.x, edge: edgeA, bit: 1)
            clip(slope: dxB, intercept: base.y, edge: edgeB, bit: 2)
            clip(slope: -dxA - dxB, intercept: base.z, edge: edgeC, bit: 4)
            guard lo <= hi else { return nil }
            return Int(floor(lo - 0.5))...Int(ceil(hi - 0.5))
        }

        func render(row: Int, output: UnsafeMutablePointer<UInt8>, depth: inout [CGFloat],
                    source: UnsafePointer<UInt8>, width: Int, height: Int,
                    origin: CGPoint, scaleX: CGFloat, scaleY: CGFloat) {
            let y = CGFloat(row) + 0.5
            guard let range = span(at: y) else { return }
            // Pick a material once per row. Keeping the interpolation order in
            // Double preserves half-channel ties on partially transparent pixels.
            if let color = paperColor {
                draw(range, y: y, output: output, depth: &depth) { _, _, _, _, coverage in
                    let light = 255 * face.shade * coverage
                    return SIMD4(Double(color.red * light), Double(color.green * light),
                                 Double(color.blue * light), Double(color.alpha * 255 * coverage))
                }
            } else if let material = face.paperTexture, let texture,
                      let a = face.a.paperUV, let b = face.b.paperUV, let c = face.c.paperUV {
                let crop = material.source
                let minX = crop.minX * texture.scaleX, minY = crop.minY * texture.scaleY
                let maxX = max(minX, crop.maxX * texture.scaleX - 1)
                let maxY = max(minY, crop.maxY * texture.scaleY - 1)
                draw(range, y: y, output: output, depth: &depth) { wa, wb, wc, total, coverage in
                    let u = (wa * a.x + wb * b.x + wc * c.x) / total
                    let v = (wa * a.y + wb * b.y + wc * c.y) / total
                    let sx = (crop.minX + (material.horizontalFlipped ? 1 - u : u) * crop.width) * texture.scaleX - 0.5
                    let sy = (crop.minY + (material.verticalFlipped ? 1 - v : v) * crop.height) * texture.scaleY - 0.5
                    return sample(texture.pixels, width: texture.width, height: texture.height,
                                  x: max(minX, min(maxX, sx)), y: max(minY, min(maxY, sy)), coverage: coverage)
                }
            } else {
                let a = face.a.source, b = face.b.source, c = face.c.source
                draw(range, y: y, output: output, depth: &depth) { wa, wb, wc, total, coverage in
                    let sx = ((wa * a.x + wb * b.x + wc * c.x) / total - origin.x) * scaleX - 0.5
                    let sy = ((wa * a.y + wb * b.y + wc * c.y) / total - origin.y) * scaleY - 0.5
                    return sample(source, width: width, height: height, x: sx, y: sy, coverage: coverage)
                }
            }
        }

        @inline(__always)
        private func draw(_ range: ClosedRange<Int>, y: CGFloat, output: UnsafeMutablePointer<UInt8>,
                          depth: inout [CGFloat],
                          color: (CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) -> SIMD4<Double>) {
            for x in range {
                let point = CGPoint(x: CGFloat(x) + 0.5, y: y)
                let center = weights(point)
                guard containsInterior(center), let coverage = coverage(at: point, center: center),
                      coverage > 0 else { continue }
                let wa = center.x / face.a.depth, wb = center.y / face.b.depth, wc = center.z / face.c.depth
                let total = wa + wb + wc
                guard total > 0 else { continue }
                let distance = 1 / total
                guard distance < depth[x] - 1e-9 else { continue }
                let rgba = color(wa, wb, wc, total, coverage)
                let alpha = rgba.w
                let offset = x * 4
                output[offset] = UInt8(max(0, min(alpha, rgba.x)).rounded())
                output[offset + 1] = UInt8(max(0, min(alpha, rgba.y)).rounded())
                output[offset + 2] = UInt8(max(0, min(alpha, rgba.z)).rounded())
                output[offset + 3] = UInt8(max(0, min(255, alpha)).rounded())
                depth[x] = distance
            }
        }

        @inline(__always)
        private func sample(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int,
                            x: CGFloat, y: CGFloat, coverage: CGFloat) -> SIMD4<Double> {
            let sx = max(0, min(CGFloat(width - 1), x)), sy = max(0, min(CGFloat(height - 1), y))
            let left = Int(sx), top = Int(sy)
            let right = min(width - 1, left + 1), bottom = min(height - 1, top + 1)
            let fx = Double(sx - CGFloat(left)), fy = Double(sy - CGFloat(top))
            func rgba(_ x: Int, _ y: Int) -> SIMD4<Double> {
                let offset = (y * width + x) * 4
                return SIMD4(Double(pixels[offset]), Double(pixels[offset + 1]),
                             Double(pixels[offset + 2]), Double(pixels[offset + 3]))
            }
            let w00 = (1 - fx) * (1 - fy), w10 = fx * (1 - fy), w01 = (1 - fx) * fy, w11 = fx * fy
            let sample = rgba(left, top) * w00 + rgba(right, top) * w10
                + rgba(left, bottom) * w01 + rgba(right, bottom) * w11
            let shade = Double(face.shade)
            return sample * SIMD4(shade, shade, shade, 1) * Double(coverage)
        }

        func weights(_ point: CGPoint) -> StitchAccordionProjection.Weights {
            let wa = ((b.y - c.y) * (point.x - c.x) + (c.x - b.x) * (point.y - c.y)) / denominator
            let wb = ((c.y - a.y) * (point.x - c.x) + (a.x - c.x) * (point.y - c.y)) / denominator
            return .init(x: wa, y: wb, z: 1 - wa - wb)
        }

        /// Shared internal edges are sampled once at the pixel center. Antialiasing
        /// those edges independently would leave translucent lines between faces.
        func containsInterior(_ weights: StitchAccordionProjection.Weights) -> Bool {
            (face.boundaryEdges & 1 != 0 || weights.x >= -0.000000001)
                && (face.boundaryEdges & 2 != 0 || weights.y >= -0.000000001)
                && (face.boundaryEdges & 4 != 0 || weights.z >= -0.000000001)
        }

        func coverage(at point: CGPoint, center: StitchAccordionProjection.Weights) -> CGFloat? {
            guard face.boundaryEdges != 0 else { return 1 }
            // Fully interior pixels do not need subpixel work.
            if (face.boundaryEdges & 1 == 0 || center.x * edgeA >= 0.71)
                && (face.boundaryEdges & 2 == 0 || center.y * edgeB >= 0.71)
                && (face.boundaryEdges & 4 == 0 || center.z * edgeC >= 0.71) { return 1 }
            // A quarter-pixel corner sample moves less than half a pixel
            // along every edge normal. Entirely exterior pixels have zero coverage.
            if (face.boundaryEdges & 1 != 0 && center.x * edgeA < -0.5)
                || (face.boundaryEdges & 2 != 0 && center.y * edgeB < -0.5)
                || (face.boundaryEdges & 4 != 0 && center.z * edgeC < -0.5) { return nil }
            var covered = 0
            for dy in [CGFloat(-0.25), 0.25] {
                for dx in [CGFloat(-0.25), 0.25] {
                    let sample = weights(CGPoint(x: point.x + dx, y: point.y + dy))
                    if (face.boundaryEdges & 1 == 0 || sample.x >= 0)
                        && (face.boundaryEdges & 2 == 0 || sample.y >= 0)
                        && (face.boundaryEdges & 4 == 0 || sample.z >= 0) { covered += 1 }
                }
            }
            return CGFloat(covered) / 4
        }
    }
}
