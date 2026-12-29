<div align="center">

<img src="ios/BLUETAIL/Assets.xcassets/AppIcon.appiconset/icon.png" width="112" alt="BLUETAIL logo: a whale's tail">

# BLUETAIL

**Your Mac and your Proxmox server, from your iPhone or iPad.**

See the Mac's screen, hear it, type on it, unlock it. Open terminals, run virtual machines, read the server's HDMI console. Over your own Tailscale network, behind Face ID, with no account and nobody in the middle.

[![CI](https://github.com/Blue-Studio-Lab/bluetail/actions/workflows/ci.yml/badge.svg)](https://github.com/Blue-Studio-Lab/bluetail/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/license-Apache--2.0-0a63ff)](LICENSE)
[![Built by Blue Studio Lab](https://img.shields.io/badge/built%20by-Blue%20Studio%20Lab-0a63ff)](https://github.com/Blue-Studio-Lab)

[![BLUETAIL moving the pointer, typing and choosing where the sound plays](docs/media/demo.gif)](docs/media/demo.mp4)

[Watch the whole demo, 52 seconds, with sound](docs/media/demo.mp4)

</div>

## The need

It started with a real one: getting into the server at work while away from it. One app showed the Mac's screen, another managed the server, and neither helped when the Mac was locked or the server did not finish starting.

BLUETAIL puts that in one place, on the phone you already carry, without opening your computers to the internet.

## Built on Tailscale

[Tailscale](https://tailscale.com) is part of the design, not an extra. **BLUETAIL does not connect without it, not even on the same Wi-Fi.**

| Tailscale does | BLUETAIL does |
|---|---|
| Joins your phone and your computers in a private network, from anywhere with internet | Shows the screen, sound, terminals and machines |
| Finds the way through routers, with no ports to open | Listens only inside that network |
| Says which device and account is calling | Asks for its own key, Face ID and a signature on top |

So there are two locks: somebody who gets into your Tailscale network still cannot use BLUETAIL without a paired device. The cost: if Tailscale is down or signed out, there is no other way in. The one exception is the [guests' door](docs/SETUP.md#optional-guests-without-tailscale), off by default, which never controls the Mac.

BLUETAIL is an independent project, not made or endorsed by Tailscale.

## What makes it different

- **One app for both.** Remote desktops show a screen; server apps manage a server. BLUETAIL does both together, in cards you arrange.
- **It helps when things go wrong.** Unlock a locked Mac from the phone. See the server's text console, with or without a monitor connected. Optionally, let the server bring the Mac back after a restart.
- **Nothing in the middle.** No BLUETAIL account, no relay of ours, no telemetry. The service listens only on your Tailscale address, unless you turn on the guests' door.
- **The key stays in the iPhone.** It lives in the Secure Enclave and answers only to Face ID. Power, services, new terminals and people each need a new signature, and go in a log.
- **You can read all of it.** One small service in Go with no outside libraries, and native Swift apps.

| | | | |
|---|---|---|---|
| ![Workspaces](docs/media/workspaces.png) | ![The Mac's screen with the trackpad](docs/media/screen.png) | ![Proxmox machines](docs/media/server.png) | ![Terminal](docs/media/terminal.png) |

<sub>The pictures and the video come from the built-in demo: an invented Mac and an invented server.</sub>

## Try it in five minutes, with nothing to connect

You need an Apple silicon Mac with Xcode 26 or later and [Go](https://go.dev/dl/) 1.27 or later.

```bash
git clone https://github.com/Blue-Studio-Lab/bluetail && cd bluetail
tools/demo.sh
```

It opens the app in the iPhone simulator, paired with an invented Mac and server. It does not show or control your computer.

For the real thing, follow **[the setup guide](docs/SETUP.md)**.

## What it can do

| On the Mac | On Proxmox VE | For everyone |
|---|---|---|
| Live screen, HEVC from the Mac's own encoder | Virtual machines and containers: start, shut down, restart, stop | Cards you arrange, one tap to change |
| Sound on the phone, on the Mac, or both | Snapshots and backups | Terminals that wait for you, up to 30 minutes |
| On-screen trackpad, keyboard, dictation, shortcuts | Services and terminals inside containers | iPhone and iPad, in English and Spanish |
| Several displays and virtual desktops | The HDMI text console, with keyboard | Guests: only what you choose, until the day you choose |
| Lock and unlock, services, what is using the Mac | Load, memory, disks | An activity log that shows if a line was changed |

## What it cannot do

- **It needs Tailscale**, on and signed in, on the phone and on each computer. Its free Personal plan is for non-commercial use; a business needs a paid one.
- **You build the app yourself** with Xcode. It is not in the App Store. With a free Apple account the app must be installed again every 7 days.
- **One Mac and one Proxmox server** per app. No Windows, no Linux desktop, no Intel Mac, no Android.
- **The server's screen is text only.** It shows the console, not a graphical desktop, and types with a US layout.
- **It cannot wake a sleeping Mac.** Keep the Mac from sleeping if you need it at any time.
- **No file transfer and no microphone.** The clipboard is text.
- **After a restart, a Mac with FileVault waits for its password.** The server can type it for you if you [set that up](docs/SETUP.md#optional-bring-the-mac-back-after-a-restart).
- **Protected video** (films from streaming services) is black, as in any screen capture.

**Not tested enough yet:** a physical mouse and keyboard on a real iPad, recovery after a real power cut, unlocking across different macOS versions, and the guests' door against a live Cloudflare account. Reports are welcome.

Windows, Linux, cost, data use, a lost phone? **[Questions and answers](docs/FAQ.md)**.

## How it works

```mermaid
flowchart LR
  P["iPhone or iPad<br>key in the Secure Enclave"] -- "Tailscale + pinned TLS 1.3" --> M["bluetaild on the Mac"]
  P -- "Tailscale + pinned TLS 1.3" --> S["bluetaild on Proxmox VE"]
  M --- E["Menu bar app<br>screen, sound, keys"]
  S --- V["Machines, services,<br>HDMI console"]
```

More in [the architecture notes](docs/ARCHITECTURE.md). What it protects and what it does not: **[SECURITY.md](SECURITY.md)**.

## License and credit

Free under [Apache 2.0](LICENSE), **business use included**. The one thing we ask, and the license requires: keep the [NOTICE](NOTICE) with the credit to Blue Studio Lab in what you share or sell. The name and logo have [their own short rules](TRADEMARKS.md).

The idea of a phone that drives a Mac over Tailscale was inspired by [tailremote](https://github.com/lewisorton/tailremote). BLUETAIL is a separate work.

BLUETAIL is not affiliated with Tailscale, Proxmox, Cloudflare or Apple.
