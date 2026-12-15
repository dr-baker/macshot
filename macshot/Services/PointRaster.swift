import AppKit

extension NSImage {
    /// Match the first TIFF page at one pixel per point. The caller bounds
    /// the allocation and translates the source into crop coordinates.
    /// Leave the transform at identity even when the crop size rounds up.
    func pointRaster(width: Int, height: Int, drawnIn destination: CGRect) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                                          | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return nil }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(in: destination, from: .zero, operation: .copy, fraction: 1)
        return context.makeImage()
    }
}
