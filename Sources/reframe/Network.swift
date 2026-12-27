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
    guard let terminal = FileHandle(forWritingAtPath: "/dev/tty") else {
        throw ReFrameError.invalid("Run in a terminal to see the temporary Wi-Fi details.")
    }
    terminal.write(Data("""
    Wi-Fi network   \(network.ssid)
    Wi-Fi password  \(network.password)
    Keep this password private. Stay on the camera Wi-Fi even without Internet.
    The camera gives you about 30 seconds to join after startup.

    """.utf8))
    if !options.join {
        // Open /dev/tty separately so binary stdout and piped stdin still work.
        terminal.write(Data("Copy the password now. Press Return when ready to start the hotspot. ".utf8))
        guard let input = FileHandle(forReadingAtPath: "/dev/tty") else {
            throw ReFrameError.invalid("Cannot read from the terminal.")
        }
        while true {
            if Task.isCancelled { throw CancellationError() }
            guard let data = try input.read(upToCount: 1), let byte = data.first else { throw CancellationError() }
            if byte == 10 || byte == 13 { break }
        }
        terminal.write(Data("Join the network in the Mac Wi-Fi menu now.\n".utf8))
    }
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
    let deadline = ContinuousClock.now.advanced(by: .seconds(12))
    var phase = "scan"
    while !Task.isCancelled && ContinuousClock.now < deadline {
        do {
            try await Task.sleep(for: .seconds(1))
            phase = "scan"
            let candidates = try wifi.scanForNetworks(withSSID: Data(network.ssid.utf8))
            try Task.checkCancellation()
            if !candidates.isEmpty && candidates.allSatisfy({ $0.ssid == nil }) {
                report("macOS hid the Wi-Fi names. Join manually now with the password above.")
                return
            }
            guard let target = candidates.first(where: { $0.ssid == network.ssid }) else { continue }
            phase = "association"
            try wifi.associate(to: target, password: network.password)
            report("Joined the camera Wi-Fi. Waiting for an address.")
            return
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            report("Wi-Fi \(phase) failed (code \((error as NSError).code)). Join manually now with the password above.")
            return
        }
    }
    guard !Task.isCancelled else { return }
    report("Camera network not found automatically. Join manually now with the password above.")
}
