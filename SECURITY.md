# Security

BLUETAIL gives full control of a computer. Read this before you install it.

## Report a problem

Use **Security > Report a vulnerability** on GitHub, not a public issue. Leave out real addresses, codes and passwords.

This is a young project and has had no independent security audit.

## How it protects you

- **Not on the internet.** The service listens only on the computer's Tailscale address. The one exception is the guests' door, which is off until you configure it.
- **One key per device.** Pairing makes a key in the iPhone's Secure Enclave; it cannot be copied out, and it works only after Face ID. There is no BLUETAIL account and no BLUETAIL server.
- **Pinned TLS 1.3.** The pairing code carries the computer's certificate fingerprint. The app talks to no other.
- **Big changes are signed.** Power, services, new terminals and people need a new Face ID signature of that exact action. Controlling the Mac's screen, locking, unlocking and recovery use the session that is already open.
- **Sessions end.** After 8 hours, or 10 minutes unused. A device you mark as trusted keeps its session up to 30 days, 24 hours unused. Other full or view-only devices pair again every 30 days; guests last until their last day.
- **Guests are limited by the service, not by the app.** They get only what you chose, with their email, until their last day. They can never control the Mac's screen or open a terminal on it, and on Proxmox they get terminals only in unprivileged containers. Every guest of the Mac also sees its load, memory, disk and whether it is locked.
- **A log you can check.** Each line of `activity.jsonl` is chained to the one before. `bluetaild activity` tells you if a line was changed, but not if the last lines were deleted. Somebody with full control of the computer could still rewrite the whole file.

## What it does not protect you from

- Somebody who already has your account on the Mac, or root on the server.
- A person with your unlocked iPhone *and* your face, or a device with full control that you do not remove. Remove one with **Security > People and devices**, or `bluetaild revoke ID`.
- Your Tailscale account being taken. Use two-factor sign-in there. The attacker would still need a paired device.

## The Mac password

You type it on the phone to unlock the Mac. It travels inside the encrypted connection, macOS checks it, and it is typed only while the lock screen is showing. It is not logged or kept. If Accessibility is off, the fallback through Screen Sharing looks at the lock only before the first letter. In the recovery after a restart, the server sends it over SSH and holds it for a moment in a file in memory (`/run`).

On Proxmox the service runs as root, because it starts and stops machines.
