// SPDX-License-Identifier: Apache-2.0
// Synthetic AB Mate packets, based on the protocol described in NOTICE.
import Foundation
import IOBluetooth
import ImageIO
import CoreGraphics
#if !STANDALONE
import XCTest
@testable import OpenReFrame
#endif

private struct Failed: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private func check(_ ok: Bool, line: Int = #line) throws {
    if !ok { throw Failed("Check failed on line \(line)") }
}

private func mustReject(_ body: () throws -> Void, line: Int = #line) throws {
    do { try body() }
    catch is ReFrameError { return }
    throw Failed("Expected an error on line \(line)")
}

private func packet(_ cmd: UInt8, _ type: UInt8, _ payload: [UInt8]) -> [UInt8] {
    [0, cmd, type, 0, UInt8(payload.count)] + payload
}

@MainActor private final class Script: Link {
    var replies: [[[UInt8]]]
    var reads = [[UInt8]]()
    var writes = [[UInt8]]()
    var closed = false

    init(_ replies: [[[UInt8]]]) { self.replies = replies }
    func send(_ bytes: [UInt8]) throws {
        guard !closed, !replies.isEmpty else { throw Failed("Unexpected write") }
        writes.append(bytes)
        reads += replies.removeFirst()
    }
    func drain() throws -> [UInt8] { reads.isEmpty ? [] : reads.removeFirst() }
    func close() { closed = true }
}

private func testJPEG() throws -> Data {
    // Encode a small test pattern in memory. Never use personal photos as fixtures.
    let bytes = NSMutableData()
    guard let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                  bytesPerRow: 32, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue),
          let destination = CGImageDestinationCreateWithData(bytes, "public.jpeg" as CFString, 1, nil)
    else { throw Failed("Cannot prepare test JPEG") }
    context.setFillColor(gray: 0.5, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
    guard let image = context.makeImage() else { throw Failed("No test image") }
    CGImageDestinationAddImage(destination, image, nil)
    try check(CGImageDestinationFinalize(destination))
    return bytes as Data
}

