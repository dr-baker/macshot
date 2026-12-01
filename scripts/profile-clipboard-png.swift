import AppKit
import CryptoKit
import Foundation
import ImageIO

@main
struct ClipboardPNGProfile {
    static func main() throws {
        let args = Array(CommandLine.arguments.dropFirst())
        let fixture = args.dropFirst().first ?? "ordinary"
        guard args.count <= 2, let iterations = Int(args.first ?? "5"), iterations > 0,
              ["ordinary", "retina", "translucent", "gradient"].contains(fixture) else {
            FileHandle.standardError.write(Data("usage: profile-clipboard-png [iterations] [ordinary|retina|translucent|gradient]\n".utf8))
            exit(2)
        }
        let width = fixture == "retina" ? 6016 : 1920
        let height = fixture == "retina" ? 3384 : 1080
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if fixture == "gradient" {
            let pixels = context.data!.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    pixels[i] = UInt8(truncatingIfNeeded: x)
                    pixels[i + 1] = UInt8(truncatingIfNeeded: y)
                    pixels[i + 2] = UInt8(truncatingIfNeeded: x + y)
                    pixels[i + 3] = 255
                }
            }
        } else {
            if fixture != "translucent" {
                context.setFillColor(CGColor(gray: 0.96, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            for y in stride(from: 0, to: height, by: 24) {
                for x in stride(from: 0, to: width, by: 120) {
                    let alpha = fixture == "translucent" ? CGFloat((x + y) % 255) / 255 : 1
                    context.setFillColor(CGColor(colorSpace: space, components: [
                        CGFloat((x + y) % 251) / 255, CGFloat((x * 3 + y) % 233) / 255,
                        CGFloat((x + y * 7) % 241) / 255, alpha])!)
                    context.fill(CGRect(x: x, y: y, width: 88, height: 8))
                }
            }
        }
        let source = context.makeImage()!
        let expected = digest(source, space: space)
        var samples = [Double]()
        var size = 0
        for trial in 0...iterations {
            try autoreleasepool {
                let start = DispatchTime.now().uptimeNanoseconds
                guard let data = ImageEncoder.encodeClipboardPNG(source) else { throw CocoaError(.fileWriteUnknown) }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                guard let decodedSource = CGImageSourceCreateWithData(data as CFData, nil),
                      let decoded = CGImageSourceCreateImageAtIndex(decodedSource, 0, nil),
                      decoded.colorSpace?.name == space.name, decoded.width == width, decoded.height == height,
                      digest(decoded, space: space) == expected else { throw CocoaError(.fileReadCorruptFile) }
                size = data.count
                if trial > 0 { samples.append(elapsed) }
            }
        }
        let times = samples.sorted()
        let median = (times[(times.count - 1) / 2] + times[times.count / 2]) / 2
        let report: [String: Any] = ["fixture": fixture, "iterations": iterations, "width": width,
            "height": height, "png_ms": median, "samples_ms": samples, "bytes": size, "output_sha256": expected]
        print(String(decoding: try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]), as: UTF8.self))
    }

    private static func digest(_ image: CGImage, space: CGColorSpace) -> String {
        let width = image.width, height = image.height
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        let data = Data(bytesNoCopy: context.data!, count: width * height * 4, deallocator: .none)
        return withExtendedLifetime(context) { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    }
}
