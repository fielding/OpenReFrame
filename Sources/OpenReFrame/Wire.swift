// SPDX-License-Identifier: Apache-2.0
// Swift adaptation of CyanBridge's TuneBudsProtocol and TuneBudsPhotoAssembler.
// Changed to bound buffering and fail incomplete transfers. See NOTICE.
import Foundation
import ImageIO

public enum ReFrameError: Error, LocalizedError, Equatable {
    case connection(String)
    case invalid(String)
    case refused(command: UInt8, status: UInt8)
    case timeout(command: UInt8)
    case busy

    public var errorDescription: String? {
        switch self {
        case .connection(let message), .invalid(let message): return message
        case .refused(let cmd, let status):
            return String(format: "Command 0x%02X returned status %d.", cmd, status)
        case .timeout(let cmd):
            return String(format: "Timed out waiting for 0x%02X. Disconnect other companion apps and retry.", cmd)
        case .busy: return "Another operation is in progress."
        }
    }
}

enum Command: UInt8 {
    case info = 0x27, chip = 0xE0, camera = 0xE1, photo = 0xE3
    case stop = 0xE2, wifi = 0xE6, files = 0xE7, rtsp = 0xE8, wifiState = 0xEC
    case cameraFirmware = 0xE9, storage = 0xEA, counts = 0xEF

    func requests(_ payload: [UInt8], sequence: UInt8, limit: Int) throws -> [[UInt8]] {
        guard (6...260).contains(limit) else { throw ReFrameError.invalid("Invalid Bluetooth packet size.") }
        let size = limit - 5
        let count = max(1, (payload.count + size - 1) / size)
        guard count <= 16 else { throw ReFrameError.invalid("Command exceeds Bluetooth fragment limit.") }
        return (0..<count).map { index in
            let chunk = payload.dropFirst(index * size).prefix(size)
            let fragments = UInt8((count - 1) * 16 + index)
            let header: [UInt8] = [(sequence &+ UInt8(index)) & 15, rawValue, 1, fragments, UInt8(chunk.count)]
            return header + chunk
        }
    }

}

struct Message: Equatable {
    let command: UInt8
    let type: UInt8
    var payload: [UInt8]
}

/// RFCOMM reads may split or combine physical packets. The fragment index,
/// not the independent 4-bit transport counter, determines message order.
struct Decoder {
    private var buffer: [UInt8] = []
    private var pending: Message?
    private var expected: UInt8 = 0
    private var nextSequence: UInt8?
    private(set) var sequenceGaps = 0

    mutating func feed(_ bytes: [UInt8]) throws -> [Message] {
        guard bytes.count <= 512 * 1024 else { throw ReFrameError.invalid("Oversized read.") }
        buffer += bytes
        var result = [Message]()
        var i = 0
        defer { buffer.removeFirst(i) }
        while buffer.count - i >= 5 {
            // Discard unrelated assistant traffic without retaining its payload.
            if buffer[i] == 0x55 && buffer[i+1] == 0xAA {
                var end = i + 2
                while end + 1 < buffer.count && !(buffer[end] == 0xA5 && buffer[end+1] == 0x5A) {
                    end += 1
                }
                guard end - i <= 65536 else { throw ReFrameError.invalid("Oversized AI envelope.") }
                if end + 1 == buffer.count { break }
                i = end + 2
                continue
            }
            let cmd = buffer[i+1], type = buffer[i+2], fragment = buffer[i+3]
            guard (1...3).contains(type) else { throw ReFrameError.invalid("Invalid packet type.") }
            let end = i + 5 + Int(buffer[i+4])
            if end > buffer.count { break }
            let sequence = buffer[i] & 15
            if let nextSequence, sequence != nextSequence { sequenceGaps += 1 }
            nextSequence = (sequence + 1) & 15
            let index = fragment & 15, last = fragment >> 4
            if pending == nil && index == 0 {
                pending = Message(command: cmd, type: type, payload: [])
                expected = fragment
            }
            guard index <= last, fragment == expected, pending?.command == cmd, pending?.type == type else {
                throw ReFrameError.invalid("Missing or mismatched fragment.")
            }
            pending?.payload += buffer[(i+5)..<end]
            if index == last, let message = pending {
                result.append(message)
                pending = nil
            } else {
                expected += 1
            }
            i = end
        }
        return result
    }
}

func littleEndian(_ bytes: ArraySlice<UInt8>) -> UInt32 {
    bytes.reversed().reduce(0) { ($0 << 8) | UInt32($1) }
}

struct Photo {
    private var data = Data()
    var limit = 8 * 1024 * 1024
    private(set) var chunks = 0
    private(set) var unreportedLength = false

    // An E1769 can send four zero bytes after a JPEG with both markers.
    // In the absence of a usable length, require a complete, decodable JPEG.
    static func decodes(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              CGImageSourceGetStatus(source) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 24_000_000 else { return false }
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        return CGImageSourceCreateImageAtIndex(source, 0, options) != nil
            && CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    }

    mutating func append(_ payload: [UInt8]) throws -> Data? {
        guard let status = payload.first else { throw ReFrameError.invalid("Empty photo chunk.") }
        guard status <= 1 else {
            throw ReFrameError.refused(command: Command.photo.rawValue, status: status)
        }
        let chunk = payload.dropFirst()
        chunks += 1
        // Some cameras end with a separate little-endian byte count.
        if status == 0 && chunk.count == 4 && data.suffix(2) == Data([0xff, 0xd9]) {
            let declared = littleEndian(chunk)
            if declared == 0 {
                guard Self.decodes(data) else {
                    throw ReFrameError.invalid("JPEG trailer reported zero and ImageIO could not decode the image.")
                }
                unreportedLength = true
            } else if declared != data.count {
                throw ReFrameError.invalid("JPEG length mismatch. Trailer reports \(declared) bytes, received \(data.count) in \(chunks - 1) data chunks.")
            }
        } else {
            guard data.count + chunk.count <= limit else { throw ReFrameError.invalid("JPEG too large.") }
            data.append(contentsOf: chunk)
        }
        guard data.starts(with: [0xff]), data.count < 2 || data[1] == 0xd8 else {
            throw ReFrameError.invalid("Missing JPEG start marker.")
        }
        if status == 1 { return nil }
        guard data.count >= 4, data.suffix(2) == Data([0xff, 0xd9]) else {
            throw ReFrameError.invalid("Incomplete JPEG.")
        }
        return data
    }
}
