#!/bin/sh
# Notchy's command line tool: talks to the running app over its control socket.
# Works over SSH, e.g. to create a pairing code when you're away from the Mac:
#   /Applications/Notchy.app/Contents/Resources/notchy-cli.sh pair
# Settings → Remote → "Install notchy command" links it as `notchy`.
SOCK="$HOME/Library/Application Support/Notchy/control.sock"
if [ ! -S "$SOCK" ]; then
  echo "Notchy isn't running (no control socket). Start it with: open /Applications/Notchy.app" >&2
  exit 1
fi
if [ $# -eq 0 ]; then set -- help; fi
printf '%s\n' "$*" | /usr/bin/nc -U "$SOCK"
