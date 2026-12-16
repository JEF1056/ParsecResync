#!/bin/sh
# Install ParsecResync. Safe to run twice.
#
# Two ways to run it:
#   - A person: double-click Install.command in the release zip. Terminal opens,
#     asks for your password once, and does the rest.
#   - An agent over ssh:  ssh <host> 'sh -s' < install.sh   (needs passwordless sudo)
#
# What it does: copies the app to /Applications, clears the Gatekeeper flag, and
# grants passwordless root for size detection. Then it starts the app and checks.
set -eu
cd "$(dirname "$0")"

# Find the app next to this script, in dist/, or already installed.
APP=""
for candidate in "./ParsecResync.app" "./dist/ParsecResync.app" "/Applications/ParsecResync.app"; do
  if [ -d "$candidate" ]; then APP="$candidate"; break; fi
done
if [ -z "$APP" ]; then
  echo "ParsecResync.app not found. Unzip the release next to this script, or run ./build.sh." >&2
  exit 1
fi

# The logged-in user owns the app and gets the sudo grant. /dev/console names the
# GUI user even when this runs over ssh as root.
USER="$(stat -f%Su /dev/console)"
echo "Installing for user: $USER"

echo "[1/4] Copying the app to /Applications"
sudo rm -rf /Applications/ParsecResync.app
sudo cp -R "$APP" /Applications/
sudo chown -R "$USER":admin /Applications/ParsecResync.app

echo "[2/4] Clearing the Gatekeeper quarantine flag"
# Ad-hoc signed and not notarized. Without this, Finder blocks the first open.
sudo xattr -dr com.apple.quarantine /Applications/ParsecResync.app

echo "[3/4] Granting passwordless root for size detection"
# Size detection reads parsecd memory as root: memscan (primary, does not stop the
# process) with lldb as fallback. Without this line every scan fails and the app
# quietly falls back to config rules.
printf '%s ALL=(root) NOPASSWD: /usr/bin/lldb, /Applications/ParsecResync.app/Contents/Resources/memscan\n' "$USER" | sudo tee /etc/sudoers.d/parsecresync >/dev/null
sudo chmod 0440 /etc/sudoers.d/parsecresync
sudo chown root:wheel /etc/sudoers.d/parsecresync

echo "[4/4] Starting the app"
open /Applications/ParsecResync.app || echo "Could not auto-start. Open ParsecResync from the menu bar or /Applications."

# Verify, so a human and an agent get the same clear answer.
sleep 2
if pgrep -x ParsecResync >/dev/null; then
  echo "Done. ParsecResync is running (pid $(pgrep -x ParsecResync))."
else
  echo "Done. The app did not start on its own — open it from /Applications." >&2
fi
echo
echo "Two one-time steps need your hands (the menu bar icon is a desktop/computer glyph):"
echo "  - Launch at Login: open the menu bar icon and turn on the toggle."
echo "  - Parsec permissions, only if Parsec does not already stream: System Settings"
echo "    -> Privacy & Security -> Screen Recording and Accessibility, add Parsec.app."
echo "Media pauses automatically. No extra settings needed."