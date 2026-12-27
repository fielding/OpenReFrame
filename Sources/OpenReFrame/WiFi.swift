// SPDX-License-Identifier: Apache-2.0
// Swift adaptation of CyanBridge's TuneBuds Wi-Fi startup and media helpers.
// Uses manual network selection, private IPv4 endpoints, and read-only retrieval.
import Darwin
import Foundation

/// Credentials for one Wi-Fi session. The CLI uses a freshly generated
/// glasses hotspot unless asked to join an existing network.
public struct CameraNetwork: Sendable {
    public let ssid: String
    public let password: String
    public let hostedByGlasses: Bool

    public init(ssid: String, password: String, hostedByGlasses: Bool = true) throws {
        guard (1...32).contains(ssid.utf8.count), (8...63).contains(password.utf8.count),
              !ssid.utf8.contains(0), !password.utf8.contains(0) else {
            throw ReFrameError.invalid("Expected 1–32 bytes for the SSID and 8–63 bytes for the Wi-Fi password.")
        }
        self.ssid = ssid
        self.password = password
        self.hostedByGlasses = hostedByGlasses
    }

    public static func temporary() throws -> CameraNetwork {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        let password = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))
        return try CameraNetwork(ssid: "AiGlass" + suffix, password: password)
    }

    var payload: [UInt8] {
        var data: [UInt8] = [1, 1, hostedByGlasses ? 1 : 0, 2, UInt8(ssid.utf8.count)]
        data += ssid.utf8
        data += [3, UInt8(password.utf8.count)]
        data += password.utf8
        data += [4, 1, 0]
        return data
    }
}

struct CameraEndpoint {
    let url: URL
    private let address: UInt32

    init(_ bytes: [UInt8], live: Bool) throws {
        let text = String(decoding: bytes, as: UTF8.self)
            .trimmingCharacters(in: .controlCharacters.union(.whitespaces))
        guard var c = URLComponents(string: text),
              let scheme = c.scheme?.lowercased(),
              (live ? scheme == "rtsp" : ["http", "https"].contains(scheme)),
              c.user == nil, c.password == nil, c.fragment == nil,
              let host = c.host, !host.contains(":"), (1...65535).contains(c.port ?? 8080)
        else { throw ReFrameError.invalid("Invalid camera server address.") }
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1 else {
            throw ReFrameError.invalid("Expected a local IPv4 camera address.")
        }
        let value = UInt32(bigEndian: ip.s_addr)
        guard value >> 24 == 10 || value >> 20 == 0xac1 || value >> 16 == 0xc0a8 else {
            throw ReFrameError.invalid("Expected a private camera network.")
        }
        address = ip.s_addr
        if !live {
            if c.port == nil { c.port = 8080 }
            if !c.percentEncodedPath.hasSuffix("/") { c.percentEncodedPath += "/" }
        }
        guard let result = c.url else { throw ReFrameError.invalid("Invalid camera URL.") }
        url = result
    }

    func file(_ name: String) throws -> URL {
        guard var base = URLComponents(url: url, resolvingAgainstBaseURL: false),
              name == "media.config" || Gallery.isPhoto(name) else {
            throw ReFrameError.invalid("Invalid gallery path.")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./"))
        guard let path = name.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw ReFrameError.invalid("Invalid characters in gallery path.")
        }
        base.percentEncodedPath += path
        guard let result = base.url else { throw ReFrameError.invalid("Invalid gallery URL.") }
        return result
    }

    // Avoid contacting an unrelated gateway while the Mac is switching networks.
    func onLocalSubnet() -> Bool {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let start = head else { return false }
        defer { freeifaddrs(start) }
        var cursor = head
        while let p = cursor {
            let item = p.pointee
            cursor = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let netmask = item.ifa_netmask else { continue }
            let ip = UnsafeRawPointer(addr).load(as: sockaddr_in.self).sin_addr.s_addr
            let mask = UnsafeRawPointer(netmask).load(as: sockaddr_in.self).sin_addr.s_addr
            if mask != 0 && ip != address && ip & mask == address & mask { return true }
        }
        return false
    }

    func waitUntilLocal(seconds: Int) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !onLocalSubnet() {
            guard ContinuousClock.now < deadline else {
                throw ReFrameError.connection("The Mac did not join the camera network. Check Wi-Fi and VPN routing.")
            }
            try await Task.sleep(for: .milliseconds(500))
        }
    }
}

/// Collect asynchronous Wi-Fi notifications even when the reply and the
/// endpoint occur in the same RFCOMM read or arrive in the opposite order.
final class WiFiEvents {
    let command: Command
    var endpoint: CameraEndpoint?
    var opened = false
    var entered = false
    var dropped = false
    var failure: Error?

    init(live: Bool) { command = live ? .rtsp : .files }

    func receive(_ frame: Message) {
        guard frame.type == 3 else { return }
        if frame.command == command.rawValue {
            do { endpoint = try CameraEndpoint(frame.payload, live: command == .rtsp) }
            catch { failure = error }
        } else if frame.command == Command.wifiState.rawValue, let state = frame.payload.first {
            if state == 1 { opened = true }
            if [0, 4, 5].contains(state) {
                failure = ReFrameError.connection("Camera Wi-Fi failed (state \(state)).")
            }
        } else if frame.command == 0xf6 && command == .files {
            if frame.payload.first == 13 { entered = true }
            if entered && frame.payload.first == 3 { dropped = true }
        }
    }
}
