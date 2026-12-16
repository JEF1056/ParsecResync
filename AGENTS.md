# Install ParsecResync on a machine

Steps for an agent installing this app on a Mac. Run them in order. Each step
has a check. A failed check means stop and report it, do not continue.

You need ssh access to the target Mac and a passwordless sudo there. The
target needs Parsec.app already installed at `/Applications/Parsec.app`.

## 0. Preflight

```sh
ssh <host> 'sw_vers -productVersion; uname -m; stat -f%Su /dev/console; ls -d /Applications/Parsec.app'
```

Check: macOS 14 or later, and `/Applications/Parsec.app` exists. Report the
console user. Every later step installs for that user.

## 1. Build, or take the release

Build from a checkout of this repo:

```sh
./build.sh test
```

Check: the last line says `Built dist/ParsecResync.app and dist/ParsecResync.zip`,
and the test line says `0 failure(s)`.

Also check the binary's minimum OS. It must not be newer than the target Mac:

```sh
otool -l dist/ParsecResync.app/Contents/MacOS/ParsecResync | grep -A2 LC_BUILD_VERSION | grep minos
```

`build.sh` passes `-target <arch>-apple-macos14.0`, so this should read 14.0.
If it reads the build host's version instead, LaunchServices refuses to launch
the app on older Macs with error -10825, and `open` fails with no other clue.

To install a shipped build instead, download the zip:

```sh
gh release download --repo JEF1056/ParsecResync --pattern '*.zip' --dir /tmp
unzip -q /tmp/ParsecResync.zip -d /tmp/parsecresync
```

Check: `/tmp/parsecresync/Install.command` and
`/tmp/parsecresync/ParsecResync.app` both exist.

## 2. Copy the app and write the sudoers line

From a checkout, `./install.sh` does this. Over ssh, run it directly:

```sh
ssh <host> 'sudo rm -rf /Applications/ParsecResync.app
sudo cp -R /path/to/ParsecResync.app /Applications/
sudo chown -R "$(stat -f%Su /dev/console)":admin /Applications/ParsecResync.app
sudo xattr -dr com.apple.quarantine /Applications/ParsecResync.app
printf "%s ALL=(root) NOPASSWD: /usr/bin/lldb, /Applications/ParsecResync.app/Contents/Resources/memscan\n" "$(stat -f%Su /dev/console)" | sudo tee /etc/sudoers.d/parsecresync >/dev/null
sudo chmod 0440 /etc/sudoers.d/parsecresync
sudo chown root:wheel /etc/sudoers.d/parsecresync'
```

The sudoers line is what lets size detection attach lldb to parsecd as root.
Without it every scan fails and the app runs on config rules only.

Check:

```sh
ssh <host> 'ls -l /etc/sudoers.d/parsecresync; TERM=xterm sudo -n /usr/bin/lldb --version'
```

The file must be `-r--r----- root wheel`. The lldb command must print a
version, not a password prompt. Set `TERM`: an ssh session has none, and lldb
then prints a terminfo warning instead of its version.

## 3. Start the app

```sh
ssh <host> 'open /Applications/ParsecResync.app'
```

Check after a few seconds:

```sh
ssh <host> 'pgrep -lx ParsecResync; cat "$HOME/Library/Application Support/ParsecResync/parsecresync.lock"; echo; pgrep -x parsecd'
```

The app PID and the lock file PID must match. `parsecd` must be running.

## 4. Verify size detection can work

```sh
ssh <host> 'PID=$(pgrep -f "/Applications/Parsec.app/Contents/MacOS/parsecd" | head -1); sudo -n lldb -b -p "$PID" -o "memory find -s \"resolutionX\\\":" -c 1 0x100000000 0x7fffffffffff" detach quit 2>&1 | tail -3; sudo -n kill -CONT "$PID"'
```

Check: lldb prints process attach output, not `attach failed` or a permission
error. Always send `kill -CONT` after. Detach leaves parsecd stopped.

## 5. Report what the user must do by hand

These need a GUI and cannot be scripted:

- **Launch at Login.** Open the menu bar icon, turn on the toggle.
- **Parsec permissions**, only if Parsec does not already stream video and
  accept input. System Settings → Privacy & Security → Screen Recording and
  Accessibility → add `/Applications/Parsec.app` to both.
- **Virtual USB driver**, only if mouse, keyboard or touch do not work in a
  session. Parsec settings → Host tab → "Parsec Virtual USB". Without it
  `mty_hid_create` fails and no input arrives.

## Notes

- The app is ad-hoc signed and not notarized. Step 2 clears the quarantine
  flag, so Finder opens it without the right-click dance.
- Do not re-sign parsecd. `sudo -n lldb` attaches to the stock Developer ID
  binary, and an ad-hoc signature would break the TCC grants that match
  Parsec's designated requirement.
- The host runs as the logged-in user, never as root. A root parsecd gets
  attributed to this app by tccd and its TCC requests are denied silently.
- `displayplacer` is bundled in the app. The target needs no Homebrew.
- The media pause is bundled too: `MediaRemoteAdapter.framework` plus
  `mediaremote-adapter.pl` (vendored from ungive/mediaremote-adapter, BSD-3).
  macOS 15.4+ gates direct MediaRemote to `com.apple.*` bundle ids, so the app
  runs the MR call inside `/usr/bin/perl` (`com.apple.perl`), which the
  now-playing daemon trusts. One command pauses whatever owns now playing,
  Chrome/YouTube included. No TCC prompts, no per-app AppleScript.
- Config lives at `~/Library/Application Support/ParsecResync/config.json`.
  It is optional. See `docs/CONFIG.md`.