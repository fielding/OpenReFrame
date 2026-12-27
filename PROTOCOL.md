# Bluetooth protocol notes

These are implementation notes for the subset of Bluetrum AB Mate used here. Command definitions and packet behavior come from the CyanBridge revision in [NOTICE](NOTICE). Test bytes are synthetic.

The paired headset advertises Serial Port Profile (UUID 0x1101). Query SDP at connection time. On the first E1769 the serial channel was 1, and channel 2 served hands-free audio. The serial connection stayed quiet during two manual shutter presses. The client sends a request to initiate each operation.

## Startup

OpenReFrame sends `00 27 01 00 04 FF 00 A0 00` once when opening the link, following CyanBridge. This queries maximum packet size and AI kit support. The next request has sequence 1. If the initial reply is absent after three seconds, the client proceeds with the default packet size. A late capability reply is ignored when waiting for battery information.

On an E1769 with Bluetooth firmware 0.1.1.5 the updated client saw RFCOMM MTU 256, an 11-byte startup reply reporting a maximum packet size of 255, then a 23-byte device info reply. The first successful run took 389 ms including discovery. The earlier build timed out on device info. Both startup ordering and asynchronous buffer lifetime changed between runs, so the cause has not been isolated.

## Packets

Each packet starts with five bytes, followed by the specified number of data bytes.

| Offset | Meaning |
| --- | --- |
| 0 | Sender sequence, wraps modulo 16 |
| 1 | Command |
| 2 | 1 request, 2 reply, 3 notification |
| 3 | High nibble is the last fragment index, low nibble the current index |
| 4 | Payload length in bytes for this fragment |

A read can contain less than one packet or several. The reader joins matching fragments in order. It skips interleaved assistant envelopes delimited by `55 AA` and `A5 5A`. The sequence field may skip values. A fragment index gap fails the exchange. Outgoing requests fit within the default 20-byte packet size. All examples are hexadecimal.

| Request, assuming sequence zero | Result |
| --- | --- |
| `00 27 01 00 02 01 00` | Battery only |
| `00 27 01 00 06 01 00 02 00 86 00` | Battery, firmware and model |
| `00 E0 01 00 00` | Camera chip ID in response byte zero |
| `00 E9 01 00 00` | Camera firmware string |
| `00 EA 01 00 00` | Used and free MiB as two little-endian UInt32 values |
| `00 EF 01 00 00` | Photo, video and audio counts as three little-endian UInt32 values |
| `00 E1 01 00 01 01` | Request one AI photo, sent via E3 notifications |

Device info replies use type-length-value fields. For example, `00 27 02 00 03 01 01 D2` reports 82% and charging. The high bit is the charging flag. Firmware bytes are reversed for display. No serial number is requested.

E9, EA and EF require a zero-status response and a data notification, in either order. E1 also needs a zero status. E3 data starts with 1 for more or 0 for final. Some firmware places the JPEG end marker in the last data chunk and sends a separate final byte count. A nonzero count must equal the assembled JPEG size. The E1769 has also sent a four-byte zero trailer after a JPEG end marker. In that case OpenReFrame treats the length as unavailable and requires an ImageIO decode with complete status before returning a photo. The assembler limits an image to 8 MiB. JPEG markers alone cannot prove the integrity of every intermediate byte.

The E1769 can send the E9 and EF notifications before the corresponding acknowledgement. EA can arrive in the opposite order. The two packets can share one RFCOMM read or span multiple reads. For photos, camera-close (E2) and work-state (F6) notifications may precede the E3 trailer. Wait for that trailer even if the camera has already shut down.

The optional capture trace counts changes in the transport sequence that skip the expected next value. A gap can include other traffic. Without a byte count, even an image that decodes could have visible artifacts.

## Hardware checklist

1. Verify `info` against a known model and `battery` against its companion app. Use one client at a time.
2. Compare `camera` and `media` to the device's reported firmware and counts. These operations can wake the coprocessor.
3. Test `capture` once on a neutral subject. Check the JPEG dimensions and contents before reporting success.

A different client reported status 254 on its Wi-Fi RTSP command for the initial E1769. A successful photo would establish still capture only. [WearKit's AB Mate guide, section 7](https://github.com/htangsmart/WearKit-SDK-Android/blob/master/guide/wearkit-cn.md) describes separate RTSP and JPEG live capability checks. Support for those modes remains unknown on this device.
