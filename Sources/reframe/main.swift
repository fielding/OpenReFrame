// SPDX-License-Identifier: Apache-2.0
import Foundation
import ImageIO
import OpenReFrame

let usage = """
Usage: reframe <command> [--device "exact paired name"] [--json] [--trace]

  list                 List paired ReFrame devices, without connecting
  battery              Read charge level and charging state
  info                 Read model, Bluetooth firmware and battery
  camera               Read camera chip and firmware without taking a photo
  media                Read storage usage and media counts
  wifi                 Read the Wi-Fi mode mask without changing networks
  snap                 Take a full-size photo on the glasses
  photos               List original JPEGs over the glasses' Wi-Fi
  pull FILE.jpg        Copy a gallery photo over Wi-Fi (optional --name REMOTE)
  preview -            Pipe successive Bluetooth JPEGs (optional --frames N)
  stream [-]           Play RTSP with ffplay, or pipe MPEG-TS with ffmpeg (-)
  capture FILE.jpg     Take one AI-mode photo and save a new JPEG via Bluetooth

For photos, pull and stream, join the temporary network shown in the terminal.
Use --join for automatic hotspot association (temporarily disconnects Wi-Fi).
Alternatively use --ssid NAME to have the glasses join your Wi-Fi (password prompt).
Use --trace for connection and packet metadata on stderr.
Pair and connect in macOS Bluetooth settings first. Quit other companion apps.
"""

enum Command: String { case list, battery, info, camera, media, wifi, snap, photos, pull, preview, stream, capture }

struct Options {
    let command: Command
    var device: String?
    var file: URL?
    var json = false
    var trace = false
    var join = false
    var ssid: String?
    var remoteName: String?
    var pipe = false
    var frames: Int?

    init(_ args: [String]) throws {
        guard let first = args.first, let command = Command(rawValue: first) else {
            throw ReFrameError.invalid(usage)
        }
        self.command = command
        var rest = args.dropFirst()
        while let arg = rest.popFirst() {
            switch arg {
            case "--name" where command == .pull && remoteName == nil:
                guard let name = rest.popFirst(), !name.isEmpty else { throw ReFrameError.invalid(usage) }
                remoteName = name
            case "--join" where [.photos, .pull, .stream].contains(command) && !join && ssid == nil:
                join = true
            case "--ssid" where !join && [.photos, .pull, .stream].contains(command) && ssid == nil:
                guard let name = rest.popFirst(), !name.isEmpty else { throw ReFrameError.invalid(usage) }
                ssid = name
            case "--frames" where command == .preview && frames == nil:
                guard let value = rest.popFirst(), let count = Int(value), count > 0 else {
                    throw ReFrameError.invalid("Expected a positive frame count.")
                }
                frames = count
            case "-" where (command == .stream || command == .preview) && !pipe:
                pipe = true
            case "--trace" where !trace:
                trace = true
            case "--json" where !json:
                json = true
            case "--device" where device == nil && command != .list:
                guard let name = rest.popFirst(), !name.isEmpty, !name.hasPrefix("-") else {
                    throw ReFrameError.invalid("Expected an exact device name.")
                }
                device = name
            default:
                guard [.capture, .pull].contains(command), file == nil, !arg.hasPrefix("-") else {
                    throw ReFrameError.invalid(usage)
                }
                file = URL(fileURLWithPath: arg)
            }
        }
        if command == .preview && !pipe { throw ReFrameError.invalid("Use preview - with a pipe or output redirection.") }
        if pipe && isatty(STDOUT_FILENO) != 0 { throw ReFrameError.invalid("Redirect binary output to a pipe or file.") }
        if (command == .stream || command == .preview) && json { throw ReFrameError.invalid("Streaming does not support --json.") }
        if command == .capture || command == .pull {
            guard let file, ["jpg", "jpeg"].contains(file.pathExtension.lowercased()) else {
                throw ReFrameError.invalid("Supply a new .jpg or .jpeg output path.")
            }
            guard !FileManager.default.fileExists(atPath: file.path),
                  FileManager.default.isWritableFile(atPath: file.deletingLastPathComponent().path) else {
                throw ReFrameError.invalid("Choose a new file in a writable directory.")
            }
        }
    }

    func output<T: Encodable>(_ value: T, _ summary: String) throws {
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(value), as: UTF8.self))
        } else { print(summary) }
    }
}

extension Battery {
    var summary: String { "\(percent)%" + (charging ? " (charging)" : "") }
}