// Serve an in-memory manifest and JPEG. No real network or user photos.
private final class CameraFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, request.httpMethod == "GET",
              request.value(forHTTPHeaderField: "User-Agent") == "TSClient/1.0" else {
            client?.urlProtocol(self, didFailWithError: Failed("Unexpected HTTP request"))
            return
        }
        let data: Data
        switch url.path {
        case "/files/media.config":
            data = Data("DCIM/a photo.JPG".utf8)
        case "/files/DCIM/a photo.JPG":
            do { data = try testJPEG() }
            catch { client?.urlProtocol(self, didFailWithError: error); return }
        default:
            client?.urlProtocol(self, didFailWithError: Failed("Unknown camera URL"))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor private enum Checks {
    static func codec() throws {
        let ai: [UInt8] = [0x55, 0xaa, 3, 4, 5, 0xa5, 0x5a]
        let first: [UInt8] = [15, 0x27, 2, 0x10, 2, 1, 1]
        let last: [UInt8] = [0, 0x27, 2, 0x11, 1, 82]
        let stream = ai + first + ai + last + packet(0xef, 2, [0])
        for cut in 0...stream.count {
            var decoder = Decoder()
            let frames = try decoder.feed(Array(stream.prefix(cut))) + decoder.feed(Array(stream.dropFirst(cut)))
            try check(frames == [
                Message(command: 0x27, type: 2, payload: [1, 1, 82]),
                Message(command: 0xef, type: 2, payload: [0])
            ])
        }
        var bytewise = Decoder()
        let all = try stream.flatMap { try bytewise.feed([$0]) }
        try check(all.count == 2)
        var gaps = Decoder()
        _ = try gaps.feed(first + last)
        try check(gaps.sequenceGaps == 0)
        let skipped = try gaps.feed([2, 0x27, 2, 0, 0])
        try check(gaps.sequenceGaps == 1 && skipped.count == 1)
        for broken in [last, first + first, first + [1, 2, 3, 0x11, 0], [0, 0, 7, 0, 0],
                       [0x55, 0xaa] + Array(repeating: 0, count: 65540)] {
            try mustReject { var d = Decoder(); _ = try d.feed(broken) }
        }
        for bad: [UInt8] in [[], [1], [1, 2, 1], [1, 1, 127], [1, 0]] {
            try mustReject { _ = try DeviceInfo(bad) }
        }
        try check(try Command.info.requests([], sequence: 16, limit: 20).first?.first == 0)
    }

    static func startup() async throws {
        // Synthetic fields with the observed E1769 response sizes (11 and 23 bytes).
        let caps = packet(0x27, 2, [0xff, 1, 255, 0xa0, 1, 1])
        let fields: [UInt8] = [1, 1, 92, 2, 4, 5, 1, 1, 0, 0x86, 7] + Array("E1769".utf8) + [0, 0]
        let status = packet(0x27, 2, fields)
        let expected: [[UInt8]] = [
            [0, 0x27, 1, 0, 4, 0xff, 0, 0xa0, 0],
            [1, 0x27, 1, 0, 6, 1, 0, 2, 0, 0x86, 0]
        ]
        for replies in [[[caps], [status]], [[], [caps + status]], [[], [status]]] {
            var trace = [String]()
            let link = Script(replies)
            let device = try await ReFrame.start(link: link, trace: { trace.append($0) },
                                                 startupTimeout: .milliseconds(5))
            let info = try await device.info()
            try check(info.model == "E1769" && info.battery.percent == 92 && info.firmware == "0.1.1.5")
            try check(link.writes == expected)
            try check(!trace.joined().contains("E1769"))
            try check(trace.contains(where: { $0.contains("seq=1") }))
            if replies[0].isEmpty {
                try check(trace.contains("timeout: received 0 bytes, decoded 0 messages"))
            } else {
                try check(trace.contains("startup: reply received, max packet 255"))
                try check(trace.contains("RX 11 bytes") && trace.contains("RX 23 bytes"))
            }
            device.close()
        }
    }

    static func status() async throws {
        let reply: [UInt8] = [1, 1, 0xd2, 2, 4, 5, 1, 1, 0, 0x86, 6] + Array("E1769".utf8) + [0]
        let link = Script([[packet(0x27, 3, []), packet(0x27, 2, reply)], [packet(0x27, 2, [1, 1, 40])]])
        let device = ReFrame(link: link)
        let info = try await device.info()
        try check(info.model == "E1769" && info.firmware == "0.1.1.5")
        try check(info.battery == Battery(percent: 82, charging: true))
        try check(try await device.battery() == Battery(percent: 40, charging: false))
        try check(link.writes == [[0, 0x27, 1, 0, 6, 1, 0, 2, 0, 0x86, 0], [1, 0x27, 1, 0, 2, 1, 0]])
        device.close()
        try check(link.closed)
    }

    static func cameraAndMedia() async throws {
        let link = Script([
            [packet(0xe0, 2, [1])],
            [packet(0xe9, 2, [0]) + packet(0xe9, 3, Array("1.2.3".utf8))],
            [packet(0xea, 2, [0]), packet(0xea, 3, [120, 0, 0, 0, 1, 2, 0, 0])],
            [packet(0xef, 3, [15, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0]), packet(0xef, 2, [0])]
        ])
        let device = ReFrame(link: link)
        let cam = try await device.cameraInfo()
        try check(cam.chip == "V821" && cam.firmware == "1.2.3")
        let media = try await device.media()
        try check(media == MediaSummary(usedMiB: 120, freeMiB: 513, photos: 15, videos: 2, audio: 0))
        try check(link.writes.map { $0[1] } == [0xe0, 0xe9, 0xea, 0xef])
    }

    // Observed E1769 packet ordering. Both live calls start new sessions.
    static func e1769() async throws {
        let caps = packet(0x27, 2, [0xff, 1, 255, 0xa0, 1, 1])
        let version = "1.0.1.1.4.2608041919.013"
        let camera = Script([[caps], [packet(0xe0, 2, [1])],
            [packet(0xe9, 3, Array(version.utf8)) + packet(0xe9, 2, [0])]])
        let first = try await ReFrame.start(link: camera)
        try check(try await first.cameraInfo().firmware == version)
        try check(camera.writes.map { $0[0] } == [0, 1, 2])
        first.close()
        let media = Script([[caps],
            [packet(0xea, 2, [0]) + packet(0xea, 3, [125, 0, 0, 0, 52, 6, 0, 0])],
            [packet(0xef, 3, Array(repeating: 0, count: 12)), packet(0xef, 2, [0])]])
        let second = try await ReFrame.start(link: media)
        try check(try await second.media() == MediaSummary(usedMiB: 125, freeMiB: 1588, photos: 0, videos: 0, audio: 0))
        try check(media.writes.map { $0[0] } == [0, 1, 2])
        second.close()
    }

    static func zeroLengthTrailer() async throws {
        let jpeg = try testJPEG()
        let terminal: [UInt8] = [0, 0, 0, 0, 0]
        var reads = [packet(0xe1, 2, [0])]
        for start in stride(from: 0, to: jpeg.count, by: 249) {
            reads.append(packet(0xe3, 3, [1] + Array(jpeg[start..<min(jpeg.count, start+249)])))
        }
        reads.append(packet(0xe2, 3, [0]) + packet(0xf6, 3, [0]) + packet(0xe3, 3, terminal))
        let device = ReFrame(link: Script([reads]))
        try check(try await device.captureJPEG() == jpeg)
        try mustReject {
            var photo = Photo()
            _ = try photo.append([1, 0xff, 0xd8, 0x42, 0xff, 0xd9])
            _ = try photo.append(terminal)
        }
        try mustReject {
            var photo = Photo()
            _ = try photo.append([1] + Array(jpeg))
            _ = try photo.append([0, 1, 0, 0, 0])
        }
    }

    static func photos() async throws {
        let ack = packet(0xe1, 2, [0])
        let jpeg: [UInt8] = [0xff, 0xd8, 23, 42, 0xff, 0xd9]
        let variants = [
            [ack, packet(0xe3, 3, [1, 0xff]), packet(0xe3, 3, [0] + jpeg.dropFirst())],
            [packet(0xe3, 3, [1] + jpeg) + packet(0xe3, 3, [0, 6, 0, 0, 0]) + ack]
        ]
        for reads in variants {
            let link = Script([reads])
            let image = try await ReFrame(link: link).captureJPEG()
            try check(image == Data(jpeg))
            try check(link.writes == [[0, 0xe1, 1, 0, 1, 1]])
        }
        for bad: [[UInt8]] in [[[1] + jpeg, [0, 7, 0, 0, 0]], [[0, 0xff, 0xd8]], [[0, 42]], [[254]], [[]]] {
            try mustReject {
                var photo = Photo()
                for part in bad { _ = try photo.append(part) }
            }
        }
        try mustReject { var photo = Photo(); photo.limit = 5; _ = try photo.append([0] + jpeg) }
    }

    static func failures() async throws {
        let link = Script([[packet(0xe1, 2, [254])]])
        do {
            _ = try await ReFrame(link: link).captureJPEG()
            throw Failed("Expected refusal")
        } catch ReFrameError.refused(command: 0xe1, status: 254) {}
        try check(link.closed && link.writes.count == 1)

        let silent = Script([[]])
        do {
            _ = try await ReFrame(link: silent, timeout: .milliseconds(1)).info()
            throw Failed("Expected timeout")
        } catch ReFrameError.timeout(command: 0x27) {}
        try check(silent.closed)

        let waiting = Script([[]])
        let device = ReFrame(link: waiting)
        let first = Task { try await device.info() }
        while waiting.writes.isEmpty { await Task.yield() }
        do {
            _ = try await device.battery()
            throw Failed("Concurrent transaction was accepted")
        } catch ReFrameError.busy {}
        first.cancel()
        do { _ = try await first.value; throw Failed("Expected cancellation") }
        catch is CancellationError {}
        try check(waiting.closed && waiting.writes.count == 1)
    }

    static func wifi() async throws {
        let network = try CameraNetwork(ssid: "Test", password: "abcdefgh")
        try check(network.payload == [1,1,1,2,4,84,101,115,116,3,8,97,98,99,100,101,102,103,104,4,1,0])
        let pieces = try Command.wifi.requests(network.payload, sequence: 15, limit: 20)
        try check(pieces.count == 2 && pieces[0].prefix(5) == [15,0xe6,1,16,15])
        try check(pieces[1].prefix(5) == [0,0xe6,1,17,7])
        try check(pieces.flatMap { $0.dropFirst(5) } == network.payload)
        let startup = packet(0x27, 2, [0xff,1,255])
        let ack = packet(0xe6, 2, [0])
        let close = packet(0xe2, 2, [0])
        let address = packet(0xe7, 3, Array("http://192.168.1.4/files".utf8))
        let ok = packet(0xe7, 2, [0])
        for replies in [[[ack + address], [ok]], [[ack], [ok + address]], [[ack], [address, ok]]] {
            let link = Script([[startup]] + replies + [[close]])
            let session = try await ReFrame.start(link: link)
            let path = try await session.withCameraServer(network, live: false, waitForNetwork: { _,_ in }) {
                try $0.file("media.config").absoluteString
            }
            try check(path == "http://192.168.1.4:8080/files/media.config")
            try check(link.writes.map { $0[1] } == [0x27,0xe6,0xe7,0xe2])
        }
        let denied = Script([[startup], [ack], [packet(0xe8, 2, [254])]])
        let session = try await ReFrame.start(link: denied)
        do {
            try await session.withStream(network: network) { _ in throw Failed("Refused stream was opened") }
            throw Failed("RTSP refusal ignored")
        } catch ReFrameError.connection(let message) { try check(message.contains("254")) }
        try check(denied.closed && denied.writes.count == 3)
        let live = packet(0xe8, 3, Array("rtsp://10.0.0.2/preview".utf8))
        let stream = Script([[startup],[ack],[packet(0xe8, 2, [0]) + live],[close]])
        let camera = try await ReFrame.start(link: stream)
        do {
            try await camera.withCameraServer(network, live: true, waitForNetwork: { _,_ in }) { endpoint in
                try check(endpoint.url.path == "/preview")
                throw CancellationError()
            }
        } catch is CancellationError {}
        try check(stream.closed && stream.writes.map { $0[1] } == [0x27,0xe6,0xe8,0xe2])
        let mask = Script([[packet(0x27,2,[1,1,80,0xa3,1,7])]])
        try check(try await ReFrame(link: mask).wifiMask() == 7)
    }

    static func gallery() throws {
        let manifest = #"{"files":["/photo 1.jpg",{"name":"dir/pic.JPEG"},"dir/pic.JPEG","a.mp4","../../x.jpg"]}"#
        let names = try Gallery.parse(Data(("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n" + manifest).utf8))
        try check(names == ["photo 1.jpg","dir/pic.JPEG"])
        try check(try Gallery.parse(Data("A.JPG\r\nphoto.jpg\nmovie.mp4".utf8)) == ["A.JPG","photo.jpg"])
        try check(try Gallery.select(names, requested: names[1]) == names[1])
        try mustReject { _ = try Gallery.select(names, requested: nil) }
        try mustReject { _ = try Gallery.select([], requested: nil) }
        try mustReject { _ = try Gallery.select(names, requested: "missing.jpg") }
        let timed = ["20260417132300000.JPG", "20260317101010000.JPG"]
        try check(try Gallery.select(timed, requested: nil) == timed[0])
        let server = try CameraEndpoint(Array("http://192.168.49.2:80/DCIM?key=1".utf8), live: false)
        try check(try server.file("folder/a b.JPG").absoluteString == "http://192.168.49.2:80/DCIM/folder/a%20b.JPG?key=1")
        for bad in ["http://example.com", "file:///tmp/a.jpg","http://127.0.0.1","http://user@10.0.0.1"] {
            try mustReject { _ = try CameraEndpoint(Array(bad.utf8), live: false) }
        }
        for bad in ["../a.jpg", "pics/../a.jpg", "a.jpg\n", "/a.jpg", "http://other/file.jpg"] {
            try mustReject { _ = try server.file(bad) }
        }
    }

    static func httpGallery() async throws {
        let endpoint = try CameraEndpoint(Array("http://192.168.1.3/files/".utf8), live: false)
        let gallery = Gallery(server: endpoint, testProtocol: CameraFixture.self)
        let names = try await gallery.list()
        try check(names == ["DCIM/a photo.JPG"])
        let bytes = try await gallery.fetch(names[0])
        try check(bytes == (try testJPEG()))
    }

    static func shutter() async throws {
        let link = Script([[packet(0xe1, 2, [0]), [0,0,0,0,0]], [packet(0xe2, 2, [0])]])
        try await ReFrame(link: link).takePhoto()
        try check(link.writes == [[0,0xe1,1,0,1,0], [1,0xe2,1,0,0]])
        let busy = Script([[packet(0xe1, 2, [1])]])
        do {
            try await ReFrame(link: busy).takePhoto()
            throw Failed("Ignored busy shutter")
        } catch ReFrameError.refused(command: 0xe1, status: 1) {}
        try check(busy.writes.count == 1)
    }

    static func bluetooth() throws {
        try check(ClassicLink.matches("ReFrame-TEMP-XYZ") && !ClassicLink.matches("Other headset"))
        let link = ClassicLink()
        for selector in ["sdpQueryComplete:status:", "rfcommChannelOpenComplete:status:",
                         "rfcommChannelData:data:length:", "rfcommChannelClosed:",
                         "rfcommChannelWriteComplete:refcon:status:"] {
            try check(link.responds(to: NSSelectorFromString(selector)))
        }
    }
}

#if STANDALONE
@main struct Runner {
    @MainActor static func main() async throws {
        try Checks.codec()
        try await Checks.startup()
        try await Checks.status()
        try await Checks.cameraAndMedia()
        try await Checks.e1769()
        try await Checks.zeroLengthTrailer()
        try await Checks.photos()
        try await Checks.failures()
        try await Checks.wifi()
        try Checks.gallery()
        try await Checks.httpGallery()
        try await Checks.shutter()
        try Checks.bluetooth()
        print("13 suites passed: codec, startup, status, camera and media, E1769 ordering, zero trailer, photos, failures, Wi-Fi, gallery, HTTP download, shutter, Bluetooth selectors")
    }
}
#else
final class ProtocolTests: XCTestCase {
    func testCodec() async throws { try await Checks.codec() }
    func testStartup() async throws { try await Checks.startup() }
    func testStatus() async throws { try await Checks.status() }
    func testCameraAndMedia() async throws { try await Checks.cameraAndMedia() }
    func testE1769() async throws { try await Checks.e1769() }
    func testZeroLengthTrailer() async throws { try await Checks.zeroLengthTrailer() }
    func testPhotos() async throws { try await Checks.photos() }
    func testFailures() async throws { try await Checks.failures() }
    func testWiFi() async throws { try await Checks.wifi() }
    func testGallery() async throws { try await Checks.gallery() }
    func testHTTPGallery() async throws { try await Checks.httpGallery() }
    func testShutter() async throws { try await Checks.shutter() }
    func testBluetooth() async throws { try await Checks.bluetooth() }
}
#endif
