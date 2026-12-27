// SPDX-License-Identifier: Apache-2.0
// Swift adaptation of CyanBridge's TuneBudsProtocol and TuneBudsPhotoAssembler.
// Changed to bound buffering and fail incomplete transfers. See NOTICE.
import Foundation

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
    case cameraFirmware = 0xE9, storage = 0xEA, counts = 0xEF

    // Every request used here fits in one default 20-byte packet.
    func request(_ payload: [UInt8], sequence: UInt8) -> [UInt8] {
        precondition(payload.count <= 15)
        return [sequence & 15, rawValue, 1, 0, UInt8(payload.count)] + payload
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

    mutating func append(_ payload: [UInt8]) throws -> Data? {
        guard let status = payload.first else { throw ReFrameError.invalid("Empty photo chunk.") }
        guard status <= 1 else {
            throw ReFrameError.refused(command: Command.photo.rawValue, status: status)
        }
        let chunk = payload.dropFirst()
        // Some cameras end with a separate little-endian byte count.
        if status == 0 && chunk.count == 4 && data.suffix(2) == Data([0xff, 0xd9]) {
            guard littleEndian(chunk) == data.count else { throw ReFrameError.invalid("JPEG length mismatch.") }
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
