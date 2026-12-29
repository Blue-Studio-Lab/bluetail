# Architecture

Three programs, one protocol.

| Folder | What | Language |
|---|---|---|
| `agent/` | `bluetaild`, the service. The same program on the Mac and on Proxmox VE. It signs people in, decides what each may do, writes the log, and runs terminals and Proxmox commands | Go, standard library only |
| `mac/` | The menu bar app. It captures the screen and sound, and makes the pointer and key events. It starts `bluetaild` and talks to it over stdin and stdout, so it never opens a port | Swift |
| `ios/` | The app | SwiftUI and UIKit |

## The connection

TCP over Tailscale, then TLS 1.3 with the certificate pinned at pairing. Then frames: a length, one byte of type, and the content. The types are at the top of [`wire.go`](../agent/wire.go).

The order of a sign-in is at the top of [`auth.go`](../agent/auth.go). Each proof covers the computer's certificate, a fresh number and that TLS connection's own value, so it is useless anywhere else or a second time.

The control channel, the screen and each terminal have a connection of their own, so a heavy screen does not hold up a terminal.

## The screen

ScreenCaptureKit → HEVC in hardware → frames → VideoToolbox on the phone. The phone says which frame is on the glass. When the network falls behind, frames are skipped until the next one that can stand alone: late is worse than missing.

The pointer travels apart from the picture, so it stays quick on a slow network.

## The sound

ScreenCaptureKit → Opus, 20 ms at a time → AVAudioEngine, with about 80 ms of cushion. Silence sends nothing. "Only on this device" mutes the Mac's output and puts it back when you leave.

## Unlocking

[`Unlock.swift`](../mac/Sources/Unlock.swift) asks macOS whether the password is right, wakes the display and types it, looking at the lock again before every letter. If that cannot work, the service tries Screen Sharing on the same Mac.

## The server's screen

[`console_linux.go`](../agent/console_linux.go) reads the active text console (`/dev/vcsa`) and types with a virtual keyboard (`/dev/uinput`). One person at a time, with a Face ID signature.

## The demo

`tools/demo.sh` runs the real service and protocol over loopback, with an invented Mac and server behind. Its terminal answers a few fixed words and runs nothing.
