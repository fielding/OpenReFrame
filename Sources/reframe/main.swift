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
  capture FILE.jpg     Take one AI-mode photo and save a new JPEG via Bluetooth

Use --trace for connection and packet metadata on stderr.
Pair and connect in macOS Bluetooth settings first. Quit other companion apps.
"""

enum Command: String { case list, battery, info, camera, media, capture }

struct Options {
    let command: Command
    var device: String?
    var file: URL?
    var json = false
    var trace = false

    init(_ args: [String]) throws {
        guard let first = args.first, let command = Command(rawValue: first) else {
            throw ReFrameError.invalid(usage)
        }
        self.command = command
        var rest = args.dropFirst()
        while let arg = rest.popFirst() {
            switch arg {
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
                guard command == .capture, file == nil, !arg.hasPrefix("-") else {
                    throw ReFrameError.invalid(usage)
                }
                file = URL(fileURLWithPath: arg)
            }
        }
        if command == .capture {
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
    let glasses = try await ReFrame.connect(named: options.device, trace: options.trace ? trace : nil)
    defer { glasses.close() }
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
    case .capture:
        guard let file = options.file else { throw ReFrameError.invalid(usage) }
        let bytes = try await glasses.captureJPEG()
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

Task { @MainActor in
    do {
        try await run(Options(args))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("reframe: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
// Keep the main run loop available for IOBluetooth service and channel callbacks.
RunLoop.main.run()
