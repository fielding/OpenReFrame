# OpenReFrame

A Swift library and command-line tool for talking to ReFrame Moment camera glasses over Bluetooth Classic on macOS. No phone, vendor account, cloud API, or third-party binary SDK is required by the code.

**Experimental.** Tested on a ReFrame Moment E1769 running Bluetooth firmware 0.1.1.5. Direct Mac tests confirmed replies for `info`, `battery`, `camera` (V821), and `media`. The `capture` command also saved a decodable **200 × 125 JPEG** directly over Bluetooth in about three seconds on this unit. This is a low-resolution AI image. The device reports Wi-Fi mask `0x07`. See below for experimental gallery downloads and video support.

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

Run `.build/release/reframe` followed by one of the commands below. Add `--json` for scripts except when streaming binary data or playing video. Diagnostics go to stderr and failures return a nonzero exit status.

| Command | Operation |
| --- | --- |
| `list` | Show paired ReFrames and their connection state |
| `info` | Read model, Bluetooth firmware and battery |
| `battery` | Read charge percentage and charging flag |
| `camera` | Read the camera chip ID and firmware without taking a picture |
| `media` | Read used and free MiB, photo, video and audio counts |
| `capture shot.jpg` | Ask for one AI-mode JPEG over Bluetooth and save it locally |
| `wifi` | Read the advertised Wi-Fi mask over Bluetooth |
| `snap` | Take one regular photo and keep it on the glasses |
| `photos` | List the JPEGs in the Wi-Fi gallery |
| `pull original.jpg` | Save the single or newest timestamped original to a new file |
| `stream` | Ask the camera for RTSP video and play it with ffplay |
| `stream -` | Write RTSP video as MPEG-TS on stdout using ffmpeg |
| `preview -` | Emit repeated low-resolution Bluetooth JPEGs on stdout |

## Download an original

Use a test object and a new output path. If you already have a saved photo, skip `snap`. The orange shutter button also works. The CLI never requests deletion or overwrites an existing file.

~~~sh
rf=.build/release/reframe
"$rf" snap
"$rf" media
"$rf" pull original.jpg --join --trace
sips -g pixelWidth -g pixelHeight original.jpg
~~~

For `pull`, `photos` or `stream`, the CLI requests a temporary hotspot on the glasses. With `--join`, OpenReFrame asks CoreWLAN to associate to that exact network automatically. This temporarily switches the Mac away from its usual Wi-Fi and may interrupt internet access. If macOS cannot find it, the CLI shows manual instructions. If the network does not reconnect after the command, select your normal Wi-Fi again.

For manual setup, omit `--join`. The prompt waits for Return before activating the hotspot. Copy the password first, press Return, then open the Mac Wi-Fi menu right away. The E1769 left download mode about 30 seconds after its hotspot became available. Find **Wi-Fi network** and **Wi-Fi password** at the top of your terminal. Choose that AiGlass network in the Mac Wi-Fi menu, enter the generated password and stay connected even without internet access. Keep the credentials out of bug reports. Rejoin your normal network afterward. Every invocation generates new credentials. If the command times out, use the next invocation's credentials.

For a guided test from Ghostty, run `./scripts/check-transfer`. It builds the release executable, checks the connected device, then pulls one existing photo. The original JPEG and a diagnostic log stay under a new ignored `.build/transfer.*` directory. Wi-Fi credentials are displayed directly on the terminal and excluded from the log. Review logs before sharing. No separate agent is required.

With multiple photos, `pull` uses the greatest timestamp in the filenames when it can identify a unique newest image. To choose one yourself, run `photos`, then `pull original.jpg --name "exact/remote.jpg"`. A new connection is needed for each command.

Alternatively use `--ssid NAME` on those three commands while the Mac is on a trusted, isolated 2.4 GHz network. You will be prompted locally for a password, which is sent to the glasses over Bluetooth. Use a temporary network password. The firmware may retain it. Gallery HTTP and RTSP may be unencrypted. A VPN or hotspot client isolation may block access. The tool uses only the address the glasses report, requires a private IPv4 address on a directly connected subnet, and refuses HTTP redirects.

## Video and Bluetooth preview

With a supported camera and ffplay in your PATH, run `"$rf" stream --trace` to request RTSP, or `"$rf" stream - | ffplay -i -` to pipe video through ffmpeg. The E1769 on firmware 0.1.1.5 returned status 254 on E8 before Wi-Fi association on both macOS and CyanBridge. A status of 6 or 254 means the firmware refused this mode. The Wi-Fi capability mask alone does not establish RTSP support. Ctrl-C requests cleanup. Avoid starting a transfer during recording.

For a slow preview independent of RTSP or Wi-Fi, use repeated Bluetooth snapshots. Each frame requests a new photo and can trigger a shutter sound or light. On the test unit one Bluetooth capture took roughly three seconds. This is a series of stills without audio. Omit `--frames` to continue until Ctrl-C.

~~~sh
"$rf" preview - --frames 3 | ffplay -f mjpeg -probesize 32 -analyzeduration 0 -i pipe:0 -autoexit
~~~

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

Use `try await glasses.takePhoto()` for the regular shutter. For one Wi-Fi operation, construct a `CameraNetwork` with `try CameraNetwork.temporary()`, present its credentials privately, and call `photos(network:)`, `downloadJPEG(named:network:)` or `withStream(network:play:)`. Keep the operation alive while the user joins Wi-Fi. The RTSP URL expires at the end of the playback closure.

## Development

~~~sh
make check        # Offline tests, works with Command Line Tools alone
swift test        # Same suites via XCTest when full Xcode is selected
~~~

The tests use synthetic packets and never access hardware. See [protocol notes](PROTOCOL.md) for the packet format, timing and limitations. To report a device, include the model, firmware, macOS version, command and exact failure. Redact personal identifiers, device names, addresses and images. Please add synthetic regression tests for protocol changes.

## Credits

OpenReFrame is independent of the glasses manufacturer. The protocol work builds on [CyanBridge's TuneBuds implementation](https://github.com/FerSaiyan/Alternative-HeyCyan-App-and-SDK/tree/db48b87669c5096dac1984f367d0d538a67e225e/android/CyanBridge/shared/src/commonMain/kotlin/com/fersaiyan/cyanbridge/shared/devices/tunebuds). See [NOTICE](NOTICE) and [Apache License 2.0](LICENSE).
