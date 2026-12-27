// SPDX-License-Identifier: Apache-2.0
// Swift session using CyanBridge's TuneBuds command definitions. See NOTICE.
import Foundation

public struct Battery: Codable, Equatable, Sendable {
    public let percent: Int
    public let charging: Bool
}

public struct DeviceInfo: Codable, Equatable, Sendable {
    public let model: String?
    public let firmware: String?
    public let battery: Battery

    static func parseFields(_ bytes: [UInt8]) throws -> [UInt8: [UInt8]] {
        var rest = bytes[...]
        var fields = [UInt8: [UInt8]]()
        while !rest.isEmpty {
            guard rest.count >= 2 else { throw ReFrameError.invalid("Truncated field header.") }
            let key = rest.removeFirst(), length = Int(rest.removeFirst())
            guard rest.count >= length else { throw ReFrameError.invalid("Truncated field.") }
            fields[key] = Array(rest.prefix(length))
            rest = rest.dropFirst(length)
        }
        return fields
    }

    init(_ bytes: [UInt8]) throws {
        try self.init(fields: Self.parseFields(bytes))
    }

    init(fields: [UInt8: [UInt8]]) throws {
        guard let raw = fields[1]?.first, raw & 127 <= 100 else {
            throw ReFrameError.invalid("Missing or invalid battery value.")
        }
        battery = Battery(percent: Int(raw & 127), charging: raw & 128 != 0)
        if let value = fields[2], value.count == 4 {
            firmware = value.reversed().map(String.init).joined(separator: ".")
        } else { firmware = nil }
        model = fields[0x86].flatMap {
            let name = String(decoding: $0.filter { (32...126).contains($0) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : name
        }
    }
}

public struct CameraInfo: Codable, Equatable, Sendable {
    public let chipID: UInt8
    public let firmware: String
    public var chip: String {
        switch chipID {
        case 0: return "none"
        case 1: return "V821"
        case 2: return "W81x"
        case 3: return "Realtek"
        default: return "unknown (\(chipID))"
        }
    }
}

public struct MediaSummary: Codable, Equatable, Sendable {
    public let usedMiB, freeMiB, photos, videos, audio: UInt32
}

@MainActor protocol Link: AnyObject {
    func send(_ bytes: [UInt8]) throws
    func drain() throws -> [UInt8]
    func close()
}

/// A single serial connection. Await each operation before starting another.
/// Call close() when finished. A failed transaction closes the link so late
/// packets cannot be mistaken for the next command's reply.
@MainActor public final class ReFrame {
    private let link: Link
    private var sequence: UInt8 = 0
    private var decoder = Decoder()
    private var busy = false
    private var closed = false
    private let timeout: Duration
    private let trace: ((String) -> Void)?

    init(link: Link, timeout: Duration = .seconds(10), trace: ((String) -> Void)? = nil) {
        self.trace = trace
        self.link = link
        self.timeout = timeout
    }

    // Match TuneBudsSession.initialize(): the first request is FF (maximum
    // packet size) and A0 (AI kit support). No clock or configuration writes.
    static func start(link: Link, trace: ((String) -> Void)? = nil,
                      startupTimeout: Duration = .seconds(3)) async throws -> ReFrame {
        let session = ReFrame(link: link, trace: trace)
        do {
            trace?("startup: querying packet size and AI support")
            let fields: [UInt8: [UInt8]] = try await session.exchange(.info, [0xff, 0, 0xa0, 0],
                                                                      timeout: startupTimeout) { frame in
                guard frame.command == Command.info.rawValue, frame.type == 2 else { return nil }
                return try DeviceInfo.parseFields(frame.payload)
            }
            // All outgoing packets here are <= 11 bytes. No larger writes needed.
            trace?("startup: reply received, max packet \(fields[0xff]?.first.map(String.init) ?? "unknown")")
        } catch ReFrameError.timeout {
            // Some devices may omit this optional reply. Still try the requested operation.
            trace?("startup: no capability reply, continuing with default packet size")
        }
        return session
    }

    public func close() {
        closed = true
        link.close()
    }

    public func info() async throws -> DeviceInfo {
        try await transaction {
            try await self.readInfo([1, 2, 0x86])
        }
    }

    public func battery() async throws -> Battery {
        try await transaction {
            try await self.readInfo([1]).battery
        }
    }

    /// Reads the camera coprocessor ID and version without taking a picture.
    public func cameraInfo() async throws -> CameraInfo {
        try await transaction {
            let chip: UInt8 = try await self.exchange(.chip, [], timeout: self.timeout) { frame in
                guard frame.command == Command.chip.rawValue, frame.type == 2 else { return nil }
                guard let id = frame.payload.first else { throw ReFrameError.invalid("Missing camera ID.") }
                return id
            }
            let bytes = try await self.query(.cameraFirmware)
            let version = String(decoding: bytes.filter { (33...126).contains($0) }, as: UTF8.self)
            guard !version.isEmpty else { throw ReFrameError.invalid("Missing camera firmware version.") }
            return CameraInfo(chipID: chip, firmware: version)
        }
    }

    public func media() async throws -> MediaSummary {
        try await transaction {
            let space = try await self.query(.storage, expected: 8)
            let counts = try await self.query(.counts, expected: 12)
            return MediaSummary(usedMiB: littleEndian(space[0..<4]), freeMiB: littleEndian(space[4..<8]),
                                photos: littleEndian(counts[0..<4]), videos: littleEndian(counts[4..<8]),
                                audio: littleEndian(counts[8..<12]))
        }
    }

    /// Requests exactly one AI-mode JPEG over Bluetooth. No automatic retries.
    public func captureJPEG() async throws -> Data {
        try await transaction {
            var photo = Photo()
            let initialGaps = self.decoder.sequenceGaps
            defer {
                self.trace?("photo: \(photo.chunks) messages, \(self.decoder.sequenceGaps - initialGaps) transport sequence gaps")
            }
            var image: Data?
            var accepted = false
            return try await self.exchange(.camera, [1], timeout: .seconds(30)) { frame in
                if frame.type == 2 && frame.command == Command.camera.rawValue {
                    try Self.checkStatus(frame)
                    accepted = true
                } else if frame.type == 3 && frame.command == Command.photo.rawValue && image == nil {
                    image = try photo.append(frame.payload)
                    if photo.unreportedLength {
                        self.trace?("photo: zero length trailer, verified JPEG markers and ImageIO decode")
                    }
                }
                return accepted ? image : nil
            }
        }
    }

    private func transaction<T>(_ perform: () async throws -> T) async throws -> T {
        guard !closed else { throw ReFrameError.connection("Connection closed.") }
        guard !busy else { throw ReFrameError.busy }
        busy = true
        defer { busy = false }
        do { return try await perform() }
        catch {
            close()
            throw error
        }
    }

    private func readInfo(_ keys: [UInt8]) async throws -> DeviceInfo {
        try await exchange(.info, keys.flatMap { [$0, 0] }, timeout: timeout) { frame in
            guard frame.command == Command.info.rawValue && frame.type == 2 else { return nil }
            // A delayed capability reply also has opcode 0x27.
            let fields = try DeviceInfo.parseFields(frame.payload)
            if fields[1] == nil && (fields[0xff] != nil || fields[0xa0] != nil) { return nil }
            return try DeviceInfo(fields: fields)
        }
    }

    private static func checkStatus(_ frame: Message) throws {
        guard let status = frame.payload.first else { throw ReFrameError.invalid("Missing status.") }
        if status != 0 { throw ReFrameError.refused(command: frame.command, status: status) }
    }

    // Camera versions, storage and counts are separate notifications which may precede the acknowledgement.
    private func query(_ command: Command, expected: Int? = nil) async throws -> [UInt8] {
        var accepted = false
        var result: [UInt8]?
        return try await exchange(command, [], timeout: timeout) { frame in
            guard frame.command == command.rawValue else { return nil }
            if frame.type == 2 {
                try Self.checkStatus(frame)
                accepted = true
            } else if frame.type == 3 {
                if let expected, frame.payload.count != expected { throw ReFrameError.invalid("Invalid media data.") }
                result = frame.payload
            }
            return accepted ? result : nil
        }
    }

    private func exchange<T>(_ command: Command, _ payload: [UInt8], timeout: Duration,
                             consume: (Message) throws -> T?) async throws -> T {
        try Task.checkCancellation()
        guard !closed else { throw ReFrameError.connection("Connection closed.") }
        // Drain unsolicited traffic accumulated between calls, preserving framing.
        _ = try decoder.feed(link.drain())
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let packet = command.request(payload, sequence: sequence)
        trace?(String(format: "TX 0x%02X seq=%d bytes=%d", command.rawValue, sequence, packet.count))
        try link.send(packet)
        var received = 0
        var decoded = 0
        sequence = (sequence + 1) & 15
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let bytes = try link.drain()
            if bytes.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
                continue
            }
            received += bytes.count
            if command != .camera { trace?("RX \(bytes.count) bytes") }
            for frame in try decoder.feed(bytes) {
                decoded += 1
                if frame.command != Command.photo.rawValue || frame.payload.first != 1 {
                    trace?(String(format: "RX 0x%02X type=%d payload=%d", frame.command, frame.type, frame.payload.count))
                }
                if let result = try consume(frame) { return result }
            }
            await Task.yield()
        }
        trace?("timeout: received \(received) bytes, decoded \(decoded) messages")
        throw ReFrameError.timeout(command: command.rawValue)
    }
}
