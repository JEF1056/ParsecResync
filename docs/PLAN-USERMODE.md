# Plan: User-mode ParsecResync v2 — practical install

Date: 2026-12-15. Status: design decided, code not yet changed.

## Why the current design is impractical

Root parsecd + ad-hoc re-sign + TCC.db surgery + Full Disk Access + passwordless sudo ALL.
Every rebuild changes ParsecResync's cdhash; every Parsec update changes parsecd's.
Ad-hoc grants are cdhash-pinned, so every change invalidates them. That is the churn
machine the user kept hitting.

## Verified facts (evidence)

1. tccd attributes parsecd's TCC requests to the responsible process. sudo-spawn ->
   subject io.github.jef1056.parsecresync (jfan db, no valid row -> silent deny + prompt storm).
   launchd/open spawn -> subject tv.parsec.www.
2. ScreenCapture was checked against root's db; repinning fixed video. User-mode parsecd
   (15:33 A/B test) starts clean and logs to /Users/Shared/.parsec/log.txt.
3. mty_hid_create 0xE00002E2 = kIOReturnNoDevice, benign Windows-gamepad subsystem noise.
   Fails on every start since Dec 14, zero successes. Not the input killer.
   (NotPrivileged is 0xE00002C1 — README's root justification was a misread.)
4. Connect log line carries device name only, no resolution -> lldb memory scan stays
   for cap mode. Root lldb task_for_pid needs no get-task-allow -> sudo -n lldb replaces
   the re-sign.
5. Developer ID grants match by designated requirement (Team ID + identifier), survive
   Parsec updates. Ad-hoc grants die on every rebuild.

## v2 design: zero re-sign, zero TCC surgery, one sudoers line

- Parsec.app as login item -> user parsecd (Developer ID, identifier tv.parsec.www).
- ParsecResync as plain user app (login item too):
  - Watchdog: exactly one user-owned parsecd. Kill root strays + duplicates. Spawn via
    direct exec of /Applications/Parsec.app/Contents/MacOS/parsecd (proven to work).
  - lldb scans: `sudo -n lldb ...` against the user parsecd.
  - Log dir: /Users/Shared/.parsec (config parsec_log_dir default changes).
  - Resolution rules unchanged (config devices force/cap/keep).
- Re-sign pipeline: deleted. `sudo -n lldb` attaches to the stock Developer ID
  binary, so an ad-hoc signature buys nothing. Parsec presence is a plain
  file-exists check.

## Install checklist (the practicality fix)

1. Copy ParsecResync.app to /Applications (one admin prompt via installer script).
2. One sudoers line: `jfan ALL=(root) NOPASSWD: /usr/bin/lldb` (scoped, not ALL).
3. Login items: Parsec.app + ParsecResync (SMAppService, no prompts).
4. Three permission clicks, all stable across updates:
   a. Screen Recording: Parsec.app -> Allow.
   b. Accessibility: Parsec.app -> Add + enable (parsecd injection needs it; parsecd's
      own check is preflight-only and never prompts, so this must be manual or seeded).
   c. Automation: ParsecResync -> Chrome (Allow JavaScript from Apple Events in Chrome
      settings too) + Spotify.
5. Done. No re-sign after Parsec updates (Developer ID grants survive).

## App code changes required

1. SystemEnv.spawnRootHost -> spawnUserHost (no sudo; direct exec parsecd).
2. selectParsecPID: accept uid 501 (user) instead of uid 0 only.
3. Scanner/lldb: prefix with `sudo -n`.
4. AppMain watchdog: pkill root strays + duplicate user parsecds; spawn user host.
5. Config default parsec_log_dir -> /Users/Shared/.parsec.
6. Menu: drop re-sign UI from primary flow (keep hidden fallback).
7. Tests: update pid/uid fixtures for user-mode.

## Immediate state fix (input dead right now, user-mode)

parsecd 37076 runs as user. Input dead, no prompts = Accessibility row for tv.parsec.www
missing/stale in jfan's db (preflight denies silently). Fix: System Settings > Privacy &
Security > Accessibility > + > /Applications/Parsec.app > enable. Then reconnect client.
If capture is also dead: same place, Screen Recording, add Parsec.app.

## Open tests

- [ ] After Accessibility grant: does mouse/keyboard injection work? (client connect test)
- [ ] Does video stream in user mode (Screen Recording row state unknown)?
- [ ] sudo -n lldb attach to Developer ID parsecd: confirm memory scan works.
- [ ] Resolution rule apply: displayplacer as user, expect it to work (no root needed).

## Current live state (15:40)

- User parsecd 37076 running (Parsec.app, Developer ID). ParsecResync stopped. Root parsecd stopped.

## Addendum (15:50): the mouse fix

### Diagnosis
- mty_hid_create fails at init with kIOReturnNoDevice (0xE00002E2): parsecd's HID
  match dict targets the Parsec Virtual USB Adapter, which is not installed
  (metrics: vusb_installed=false; no adapter in /Applications/Parsec.app).
- Injection rides this manager (binary strings: mty_hid_device_write, vusb_used).
  No adapter -> no mouse, no keyboard, no touch. TCC is not involved (tccd never
  queried for Accessibility/ListenEvent during injection).
- Input WebSocket is healthy (control plane recovers; input rides UDP, video works).
- host_virtual_usb_tracing=true produced zero trace lines — knob inert without adapter.

### Fix options (pick one, test)
1. **Install the virtual USB adapter** (Parsec host settings / client prompts on
   Android touch). Adapter present -> mty_hid opens -> input works. One-time.
2. **client_hid_compatibility knob** in client config — switches client to synthetic
   event mode that may bypass mty_hid. Values unknown; test on client side.
3. **host_virtual_usb_passthrough=true** — only useful with an adapter.

### Updated install checklist (v2 final)
1. Copy ParsecResync.app to /Applications (one admin prompt).
2. sudoers line: `jfan ALL=(root) NOPASSWD: /usr/bin/lldb`.
3. Login items: Parsec.app + ParsecResync.
4. Permissions: Screen Recording (Parsec.app), Accessibility (Parsec.app),
   Automation (ParsecResync -> Chrome + Spotify).
5. Install Parsec Virtual USB Adapter (one-time, fixes mouse/keyboard/touch).
6. Done. No re-sign, no TCC surgery, no FDA.

### Remaining open test
- Install adapter (or flip client_hid_compatibility), reconnect, verify mouse.
