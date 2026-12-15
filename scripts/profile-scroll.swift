import CoreGraphics
import CryptoKit
import Foundation

@main
struct ScrollProfile {
    static func page(width: Int, height: Int) -> CGImage {
        var data = Data(count: width * height * 4)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    // Short dark strokes on light rows, with distinct line lengths.
                    let line = y / 23
                    let ink = y % 23 < 14 && x > 25 && x < width - 55 - line * 37 % 210
                        && (x + line * 13) % (9 + line % 7) > 2
                    let value = UInt8(ink ? (line * 7 + x / 9) % 80 : 246)
                    let i = (y * width + x) * 4
                    bytes[i] = value
                    bytes[i + 1] = value
                    bytes[i + 2] = value
                    bytes[i + 3] = 255
                }
            }
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: data as CFData)!, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func rendered(_ image: CGImage) -> CGContext {
        let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx
    }

    static func header(over image: CGImage) -> CGImage {
        let context = rendered(image)
        context.setFillColor(CGColor(gray: 0.18, alpha: 0.8))
        context.fill(CGRect(x: 0, y: image.height - 62, width: image.width, height: 62))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 28, y: image.height - 40, width: 90, height: 17))
        return context.makeImage()!
    }

    static func pixelDigest(_ image: CGImage) -> String {
        let ctx = rendered(image)
        let bytes = Data(bytes: ctx.data!, count: image.height * ctx.bytesPerRow)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let fixture = args.dropFirst().first ?? "page"
        guard args.count <= 2, ["page", "sticky-header"].contains(fixture),
              let iterations = Int(args.first ?? "5"), iterations > 0 else {
            FileHandle.standardError.write(Data("usage: profile-scroll [positive iteration count] [page|sticky-header]\n".utf8))
            exit(2)
        }
        let width = 1000, height = 720, shift = 129
        let original = page(width: width, height: height + shift)
        func crop(_ y: Int) -> CGImage {
            let frame = original.cropping(to: CGRect(x: 0, y: y, width: width, height: height))!
            return fixture == "sticky-header" ? header(over: frame) : frame
        }
        let first = crop(0), second = crop(shift)
        let previous = ScrollFrameMatcher.samples(of: first)!, current = ScrollFrameMatcher.samples(of: second)!
        var matches: [Double] = [], stitches: [Double] = []
        let expected = pixelDigest(fixture == "sticky-header" ? header(over: original) : original)
        func elapsed(since start: UInt64) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        }
        for trial in 0...iterations {
            let start = DispatchTime.now().uptimeNanoseconds
            let match = ScrollFrameMatcher.match(previous: previous, current: current)
            let matchTime = elapsed(since: start)
            precondition(match?.shift == shift, "incorrect scroll shift")
            let stitchStart = DispatchTime.now().uptimeNanoseconds
            let stitcher = ScrollStitcher(firstFrame: first)
            let outcome = stitcher.add(second)
            guard let output = stitcher.finish() else { preconditionFailure("Could not finish scroll capture") }
            let stitchTime = elapsed(since: stitchStart)
            precondition(outcome == .appended && output.height == original.height && pixelDigest(output) == expected,
                         "stitched pixels differ from original")
            if trial > 0 { matches.append(matchTime); stitches.append(stitchTime) }
        }
        func median(_ samples: [Double]) -> Double {
            let s = samples.sorted()
            return (s[(s.count - 1) / 2] + s[s.count / 2]) / 2
        }
        let result: [String: Any] = ["fixture": fixture, "iterations": iterations, "match_ms": median(matches), "stitch_ms": median(stitches),
                                     "width": width, "height": height, "shift": shift, "output_sha256": expected]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }
}
