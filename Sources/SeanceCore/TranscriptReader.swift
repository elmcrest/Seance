import Foundation
import libzstd

enum TranscriptReader {
    /// Streams plain or Zstandard transcript bytes until the consumer has enough.
    static func read(_ file: URL, until consume: (UnsafeRawBufferPointer) throws -> Bool) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let compressed = file.pathExtension == "zst"
        let decoder = compressed ? ZSTD_createDStream() : nil
        defer { if let decoder { ZSTD_freeDStream(decoder) } }
        if compressed, decoder == nil { throw CocoaError(.fileReadUnknown) }

        var output = [UInt8](repeating: 0, count: 128 * 1024)
        var frameRemaining = 0
        while true {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            let found = try chunk.withUnsafeBytes { bytes -> Bool in
                guard let decoder else { return try consume(bytes) }
                var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
                return try output.withUnsafeMutableBytes { buffer in
                    repeat {
                        try Task.checkCancellation()
                        var out = ZSTD_outBuffer(dst: buffer.baseAddress, size: buffer.count, pos: 0)
                        frameRemaining = ZSTD_decompressStream(decoder, &out, &input)
                        guard ZSTD_isError(frameRemaining) == 0 else { throw CocoaError(.fileReadCorruptFile) }
                        if try consume(UnsafeRawBufferPointer(rebasing: buffer[..<out.pos])) { return true }
                        if input.pos == input.size && out.pos < out.size { break }
                    } while input.pos < input.size || frameRemaining != 0
                    return false
                }
            }
            if found { return true }
        }
        guard frameRemaining == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return false
    }
}
