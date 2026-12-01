import Accelerate
import CoreGraphics
import Foundation
import zlib

/// PNG has one zlib stream. Independent, byte-aligned deflate blocks let large
/// clipboard images use several cores without decoding or resampling the image.
nonisolated enum ClipboardPNG {
    private struct Band {
        let bytes: Data
        let checksum: UInt
        let inputSize: Int
    }

    static func encode(_ image: CGImage) -> Data? {
        let width = image.width, height = image.height
        guard width > 0, height > 0, width <= 32_768, height <= 32_768,
              (262_144...32_000_000).contains(width * height),
              image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              image.alphaInfo == .premultipliedLast,
              image.byteOrderInfo == .orderDefault || image.byteOrderInfo == .order32Big,
              image.decode == nil, image.bytesPerRow == width * 4,
              let space = image.colorSpace, space.model == .rgb,
              let icc = space.copyICCData() as Data?, let profile = compressProfile(icc),
              let data = image.dataProvider?.data,
              CFDataGetLength(data) == image.bytesPerRow * height,
              let base = CFDataGetBytePtr(data) else { return nil }
        // All workers read the same retained provider and write separate result slots.
        let count = min(8, (height + 63) / 64)
        nonisolated(unsafe) let input = base
        let bands: [Band?] = withExtendedLifetime(data) {
            Array(unsafeUninitializedCapacity: count) { buffer, initialized in
                nonisolated(unsafe) let results = buffer.baseAddress!
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    let start = index * height / count
                    let end = (index + 1) * height / count
                    results.advanced(by: index).initialize(to: encodeBand(
                        input + start * width * 4, width: width, rows: end - start, final: end == height))
                }
                initialized = count
            }
        }
        guard bands.allSatisfy({ $0 != nil }) else { return nil }
        var header = Data()
        header.appendUInt32(UInt32(width))
        header.appendUInt32(UInt32(height))
        header.append(contentsOf: [8, 6, 0, 0, 0]) // 8-bit RGBA, no interlace
        var png = Data([137, 80, 78, 71, 13, 10, 26, 10])
        png.appendChunk("IHDR", header)
        var color = Data("ICC".utf8)
        color.append(contentsOf: [0, 0]) // name terminator and zlib compression method
        color.append(profile)
        png.appendChunk("iCCP", color)
        // RFC 1950: 32 KiB window, fastest compression, no preset dictionary.
        png.appendChunk("IDAT", Data([0x78, 0x01]))
        var checksum: UInt = 1
        for case let band? in bands {
            png.appendChunk("IDAT", band.bytes)
            checksum = adler32_combine(checksum, band.checksum, band.inputSize)
        }
        var trailer = Data()
        trailer.appendUInt32(UInt32(checksum))
        png.appendChunk("IDAT", trailer)
        png.appendChunk("IEND", Data())
        return png
    }

    private static func compressProfile(_ icc: Data) -> Data? {
        guard icc.count <= 4_194_304 else { return nil }
        var capacity = compressBound(UInt(icc.count))
        var result = Data(count: Int(capacity))
        let status = icc.withUnsafeBytes { source in
            result.withUnsafeMutableBytes { output in
                compress2(output.bindMemory(to: UInt8.self).baseAddress, &capacity,
                          source.bindMemory(to: UInt8.self).baseAddress, UInt(icc.count), Z_BEST_SPEED)
            }
        }
        guard status == Z_OK else { return nil }
        result.count = Int(capacity)
        return result
    }

    private static func encodeBand(_ pixels: UnsafePointer<UInt8>, width: Int, rows: Int, final: Bool) -> Band? {
        let pixelBytes = width * 4, rowBytes = pixelBytes + 1
        let size = rows * rowBytes
        guard let raw = calloc(size, 1) else { return nil }
        defer { free(raw) }
        let scanlines = raw.assumingMemoryBound(to: UInt8.self)
        var source = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: UInt(rows),
                                   width: UInt(width), rowBytes: pixelBytes)
        var dest = vImage_Buffer(data: raw + 1, height: UInt(rows), width: UInt(width), rowBytes: rowBytes)
        guard vImageUnpremultiplyData_RGBA8888(&source, &dest, vImage_Flags(kvImageDoNotTile)) == kvImageNoError else {
            return nil
        }
        // Predict bottom-up so each previous row still holds straight-alpha pixels.
        for y in stride(from: rows - 1, through: 0, by: -1) {
            let row = scanlines + y * rowBytes
            let color = row + 1
            if y > 0 {
                let previous = color - rowBytes
                if memcmp(color, previous, pixelBytes) == 0 {
                    row.pointee = 2
                    memset(color, 0, pixelBytes)
                    continue
                }
                if prefersUp(color, previous: previous, width: width) {
                    row.pointee = 2
                    subtractPredictor(from: color, predictor: previous, count: pixelBytes)
                    continue
                }
            }
            row.pointee = 1
            subtractPredictor(from: color + 4, predictor: color, count: pixelBytes - 4)
        }
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_BEST_SPEED, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        let capacity = Int(deflateBound(&stream, UInt(size))) + 16
        var bytes = Data(count: capacity)
        let status = bytes.withUnsafeMutableBytes { (output: UnsafeMutableRawBufferPointer) in
            stream.next_in = scanlines
            stream.avail_in = UInt32(size)
            stream.next_out = output.bindMemory(to: UInt8.self).baseAddress
            stream.avail_out = UInt32(capacity)
            return deflate(&stream, final ? Z_FINISH : Z_SYNC_FLUSH)
        }
        guard status == (final ? Z_STREAM_END : Z_OK), stream.avail_in == 0, stream.avail_out > 0 else { return nil }
        bytes.count = Int(stream.total_out)
        return Band(bytes: bytes, checksum: adler32(1, scanlines, UInt32(size)), inputSize: size)
    }
    /// Estimate filter residuals at evenly spaced pixels so gradients in
    /// either direction compress well without evaluating both full rows.
    private static func prefersUp(_ row: UnsafePointer<UInt8>, previous: UnsafePointer<UInt8>, width: Int) -> Bool {
        var up = 0, sub = 0
        for x in stride(from: 1, to: width, by: max(1, width / 32)) {
            for channel in 0..<4 {
                let i = x * 4 + channel
                up += abs(Int(Int8(bitPattern: row[i] &- previous[i])))
                sub += abs(Int(Int8(bitPattern: row[i] &- row[i - 4])))
            }
        }
        return up <= sub
    }

    private static func subtractPredictor(from row: UnsafeMutablePointer<UInt8>,
                                          predictor: UnsafePointer<UInt8>, count: Int) {
        // Sub reads four bytes to its left. Work backwards to keep the
        // predictor intact, including when its vector overlaps the output.
        var end = count
        while end >= 16 {
            end -= 16
            let target = UnsafeMutableRawPointer(row + end)
            let current = target.loadUnaligned(as: SIMD16<UInt8>.self)
            let predicted = UnsafeRawPointer(predictor + end).loadUnaligned(as: SIMD16<UInt8>.self)
            target.storeBytes(of: current &- predicted, as: SIMD16<UInt8>.self)
        }
        while end > 0 {
            end -= 1
            row[end] = row[end] &- predictor[end]
        }
    }

}

private extension Data {
    nonisolated mutating func appendUInt32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    nonisolated mutating func appendChunk(_ name: String, _ payload: Data) {
        appendUInt32(UInt32(payload.count))
        let type = Array(name.utf8)
        append(contentsOf: type)
        append(payload)
        let typeCRC = crc32(0, type, 4)
        let checksum = payload.isEmpty ? typeCRC : payload.withUnsafeBytes {
            crc32(typeCRC, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count))
        }
        appendUInt32(UInt32(checksum))
    }
}
