#!/bin/sh
# The only thing the Proxmox recovery key can run on this Mac (see authorized_keys).
#   state   is the Mac at its sign-in window, locked, or open?
#   screen  the Mac's own Screen Sharing, which asks for the user's password
case "$SSH_ORIGINAL_COMMAND" in
state)
  i=0
  while [ $i -lt 200 ]; do
    if [ "$(/usr/bin/stat -f %Su /dev/console)" = root ]; then echo login
    elif /usr/sbin/ioreg -n Root -d1 | /usr/bin/grep -q '"IOConsoleLocked" = Yes'; then echo locked
    else echo open; fi
    i=$((i+1)); sleep 0.3
  done ;;
screen) exec /usr/bin/nc 127.0.0.1 5900 ;;
*) echo "not allowed" >&2; exit 1 ;;
esac
