# ParsecResync

Per-client display resolution for the Parsec **host** on macOS.

![logo](docs/logo.svg)

## What the app does

The Parsec host streams one Mac display. Parsec does not change the display
resolution by itself. The stream matches the current mode of the host display.
If your Mac runs at 2560x1440, every client gets that size. That includes a
phone.

ParsecResync changes the mode for you:

1. It watches the Parsec log file for client connections.
2. When a client connects, it reads the size the client wants.
3. It sets every connected display that supports the target mode. You can pin
   one display in config with `display`. Example: with no pin, a 720p stream
   for an Android phone resizes both monitors to 1280x720.
4. When the last client leaves, it restores the original mode.
5. While a session is live, it holds a power assertion so macOS does not
   idle-sleep the display and lock the screen mid-session.
6. When a client enters and when the last client leaves, it pauses whatever
   media is playing (Spotify, IINA, QuickTime, VLC, browser video). Paused
   media stays paused. The app does not start or resume anything. Chrome needs
   a one-time setting: View > Developer > "Allow JavaScript from Apple Events".

## The Parsec host runs as you

ParsecResync supervises the stock Parsec host. `parsecd` runs as your user.
Parsec.app starts it, or the watchdog in this app starts it. You need no root
and no TCC surgery. TCC grants for `tv.parsec.www` live in your user database,
so they survive Parsec updates.

ParsecResync needs no Screen Recording permission. It never captures pixels.
It runs one privileged command, `sudo -n lldb`, to read the size a client
asked for. Stock `parsecd` is Developer ID signed and blocks user-level
attach, so the attach has to run as root. One sudoers line covers it:

```
yourname ALL=(root) NOPASSWD: /usr/bin/lldb
```

`install.sh` writes that line for you.

- **Restart Parsec host** respawns parsecd after a crash.
- Turn on **Launch at Login** so the app comes back after reboot. Keep
  Parsec's own login item on. It is the normal way the host starts. The app
  clears a stray duplicate instance when it starts the host.
- A setuid bit on the binary does not work. Parsec exits when it detects
  setugid().
- A system LaunchDaemon (root, no sudo) also fails. It has no WindowServer
  session, and screen capture returns zero displays.

The app does not change the Parsec host app or the Parsec client apps.

Default behavior:

- The rule depends on size. If the client's short side is 1200 px or less,
  the client gets a cap of 1280x720. A phone is the usual example. On-screen
  elements look about twice as large on the phone, so taps are easier.
- If the short side is more than 1200 px, the client gets its requested size,
  as the nearest mode that the host display supports. Desktop and Mac clients
  usually fall in this group.

You can override any device in `config.json` (see Configuration below).

## Requirements

- macOS 14 or later.
- The Parsec host app at `/Applications/Parsec.app`. If the app is missing,
  ParsecResync shows "Parsec not found". It does not crash.

## Install

You need the app and one sudoers line. `install.sh` does both. You do not need
Homebrew: the app bundle includes `displayplacer`.