struct Receipt: Encodable {
    let file: String
    let bytes: Int
}

@MainActor func run(_ options: Options) async throws {
    if options.command == .list {
        let devices = ReFrame.pairedDevices()
        try options.output(devices, devices.isEmpty
            ? "No paired ReFrame visible. Check Bluetooth permissions for this terminal."
            : devices.map { "\($0.name)  \($0.connected ? "connected" : "offline")" }.joined(separator: "\n"))
        return
    }
    let start = ContinuousClock.now
    let trace: (String) -> Void = { message in
        let elapsed = start.duration(to: .now).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        FileHandle.standardError.write(Data("[+\(ms)ms] \(message)\n".utf8))
    }
    let player = options.command == .stream ? try Player(pipe: options.pipe) : nil
    let network = try cameraNetwork(options)
    // The credential/ready prompts use a blocking TTY read. Keep the normal
    // SIGINT handler until they finish so Ctrl-C also works at the prompt.
    signal(SIGINT, SIG_IGN)
    interrupt.resume()
    let glasses = try await ReFrame.connect(named: options.device, trace: options.trace ? trace : nil)
    defer { glasses.close() }
    var association: Task<Void, Never>?
    if options.join, let network {
        association = Task.detached { await joinCameraWiFi(network) }
    }
    defer { association?.cancel() }
    switch options.command {
    case .list: break
    case .battery:
        let b = try await glasses.battery()
        try options.output(b, b.summary)
    case .info:
        let i = try await glasses.info()
        try options.output(i, "Model \(i.model ?? "unknown") | firmware \(i.firmware ?? "unknown") | battery \(i.battery.summary)")
    case .camera:
        let camera = try await glasses.cameraInfo()
        try options.output(camera, "\(camera.chip) | firmware \(camera.firmware)")
    case .media:
        let m = try await glasses.media()
        try options.output(m, "\(m.photos) photos, \(m.videos) videos, \(m.audio) audio | \(m.usedMiB) MiB used, \(m.freeMiB) MiB free")
    case .wifi:
        let mask = try await glasses.wifiMask()
        try options.output(["mask": mask.map(Int.init)], mask.map { String(format: "Wi-Fi mode mask 0x%02X", $0) } ?? "No Wi-Fi mode mask reported")
    case .snap:
        try await glasses.takePhoto()
        try options.output(["accepted": true], "Photo request accepted. Check the glasses with reframe media.")
    case .photos:
        guard let network else { throw ReFrameError.invalid(usage) }
        let names = try await glasses.photos(network: network)
        try options.output(names, names.isEmpty ? "No JPEGs found." : names.joined(separator: "\n"))
    case .preview:
        var count = 0
        while count < (options.frames ?? Int.max) {
            try Task.checkCancellation()
            let jpeg = try await glasses.captureJPEG()
            guard let image = CGImageSourceCreateWithData(jpeg as CFData, nil),
                  CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else {
                throw ReFrameError.invalid("Could not decode preview frame.")
            }
            try FileHandle.standardOutput.write(contentsOf: jpeg)
            count += 1
            if options.trace { trace("preview frame \(count), \(jpeg.count) bytes") }
            if options.frames != count { try await Task.sleep(for: .milliseconds(300)) }
        }
    case .stream:
        guard let network, let player else { throw ReFrameError.invalid(usage) }
        try await glasses.withStream(network: network) { url in try await player.play(url) }
    case .capture, .pull:
        guard let file = options.file else { throw ReFrameError.invalid(usage) }
        let bytes: Data
        if let network {
            bytes = try await glasses.downloadJPEG(named: options.remoteName, network: network)
        } else {
            bytes = try await glasses.captureJPEG()
        }
        guard let image = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetStatus(image) == .statusComplete,
              CGImageSourceCreateImageAtIndex(image, 0, nil) != nil else {
            throw ReFrameError.invalid("ImageIO could not open the JPEG.")
        }
        try bytes.write(to: file, options: .withoutOverwriting)
        try options.output(Receipt(file: file.path, bytes: bytes.count), "Saved \(bytes.count) bytes to \(file.path)")
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty || args.contains("--help") || args.contains("-h") {
    print(usage)
    exit(0)
}

let job = Task { @MainActor in
    do {
        try await run(Options(args))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("reframe: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
signal(SIGPIPE, SIG_IGN)
let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interrupt.setEventHandler { job.cancel() }
// Keep the main run loop available for IOBluetooth service and channel callbacks.
RunLoop.main.run()
