# ParsecResync

Per-client display resolution for the Parsec **host** on macOS.

## What the app does

The Parsec host streams one Mac display. Parsec never changes the display
resolution by itself. The stream always matches the current mode of the host
display. If your Mac runs at 2560x1440, every client gets that size — even a
phone.

ParsecResync closes this gap:

1. It watches the Parsec log file for client connections.
2. When a client connects, it reads the size the client wants.
3. It sets every connected display that supports the target mode. Example: a
   720p stream for an Android phone resizes both monitors to 1280x720.
4. When the last client leaves, it restores the original mode.
5. While a session is live, it holds a power assertion so macOS does not idle-sleep
   the display and lock the screen mid-session.
6. When a client enters and when the last client leaves, it pauses whatever media
   is playing (Spotify, IINA, QuickTime, VLC, browser video). Paused media stays
   paused; nothing is started or resumed automatically. Chrome needs a one-time
   setting: View > Developer > "Allow JavaScript from Apple Events".

## Running the Parsec host as root (Android touch fix)

Parsec's host daemon (`parsecd`) cannot open the HID manager as an ordinary user
(`IOHIDManagerOpen` fails with `kIOReturnNotPrivileged`), which kills touch input
from Android clients. ParsecResync therefore supervises the host: it starts
`parsecd` via passwordless sudo and keeps it as its child, so the TCC-responsible
process is ParsecResync itself. Grant ParsecResync the Accessibility prompt once
(shown on first launch); parsecd inherits that grant for HID, and one Screen
Recording "Allow" click covers screen/audio capture.

- Menu: "Restart host as root" respawns it after a re-sign or crash.
- Enable "Launch at Login" so the host comes back after reboot.
- Do not open Parsec.app manually; a second parsecd instance conflicts.
- A setuid bit on the binary does not work: Parsec exits when it detects setugid().
- A system LaunchDaemon (root, no sudo) also fails: no WindowServer session,
  screen capture returns zero displays.

Requires passwordless sudo for `/Applications/Parsec.app/Contents/MacOS/parsecd`.

After every Parsec update (or re-sign), macOS shows one Screen Recording prompt
for Parsec while the host runs as root: click **Allow** once. The system TCC
grant pins the old binary's hash, so a stale grant means no video and a prompt
every 1.5 s until you reset it. The re-sign step resets the pin for you; the
one Allow click then sticks until the next Parsec update.

The app does not change the Parsec host app or the Parsec client apps. It needs
no Screen Recording permission, because it never captures pixels.

Default behavior:

- Phone and tablet clients get a cap of 1280x720. On-screen elements look about
  twice as large on the phone, so taps are easier.
- Desktop and Mac clients get their requested size, as the nearest mode that
  the host display supports.

You can override any device in `config.json` (see Configuration below).

## Requirements

- A recent macOS version.
- The Parsec host app at `/Applications/Parsec.app`. If the app is missing,
  ParsecResync shows "Parsec not found". It does not crash.

## Install

