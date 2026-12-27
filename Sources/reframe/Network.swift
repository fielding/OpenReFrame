// SPDX-License-Identifier: Apache-2.0
import Foundation
import CoreWLAN
import OpenReFrame

func cameraNetwork(_ options: Options) throws -> CameraNetwork? {
    guard [.photos, .pull, .stream].contains(options.command) else { return nil }
    if let ssid = options.ssid {
        var input = [CChar](repeating: 0, count: 256)
        guard readpassphrase("Wi-Fi password for the glasses: ", &input, input.count, RPP_REQUIRE_TTY) != nil else {
            throw ReFrameError.invalid("Wi-Fi password requires a terminal.")
        }
        return try CameraNetwork(ssid: ssid, password: String(cString: input), hostedByGlasses: false)
    }
    let network = try CameraNetwork.temporary()
    if options.join { return network }
    guard let terminal = FileHandle(forWritingAtPath: "/dev/tty") else {
        throw ReFrameError.invalid("Run in a terminal to see the temporary Wi-Fi details.")
    }
    terminal.write(Data("""
    When the network appears, join it in the Mac Wi-Fi menu. Stay connected without Internet.
    Wi-Fi network   \(network.ssid)\n    Wi-Fi password  \(network.password)
    Keep this password private. Return to your usual Wi-Fi after the command finishes.

    """.utf8))
    return network
}

struct Player {
    let executable: URL
    let pipe: Bool

    init(pipe: Bool) throws {
        self.pipe = pipe
        let name = pipe ? "ffmpeg" : "ffplay"
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        guard let tool = path.split(separator: ":").filter({ $0.hasPrefix("/") })
            .map({ URL(fileURLWithPath: String($0)).appendingPathComponent(name) })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw ReFrameError.invalid("Install \(name) to use this stream mode.")
        }
        executable = tool
    }

    func play(_ url: URL) async throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["-hide_banner", "-loglevel", "error", "-rtsp_transport", "tcp", "-i", url.absoluteString]
            + (pipe ? ["-map", "0:v:0", "-c:v", "copy", "-f", "mpegts", "pipe:1"] : ["-autoexit"])
        process.standardInput = FileHandle.nullDevice
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        while process.isRunning { try await Task.sleep(for: .milliseconds(200)) }
        if process.terminationStatus != 0 { throw ReFrameError.connection("RTSP player exited with an error.") }
    }
}

// Run blocking CoreWLAN operations away from Bluetooth's main run loop.
// Only associate with the exact, freshly generated SSID for this invocation.
func joinCameraWiFi(_ network: CameraNetwork) async {
    func report(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
    guard network.hostedByGlasses, let wifi = CWWiFiClient.shared().interface(), wifi.powerOn() else {
        report("Wi-Fi is unavailable. Enable Wi-Fi and retry.")
        return
    }
    report("Waiting for the glasses hotspot. The Mac may lose internet until the transfer finishes.")
    let deadline = ContinuousClock.now.advanced(by: .seconds(40))
    while !Task.isCancelled && ContinuousClock.now < deadline {
        do {
            try await Task.sleep(for: .seconds(1))
            let candidates = try wifi.scanForNetworks(withSSID: Data(network.ssid.utf8))
            try Task.checkCancellation()
            guard let target = candidates.first(where: { $0.ssid == network.ssid }) else { continue }
            try wifi.associate(to: target, password: network.password)
            report("Joined the camera Wi-Fi. Waiting for an address.")
            return
        } catch is CancellationError { return }
        catch { continue }
    }
    guard !Task.isCancelled else { return }
    report("Could not auto-join. Check Wi-Fi permissions or join manually using the details in your terminal.")
    if let tty = FileHandle(forWritingAtPath: "/dev/tty") {
        tty.write(Data("Wi-Fi network   \(network.ssid)\nWi-Fi password  \(network.password)\n".utf8))
    }
}
