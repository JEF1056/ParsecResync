#!/bin/sh
# Install ParsecResync: copy the app to /Applications, clear the Gatekeeper
# flag, and grant passwordless lldb so size detection works.
#
# Run from a Terminal, or double-click Install.command in the release zip.
set -eu
cd "$(dirname "$0")"

# Look for the app next to this script, in dist/, or already installed.
APP=""
for candidate in "./ParsecResync.app" "./dist/ParsecResync.app" "/Applications/ParsecResync.app"; do
  if [ -d "$candidate" ]; then APP="$candidate"; break; fi
done
if [ -z "$APP" ]; then
  echo "ParsecResync.app not found. Unzip the release next to this script, or run ./build.sh." >&2
  exit 1
fi

# The logged-in user owns the app and gets the sudoers grant. /dev/console
# names the GUI user even when this runs over ssh as root.
USER="$(stat -f%Su /dev/console)"

sudo rm -rf /Applications/ParsecResync.app
sudo cp -R "$APP" /Applications/
sudo chown -R "$USER":admin /Applications/ParsecResync.app

# Ad-hoc signed and not notarized. Drop the quarantine flag so Finder opens
# the app without the right-click dance.
sudo xattr -dr com.apple.quarantine /Applications/ParsecResync.app

# Size detection attaches lldb to parsecd as root. Without this line every
# scan fails and the app quietly falls back to config rules.
printf '%s ALL=(root) NOPASSWD: /usr/bin/lldb\n' "$USER" | sudo tee /etc/sudoers.d/parsecresync >/dev/null
sudo chmod 0440 /etc/sudoers.d/parsecresync
sudo chown root:wheel /etc/sudoers.d/parsecresync

echo "Installed /Applications/ParsecResync.app for $USER."
echo "Starting it."
open /Applications/ParsecResync.app