1. Download `ParsecResync.zip` from the
   [releases page](https://github.com/JEF1056/ParsecResync/releases). Unzip it.
2. Right-click `Install.command`, click **Open**, then click **Open** again.
   The app is not notarized, so the first double-click is blocked. After that,
   a plain double-click works. The script copies the app to `/Applications`,
   clears its Gatekeeper flag, and writes the sudoers line.
3. Turn on **Launch at Login** in the menu.

If Parsec already streams video to you and accepts your input, you are done.
The Parsec-side setup below is already in place for you.

### Only if Parsec is not set up yet

- **Virtual USB driver:** Parsec settings → Host tab → "Parsec Virtual USB".
  Without it, touch, mouse and keyboard from a phone do not work.
- **Permissions for Parsec.app** (System Settings → Privacy & Security):
  Screen Recording and Accessibility. Allow each one.

### Optional: pause Chrome during a session

Chrome video never registers a system media session, so the app pauses it with
AppleScript instead of MediaRemote. That needs Chrome's View → Developer →
"Allow JavaScript from Apple Events" setting, plus a one-time macOS Automation
grant. Without it Chrome keeps playing. Spotify, IINA, QuickTime and VLC still
pause.

### If you would rather not double-click

Add this to `/etc/sudoers.d/parsecresync`:

```
yourname ALL=(root) NOPASSWD: /usr/bin/lldb
```

Then set the file to mode `0440` and own it `root:wheel`. Sudo ignores a
sudoers.d file with looser permissions.

Move `ParsecResync.app` to `/Applications` before the first launch. Launch at
Login needs a stable path. The app is ad-hoc signed and not notarized, so
right-click it, click **Open**, then click **Open** again.

## Configuration

Config file: `~/Library/Application Support/ParsecResync/config.json`
Example file: [`config.example.json`](config.example.json) in this repository.

The app reloads the file automatically when it changes. If the JSON is
invalid, the app uses defaults and shows "Config error" in the menu. It keeps
watching and reloads when the file becomes valid again.

JSON has no comments. The tables below explain every field.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `parsecd_path` | string | No | Path to the parsecd binary. Default: `/Applications/Parsec.app/Contents/MacOS/parsecd`. If the file is missing, the app shows "Parsec not found". |
| `parsec_log_dir` | string | No | Directory that holds `log.txt` and `log.1.txt`, followed first. The app also always follows `/Users/Shared/.parsec` and `~/.parsec`, so this key is rarely needed. Set it to `/var/root/.parsec` if your host runs as root. |
| `display` | string | No | Persistent UUID of the display to control. Empty or absent: every connected display is changed (displays without the target mode are skipped). A UUID pins exactly one display. Get your UUIDs with `displayplacer list`. |
| `devices` | object | No | Per-device rules. See below. |

Device rules:

- Keys are device-name substrings. The app matches them case-insensitively
  against the name in `<Name>#<ID> connected.` log lines. The first matching
  key wins.
- Each value has exactly one of these fields:

| Field | Value | Effect |
| --- | --- | --- |
| `force` | `"<W>x<H>[@hz]"` | Apply this mode regardless of detection. If you omit the refresh rate, the app uses the detected rate, else 60. |
| `cap` | `"<W>x<H>"` | Cap the detected geometry at this size. |
| `keep` | `true` | Never touch the display for this device. |

Example (`config.example.json`):

```json
{
  "parsecd_path": "/Applications/Parsec.app/Contents/MacOS/parsecd",
  "display": "",
  "devices": {
    "Pixel":  { "force": "1280x720@60" },
    "Galaxy": { "cap": "1280x720" },
    "iMac":   { "keep": true }
  }
}
```

Defaults when no rule matches:

- Short side ≤ 1200 px → mobile class → cap 1280x720.
- Otherwise → desktop class → apply the detected size as the nearest mode
  that the host display supports.

## Menu

The menu bar icon shows the current state. Every state has a one-line tooltip.

| State | Meaning |
| --- | --- |
| Idle | Menu shows "Idle. No client connected." Tooltip: "Watching the Parsec log. Nothing to do." |
| Scanning | Menu shows "Scanning for the size <name> asked for." Tooltip: "A client connected. Reading the size it asked for. This can take up to 90 seconds." |
| Applied | Menu reports the detected and applied mode, for example "Switched from <W>x<H> to <W>x<H>@<hz>." Tooltip: "Your displays are set for this session. They go back to normal when the last client leaves." |
| Degraded | Menu shows "Detection is off. Config rules only." Tooltip: "Size detection is not working. Config rules from config.json still apply." |
| Action needed | Menu shows "Needs attention. Open the menu." This covers a config error or a failed restore. Tooltip: "Something needs your attention. Open the menu for details." |

Menu items: **Restart Parsec host**, **Launch at Login**, **Reset state**,
**Quit ParsecResync**.

## Known limits

- One display change at a time. A second client that joins during an active
  session gets no new change until all clients leave.
- Detection runs `sudo -n lldb` against the stock parsecd. If the sudoers
  line is missing, scans fail and config rules apply (degraded mode).
- The detected size is the client's usable surface, not the panel spec. The
  policy maps it to a standard mode. An exact pixel match is not guaranteed.
  Example: a 2:1 phone gets a 16:9 mode with letterboxing.
- If parsecd exits, a session that never applied a mode is dropped after
  about 5 minutes with no activity and no reconnect. A session that already
  applied a mode stays.

Not in v1:

- Notarization / Developer ID signing.
- Auto-recovery when a macOS update resets permissions.
- Per-client display targets (one change at a time).

## What the app touches

- `log.txt` and `log.1.txt` in the Parsec log directory (followed: the
  `parsec_log_dir` config value, `/Users/Shared/.parsec`, `~/.parsec`): read
  only.
- Its own files in `~/Library/Application Support/ParsecResync/`: config,
  state, and a lock file.

It also runs its bundled `displayplacer` binary to change the display mode,
and `sudo -n lldb` for size detection.

## Stock signing survives updates

Parsec updates replace the binary with a fresh Developer ID signature. TCC
grants for `tv.parsec.www` match by designated requirement, so they survive.
You need no Allow click after updates.

## Uninstall

1. Quit the app: menu bar → **Quit ParsecResync**.
2. If you enabled Launch at Login and the entry remains, remove it in
   **System Settings** → **General** → **Login Items**.
3. Delete `/Applications/ParsecResync.app`.
4. Optional: delete `~/Library/Application Support/ParsecResync/`. This
   folder holds your config and state.

## Build from source

You need the macOS command line tools (`swiftc`). You also need
`displayplacer` (`brew install displayplacer`) so `build.sh` can embed it in
the app bundle.

```sh
./test.sh        # headless test suite; no display or Parsec needed
./build.sh       # compile, assemble dist/ParsecResync.app, ad-hoc sign, zip
./build.sh test  # run the tests first, then build
./install.sh     # copy to /Applications and write the sudoers line
```

## More information

- [`docs/PLAN.md`](docs/PLAN.md): design, proven facts, and edge cases.
- [`docs/CONFIG.md`](docs/CONFIG.md): config schema spec.