1. Download `ParsecResync.zip` from the
   [releases page](https://github.com/JEF1056/ParsecResync/releases). Unzip it.
2. Move `ParsecResync.app` to `/Applications`. Do this before the first launch:
   Launch at Login needs a stable path.
3. Start the app for the first time:
   - In Finder, right-click (or Control-click) `ParsecResync.app`. Click
     **Open**. Then click **Open** again in the dialog.
   - If macOS blocks the app, open **System Settings** → **Privacy & Security**.
     Scroll down to the **Security** section. Click **Open Anyway** next to the
     message about ParsecResync. Then click **Open Anyway** in the confirmation
     dialog. Enter your password or use Touch ID if asked.
4. On first run, the app checks the `parsecd` binary inside Parsec. The original
   binary blocks size detection, so the app re-signs it once. One admin password
   dialog appears. One dialog covers all the steps: backup, sign, move.
   - If you click **Cancel**, the app runs in degraded mode. Config rules still
     work. The menu shows "Re-sign needed". Click the re-sign item in the menu
     to try again. The app never retries by itself.
5. Optional: turn on **Launch at Login** in the menu.

You are done. The app sits in the menu bar.

## Re-sign after every Parsec update

A Parsec update replaces the `parsecd` binary. The new binary is not re-signed.
Size detection stops until you re-sign again.

- The app checks the signature before every scan, not only at launch.
- When a re-sign is needed, the menu shows "Action needed".
- Click the re-sign item in the menu. One admin password dialog appears. Done.
- If a session is active, the re-sign waits for the last disconnect. The menu
  shows "Update pending — will re-sign after session".

## Configuration

Config file: `~/Library/Application Support/ParsecResync/config.json`
Example file: [`config.example.json`](config.example.json) in this repository.

The app reloads the file automatically when it changes. If the JSON is invalid,
the app uses defaults and shows "Config error" in the menu. It keeps watching
and reloads when the file becomes valid again.

JSON has no comments. The tables below explain every field.

| Field | Type | Required | Description |
| --- | --- | --- | --- |
| `parsecd_path` | string | No | Path to the parsecd binary. Default: `/Applications/Parsec.app/Contents/MacOS/parsecd`. If the file is missing, the app shows "Parsec not found". |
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
- Otherwise → desktop class → apply the detected size as the nearest mode that
  the host display supports.

## Menu

The menu bar icon shows the current state. Every state has a one-line tooltip.

| State | Meaning |
| --- | --- |
| Idle | No sessions. |
| Scanning | Session detected; waiting for the client config value. |
| Applied | Shows detected size → applied mode. |
| Degraded | Config rules only (no re-sign, or scans keep failing). |
| Action needed | Re-sign pending, config error, or restore failed. |

Menu items: **Reload config**, **Re-sign parsecd** (marked "(needed)" when a
re-sign is pending), **Launch at Login**, **Reset state**, **Quit ParsecResync**.

## Known limits

- One display change at a time. A second client that joins during an active
  session gets no new change until all clients leave.
- Detection needs the re-signed parsecd binary. If you restore the original
  binary, detection stops and config rules apply.
- Every Parsec update replaces the binary. You must click one re-sign action in
  the app menu.
- The detected size is the client's usable surface, not the panel spec. The
  policy maps it to a standard mode. An exact pixel match is not guaranteed.
  Example: a 2:1 phone gets a 16:9 mode with letterboxing.
- If parsecd exits and no client reconnects within about 5 minutes, the app
  drops the session.

Not in v1:

- Notarization / Developer ID signing.
- Auto-recovery when a macOS update resets permissions.
- Per-client display targets (one change at a time).

## What the app touches

- `/Users/Shared/.parsec/log.txt` and `log.1.txt` — read only.
- Its own files in `~/Library/Application Support/ParsecResync/`: config,
  state, a lock file, and the parsecd backup.
- `/Applications/Parsec.app/Contents/MacOS/parsecd` — only on re-sign (first
  run and after Parsec updates).

It also runs its bundled `displayplacer` binary to change the display mode.

## Keeping parsecd re-signed is harmless

Parsec works normally under the ad-hoc signature. The Screen Recording
permission for `tv.parsec.www` survives re-signing (verified on macOS). You
never need to revert to the original binary.

## Uninstall

1. Quit the app: menu bar → **Quit ParsecResync**.
2. If you enabled Launch at Login and the entry remains, remove it in
   **System Settings** → **General** → **Login Items**.
3. Delete `/Applications/ParsecResync.app`.
4. Optional — restore the original parsecd binary. Before the first re-sign, the
   app copies the original to
   `~/Library/Application Support/ParsecResync/parsecd.original`. The menu
   prints this path. To restore it, run:

   ```sh
   sudo cp ~/Library/Application\ Support/ParsecResync/parsecd.original /Applications/Parsec.app/Contents/MacOS/parsecd
   ```

   Then restart Parsec with `open -a Parsec`. After you restore the original,
   size detection stops. Config rules still apply. If you reinstall
   ParsecResync later, re-sign from its menu to restore detection.
5. Optional — delete `~/Library/Application Support/ParsecResync/`. This folder
   holds config, state, and the parsecd backup. Do this after step 4 if you
   restored the original.

## Build from source

Requires the macOS command line tools (`swiftc`) and `displayplacer`
(`brew install displayplacer`) for the embedded binary.

```sh
./test.sh        # headless test suite; no display or Parsec needed
./build.sh       # compile, assemble dist/ParsecResync.app, ad-hoc sign, zip
./build.sh test  # run the tests first, then build
```

## More information

- [`docs/PLAN.md`](docs/PLAN.md) — implementation plan and design facts.
- [`docs/CONFIG.md`](docs/CONFIG.md) — config schema spec.