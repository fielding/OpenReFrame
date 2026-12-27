// SPDX-License-Identifier: Apache-2.0
import Foundation
import IOBluetooth

extension ReFrame {
    /// Returns only paired ReFrame devices. Does not start discovery or open a connection.
    public static func pairedDevices() -> [PairedDevice] {
        ClassicLink.paired.map { PairedDevice(name: $0.name ?? "", connected: $0.isConnected()) }
    }

    /// Connects to one previously paired headset using its live Serial Port service.
    public static func connect(named name: String? = nil) async throws -> ReFrame {
        let matches = ClassicLink.paired.filter { name == nil || $0.name == name }
        guard matches.count == 1, let device = matches.first else {
            throw ReFrameError.connection(matches.isEmpty
                ? "No matching paired ReFrame. Check macOS Bluetooth permission and run reframe list."
                : "Multiple matching glasses. Specify a unique exact name with --device.")
        }
        let link = ClassicLink()
        do {
            try await link.open(device)
            return ReFrame(link: link)
        } catch {
            link.close()
            throw error
        }
    }
}

public struct PairedDevice: Codable, Equatable, Sendable {
    public let name: String
    public let connected: Bool
}

@MainActor final class ClassicLink: NSObject, Link, IOBluetoothRFCOMMChannelDelegate {
    static func matches(_ name: String) -> Bool {
        let upper = name.uppercased()
        return upper == "REFRAME" || ["REFRAME-", "REFRAME ", "REFRAME_"].contains { upper.hasPrefix($0) }
    }

    static var paired: [IOBluetoothDevice] {
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        return devices.filter { matches($0.name ?? "") }
    }

    private var channel: IOBluetoothRFCOMMChannel?
    private var sdpStatus: IOReturn?
    private var incoming = [UInt8]()
    private var failure: ReFrameError?
    private var stopped = false

    private static func check(_ status: IOReturn, _ operation: String) throws {
        guard status == 0 else {
            throw ReFrameError.connection(String(format: "%@ failed (0x%08X).", operation, UInt32(bitPattern: status)))
        }
    }

    func open(_ device: IOBluetoothDevice) async throws {
        guard device.isConnected() else {
            throw ReFrameError.connection("Connect the glasses in macOS Bluetooth settings first.")
        }
        try Self.check(device.performSDPQuery(self), "Starting service discovery")
        try await wait(for: .seconds(15), device: device, phase: "service discovery") { sdpStatus != nil }
        guard let status = sdpStatus else { throw ReFrameError.connection("No service discovery result.") }
        try Self.check(status, "Service discovery")
        let uuid = IOBluetoothSDPUUID(uuid16: 0x1101)
        var id: BluetoothRFCOMMChannelID = 0
        guard let service = device.getServiceRecord(for: uuid),
              service.getRFCOMMChannelID(&id) == 0, (1...30).contains(id) else {
            throw ReFrameError.connection("No Bluetooth Serial Port service (1101) on this headset.")
        }
        var next: IOBluetoothRFCOMMChannel?
        try Self.check(device.openRFCOMMChannelAsync(&next, withChannelID: id, delegate: self), "Opening RFCOMM")
        guard let serial = next else { throw ReFrameError.connection("Missing RFCOMM channel.") }
        channel = serial
        if (serial.delegate() as AnyObject?) !== self {
            try Self.check(serial.setDelegate(self), "Registering Bluetooth callbacks")
        }
        // On some versions of macOS the channel opens without an open callback.
        try await wait(for: .seconds(25), device: device, phase: "RFCOMM open") { serial.isOpen() }
        guard serial.getID() == id else { throw ReFrameError.connection("Unexpected channel ID.") }
    }

    private func wait(for duration: Duration, device: IOBluetoothDevice, phase: String,
                      ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: duration)
        while true {
            try Task.checkCancellation()
            if let failure { throw failure }
            guard device.isConnected() else { throw ReFrameError.connection("Bluetooth disconnected.") }
            if ready() { return }
            guard ContinuousClock.now < deadline else {
                throw ReFrameError.connection("Timed out during \(phase). Disconnect the phone and reconnect the Mac.")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func send(_ bytes: [UInt8]) throws {
        if let failure { throw failure }
        guard let channel, channel.isOpen(), bytes.count <= channel.getMTU() else {
            throw ReFrameError.connection("Serial channel unavailable or packet too large.")
        }
        var packet = bytes
        let status = packet.withUnsafeMutableBytes { raw in
            channel.writeAsync(raw.baseAddress!, length: UInt16(raw.count), refcon: nil)
        }
        try Self.check(status, "Sending Bluetooth packet")
    }

    func drain() throws -> [UInt8] {
        if let failure { throw failure }
        guard !stopped else { throw ReFrameError.connection("Serial connection closed.") }
        defer { incoming = [] }
        return incoming
    }

    func close() {
        stopped = true
        incoming = []
        if let channel {
            _ = channel.setDelegate(nil)
            _ = channel.close()
        }
        channel = nil
    }

    @objc(sdpQueryComplete:status:)
    nonisolated func serviceReply(_ device: IOBluetoothDevice, status: IOReturn) {
        DispatchQueue.main.async { self.sdpStatus = status }
    }

    nonisolated func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel!, status: IOReturn) {
        if status != 0 {
            DispatchQueue.main.async { self.failure = .connection("RFCOMM open failed (\(status)).") }
        }
    }

    nonisolated func rfcommChannelWriteComplete(_ channel: IOBluetoothRFCOMMChannel!,
                                                refcon: UnsafeMutableRawPointer!, status: IOReturn) {
        if status != 0 {
            DispatchQueue.main.async { self.failure = .connection("RFCOMM write failed (\(status)).") }
        }
    }

    nonisolated func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel!,
                                      data ptr: UnsafeMutableRawPointer!, length n: Int) {
        guard n > 0, let ptr else { return }
        let copy = Array(UnsafeRawBufferPointer(start: ptr, count: n))
        DispatchQueue.main.async {
            guard !self.stopped, self.failure == nil else { return }
            guard self.incoming.count + copy.count <= 512 * 1024 else {
                self.failure = .invalid("Bluetooth input buffer full.")
                return
            }
            self.incoming += copy
        }
    }

    nonisolated func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel!) {
        DispatchQueue.main.async { self.failure = .connection("Bluetooth channel closed.") }
    }
}
