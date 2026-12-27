# OpenReFrame

A Swift library and command-line tool for talking to ReFrame Moment camera glasses over Bluetooth Classic on macOS. No phone, vendor account, cloud API, or third-party binary SDK is required by the code.

**Experimental.** Tested on a ReFrame Moment E1769 running Bluetooth firmware 0.1.1.5. Direct Mac tests confirmed replies for `info`, `battery`, `camera` (V821), and `media`. The `capture` command also saved a decodable **200 × 125 JPEG** directly over Bluetooth in about three seconds on this unit. This is a low-resolution AI image. Full-resolution Wi-Fi transfer and video streaming remain unimplemented.

## First connection

Use macOS 13 or newer with Swift 5.9 or newer. Apple's Command Line Tools are sufficient.

1. Disconnect the glasses from your phone and quit other companion apps.
2. Pair and connect the glasses in **System Settings → Bluetooth** on the Mac. Leave them powered on.
3. Run the following in a terminal with Bluetooth permission.

~~~sh
git clone https://github.com/fielding/OpenReFrame.git
cd OpenReFrame
swift build -c release
.build/release/reframe list
.build/release/reframe info
~~~

The `list` command reads the paired devices from macOS. The `info` command opens Bluetooth Serial Port Profile, queries packet size and AI support, then requests battery, model and firmware. Neither activates the camera. If the list is empty, check **Privacy & Security → Bluetooth** for your terminal and restart it after granting access. If several pairs appear, append `--device "exact paired name"` to the command. A renamed device must have the name ReFrame or begin with ReFrame and a space, hyphen or underscore.

### Troubleshooting

If `list` works but `info` times out, run `.build/release/reframe info --trace`. Use a freshly built binary. Older builds skipped the initial capability query and could time out waiting for `0x27` on the E1769.

Trace messages go to stderr and include elapsed time, channel, command IDs and byte counts. A successful write means macOS accepted the packet. Look for two `RX 0x27 type=2` replies to confirm both startup and device info. If there are no incoming bytes, disconnect the phone, close other companion apps, and reconnect the glasses to the Mac. When sharing a trace, omit any identifying output from `list`.

## Commands

Run `.build/release/reframe` followed by one of the commands below. Add `--json` for scripts. Diagnostics go to stderr and failures return a nonzero exit status.

| Command | Operation |
| --- | --- |
| `list` | Show paired ReFrames and their connection state |
| `info` | Read model, Bluetooth firmware and battery |
| `battery` | Read charge percentage and charging flag |
| `camera` | Read the camera chip ID and firmware without taking a picture |
| `media` | Read used and free MiB, photo, video and audio counts |
| `capture shot.jpg` | Ask for one AI-mode JPEG over Bluetooth and save it locally |

**Only `capture` requests a photo.** Aim at a test object, respect people's privacy and use a new filename. The CLI checks the JPEG with ImageIO and refuses to overwrite existing files. This is the smaller AI image. Its resolution depends on firmware. The library does not sync the gallery, record video, stream, flash firmware or change settings.

## Swift API

Add the package and the `OpenReFrame` product to your SwiftPM target.

~~~swift
// Package dependencies
.package(url: "https://github.com/fielding/OpenReFrame.git", branch: "main")

// Target dependencies
.product(name: "OpenReFrame", package: "OpenReFrame")
~~~

~~~swift
import OpenReFrame

@MainActor
func inspectGlasses() async throws {
    let glasses = try await ReFrame.connect()
    defer { glasses.close() }
    let info = try await glasses.info()
    print(info.model ?? "unknown", info.battery.percent)
    let camera = try await glasses.cameraInfo()
    print(camera.chip, camera.firmware)
}
~~~

Run on the main actor with a live macOS run loop. A GUI app should include `NSBluetoothAlwaysUsageDescription`. See [the CLI](Sources/reframe/main.swift) for a command-line example. Each connection supports one operation at a time. Await completion before the next call. A failed exchange closes the connection to avoid mistaking delayed replies for new data. Reconnect before retrying. The library returns JPEG bytes with `try await glasses.captureJPEG()`.

## Development

~~~sh
make check        # Offline tests, works with Command Line Tools alone
swift test        # Same suites via XCTest when full Xcode is selected
~~~

The tests use synthetic packets and never access hardware. See [protocol notes](PROTOCOL.md) for the packet format, timing and limitations. To report a device, include the model, firmware, macOS version, command and exact failure. Redact personal identifiers, device names, addresses and images. Please add synthetic regression tests for protocol changes.

## Credits

OpenReFrame is independent of the glasses manufacturer. The protocol work builds on [CyanBridge's TuneBuds implementation](https://github.com/FerSaiyan/Alternative-HeyCyan-App-and-SDK/tree/db48b87669c5096dac1984f367d0d538a67e225e/android/CyanBridge/shared/src/commonMain/kotlin/com/fersaiyan/cyanbridge/shared/devices/tunebuds). See [NOTICE](NOTICE) and [Apache License 2.0](LICENSE).
