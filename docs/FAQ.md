# Questions

## What it works on

| | Control it with BLUETAIL | Use it as the remote control |
|---|---|---|
| **iPhone and iPad**, iOS 26 or later | No | **Yes** |
| **Mac** with Apple silicon, macOS 15 or later | **Yes**: screen, sound, keyboard, terminal | No |
| **Proxmox VE** on an Intel or AMD server | **Yes**: machines, terminal, text console | No |
| **Ordinary Linux** (Ubuntu, Debian, Fedora) | No | No |
| **Windows** | No | No |
| **Android** | No | No |

**A Linux or Windows machine inside Proxmox?** You can start, stop, snapshot and back it up. A Linux container also gets a terminal. You do not see the desktop of a virtual machine.

**Will there be Linux and Windows versions?** There is no date. Controlling a Mac *from* Windows or Linux needs a new app that speaks the [same protocol](ARCHITECTURE.md). Controlling a Windows or Linux desktop needs new screen, sound and keyboard code. Help is welcome: open an issue first.

## Why this and not another one?

**If you need Windows, Linux or Android today, use [RustDesk](https://rustdesk.com).** It is open source and covers far more systems. If you only manage Proxmox, look at Proxmox's own app too.

BLUETAIL is for one case: a person with a Mac and, perhaps, a Proxmox server, who wants both in one iPhone app. What we built it around:

- the Mac's screen and the server's machines together;
- unlocking the Mac from the phone, with the password checked by macOS first;
- the server's text console, for when it does not finish starting;
- a key in the Secure Enclave, and a new Face ID signature for power, services, new terminals and people;
- no relay, account or telemetry of ours.

Other apps have some of these. We have not tested them all side by side, so we do not claim to be the only one or the fastest.

## Cost and license

**Is it free?** Yes, for business too, under Apache 2.0. Keep the [NOTICE](../NOTICE) with the credit.

**Is everything it needs free?** Not always:
- **Tailscale's** free Personal plan is for non-commercial use. A business needs one of its [paid plans](https://tailscale.com/pricing).
- **Apple:** with a free account, the app stops after 7 days and you install it again. The paid developer program extends that to a year.

**Can I sell something made with it?** Yes. Keep the NOTICE, and do not call your version BLUETAIL. See [the name rules](../TRADEMARKS.md).

**Is there support?** Only GitHub issues, with no promised time. It comes without a warranty.

## Tailscale

**Does it work without Tailscale?** No, not even at home on the same Wi-Fi. The service has no other address. Guests are the one exception, through a [door](SETUP.md#optional-guests-without-tailscale) that is off by default.

**Does it work away from home or the office?** Yes, from anywhere with internet, mobile data included, with Tailscale on in the phone and in the computer.

**Why not open a port instead?** Because full control of a computer would then face the whole internet.

**What if Tailscale is down?** There is no second way in for your own devices.

## Security

**Can somebody on the internet reach my Mac?** The service listens only on your Tailscale address, unless you turn on the guests' door.

**Can Blue Studio Lab see my screen?** No. Nothing goes through us.

**What if I lose my phone?** From another device with full control: **Security > People and devices**, and remove it. Or, on the computer, `bluetaild devices` and then `bluetaild revoke ID`. Remove it from Tailscale too.

**Has it been audited?** Not by an outside firm. [SECURITY.md](../SECURITY.md) says what it protects and what it does not.

**Can I use it at work?** Ask whoever manages the computer first. Whoever is paired sees everything on that screen.

## Daily use

**Does it work when the Mac is asleep?** No. BLUETAIL keeps the display on while you watch, but it cannot wake a sleeping Mac from far away. For a Mac you need to reach at any time, turn on *Prevent automatic sleeping when the display is off* in System Settings.

**And after a restart or a power cut?** With FileVault, the Mac waits for its password before anything of ours runs. A Proxmox server can [type it for you](SETUP.md#optional-bring-the-mac-back-after-a-restart). Without one, somebody has to type it at the Mac. A computer that stays off after a power cut needs its own setting to start again.

**Why does macOS ask again about recording the screen?** Since macOS 15, Apple asks from time to time for apps like this one. Say yes. If nobody does, the picture may stop, so check before a trip.

**How much data does it use?** At most, with sound apart:

| Quality | Limit | About |
|---|---|---|
| Save data | 1.5 Mbit/s | 11 MB a minute |
| Normal | 8 Mbit/s | 60 MB a minute |
| Sharpest | 25 Mbit/s | 190 MB a minute |

A still screen uses much less.

**Does the person at the Mac see what I do?** Yes. It is the same screen, not a second session.

**Can I have several Macs?** Not in one app yet: one Mac and one Proxmox server.

**Can it send files, print or use my microphone?** No. Text can be copied both ways.

**How do I update?** `git pull`, build and install again, as in [the setup guide](SETUP.md). Nothing updates by itself.
