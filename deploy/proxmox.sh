#!/bin/bash
# Installs or updates the service on a Proxmox VE server.   deploy/proxmox.sh root@SERVER
# Undo, on the server: systemctl disable --now bluetail; rm /usr/local/bin/bluetaild /etc/systemd/system/bluetail.service
set -euo pipefail
cd "$(dirname "$0")/.."
H="${1:?usage: deploy/proxmox.sh root@SERVER}"
mkdir -p build
(cd agent && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o ../build/bluetaild-linux .)
scp -q build/bluetaild-linux "$H:/usr/local/bin/bluetaild.new"
scp -q deploy/bluetail.service "$H:/etc/systemd/system/bluetail.service"
ssh "$H" 'umask 077; mkdir -p /var/lib/bluetail
[ -f /usr/local/bin/bluetaild ] && cp -p /usr/local/bin/bluetaild /usr/local/bin/bluetaild.prev
chmod 755 /usr/local/bin/bluetaild.new; mv /usr/local/bin/bluetaild.new /usr/local/bin/bluetaild
systemctl daemon-reload; systemctl enable -q bluetail; systemctl restart bluetail; sleep 3; systemctl is-active bluetail; ss -ltnp | grep bluetaild'
