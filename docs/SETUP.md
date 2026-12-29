# Setup

You need:
- an Apple silicon Mac with macOS 15 or later, Xcode 26 or later and Go 1.27 or later;
- an iPhone or iPad with iOS 26 or later;
- [Tailscale](https://tailscale.com/download) signed in on the phone, on the Mac and, if you have one, on the Proxmox server.

You can install only the Mac, only the server, or both.

## 1. The Mac

```bash
mac/build.sh
deploy/mac.sh
```

A whale's tail appears in the menu bar. From its menu, open **Screen Recording** and **Accessibility** and turn BLUETAIL on in both. It starts by itself when you sign in.

> Without a certificate, macOS forgets those permissions each time you build. To keep them, run `security find-identity -v -p codesigning` and build with `SIGN_ID="the long number" mac/build.sh`.

## 2. The app

```bash
cp ios/Local.example.xcconfig ios/Local.xcconfig
```

Write in it a bundle identifier of your own and your Apple team ID. Then open `ios/BLUETAIL.xcodeproj` in Xcode, choose your iPhone and press Run.

## 3. Pair the Mac

On the Mac: menu bar > **Pair an iPhone…**. On the phone: **Add a computer**, and scan the code. It works once, for 10 minutes. It gives full control, so do not send it to anybody.

## 4. The Proxmox server

You need SSH as root.

```bash
deploy/proxmox.sh root@SERVER
ssh root@SERVER bluetaild pair
```

`pair` prints a code as text that gives full control. Make sure nobody is watching your Mac's screen through BLUETAIL when you run it. Copy it to the phone (Universal Clipboard works) and use **Add a computer > Paste**.

To check either computer: `bluetaild check`. On the Mac it is inside `~/Applications/BLUETAIL.app/Contents/MacOS/`.

## Configuration

Each computer reads `config.json` when it starts: in `~/Library/Application Support/BLUETAIL` on the Mac and `/var/lib/bluetail` on the server. See the [examples](../examples). Restart BLUETAIL after a change.

| Field | Where | What it is |
|---|---|---|
| `name` | both | The name on the phone |
| `port` | both | 7480 if you leave it out |
| `services` | Mac | LaunchAgents you want to see and restart: `"label": "Name"` |
| `guests` | server | Names, notes and services of each machine, by its number. `critical` adds a warning before turning it off |
| `backupStorage`, `backupDir` | server | Where backups go and where they are read |
| `mac` | server | Your Mac, for the recovery below |

## Optional: bring the Mac back after a restart

After a restart, a Mac with FileVault waits for its password and BLUETAIL is not running yet. The server can reach it over the local network and type the password you send.

1. On the Mac, turn on **Remote Login** and **Screen Sharing** in System Settings > General > Sharing. If **Remote Management** is on instead, give your user **Observe** and **Control** there; without them macOS refuses even the right password.
2. Fill in `mac` in the server's `config.json`.
3. On the Mac: `deploy/recovery-key.sh root@SERVER SERVER_IP`

The key it makes can ask the Mac for two things, its state and its sign-in screen. It opens no terminal and moves no files.

On the phone: **Server > Recover the Mac after a restart**. The first time opens the disk; about two minutes later, do it again to open the session.

## Optional: guests without Tailscale

This opens a door to the internet. Leave it off unless you need it.

1. Make a Cloudflare Tunnel from a public name to `127.0.0.1:7481`.
2. Protect that name with a Cloudflare Access application that lists the emails you allow.
3. Add to `config.json`: `"door": {"listen": "127.0.0.1:7481", "host": "mac.example.com", "team": "https://yourteam.cloudflareaccess.com", "aud": "the application's AUD tag"}`
4. Build the app with `GUEST_DOMAIN = example.com` in `Local.xcconfig`.

An invitation from the app does not add the email to Cloudflare: add it there too.

## Remove it

- Mac: `launchctl bootout gui/$(id -u)/io.github.bluestudiolab.bluetail`, then delete `~/Applications/BLUETAIL.app` and `~/Library/LaunchAgents/io.github.bluestudiolab.bluetail.plist`.
- Server: `systemctl disable --now bluetail`, then delete `/usr/local/bin/bluetaild` and `/etc/systemd/system/bluetail.service`.
- If you made the recovery key: delete the line ending in `bluetail-recovery` from `~/.ssh/authorized_keys`.
