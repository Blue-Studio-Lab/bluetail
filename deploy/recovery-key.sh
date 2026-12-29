#!/bin/bash
# Optional. Run it on the Mac. Lets the Proxmox server ask this Mac two things and nothing else: its state,
# and its sign-in screen, so the phone can bring the Mac back after a restart.
#   deploy/recovery-key.sh root@SERVER SERVER_IP[,SERVER_IP]
# Undo: delete the line that ends in bluetail-recovery from ~/.ssh/authorized_keys.
set -euo pipefail
cd "$(dirname "$0")"
H="${1:?usage: deploy/recovery-key.sh root@SERVER SERVER_IP}"; F="${2:?name the address the server calls from}"
[[ "$F" =~ ^[0-9a-fA-F.:,/]+$ ]] || { echo "that is not an address"; exit 1; }
A="$HOME/.ssh/authorized_keys"; R="$HOME/.ssh/bluetail-recovery"
mkdir -p "$HOME/.ssh"; chmod 700 "$HOME/.ssh"; [ -f "$A" ] || install -m 600 /dev/null "$A"
install -m 755 recovery.sh "$R"
# This Mac's own SSH keys, so the server never gives its password to another machine.
awk '{print "bluetail-mac", $1, $2}' /etc/ssh/ssh_host_*_key.pub | ssh "$H" 'umask 077; mkdir -p /var/lib/bluetail; cat > /var/lib/bluetail/known_hosts'
P=$(ssh "$H" 'umask 077; K=/var/lib/bluetail/mac_key; [ -f $K ] || ssh-keygen -q -t ed25519 -N "" -C bluetail-recovery -f $K; cat $K.pub')
[[ "$P" =~ ^ssh-ed25519\ [A-Za-z0-9+/=]+\ bluetail-recovery$ && "$P" != *$'\n'* ]] || { echo "unexpected key"; exit 1; }
if ! grep -qF "$P" "$A"; then
  cp -p "$A" "$A.before-bluetail"
  [ -z "$(tail -c1 "$A")" ] || echo >> "$A"
  echo "restrict,from=\"$F\",command=\"$R\" $P" >> "$A"
fi
echo "done"
