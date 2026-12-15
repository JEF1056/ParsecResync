# ParsecResync — Implementation Plan

Status: design approved. Ready to build. Updated 2026-12-14.
Spike history and raw findings: `parsec-mac-resolution.history.md`.
This plan uses Simplified Technical English (ASD-STE100).

## 1. Goal

The Parsec host streams the pixels of one Mac display. Parsec never changes
the display resolution by itself. This app fixes that gap.

For every connecting client, the app must:

1. Detect the screen size the client wants.
2. Set the captured display to a matching mode. Example: a 720p stream for
   an Android phone.
3. Restore the original mode when the last client leaves.

The app must not change the Parsec host app or the Parsec client apps.
The final product is one small macOS menu bar app. Anyone can download and
run it.

## 2. Facts we proved (do not re-test)

### Host behavior

- Stream size = pixel size of the captured display. Proven: host log lines
  `encode_x`/`encode_y` always equal the current display mode. Capture uses
  `screen_capture_kit`.
- The Parsec host writes its log to `/Users/Shared/.parsec/log.txt`.
  It shows session events. Key line patterns are in section 8.
- The log rotates to `log.1.txt`. Parsecd restarts often. The app must follow
  the file by name and handle restarts (section 4).
- The host ignores the client's size request. It encodes at its own current
  mode. Proof: the client reported 2156x1080; the host encoded 3840x2160.
  A third-party app must apply the change. This is why ParsecResync exists.
- `displayplacer` can switch modes on a physical display. Commands are proven
  (section 8). Mode changes need no special permission.

### The client message we detect

- About 5 seconds after connect, the client sends a config message
  (opcode 11). It carries JSON (a plain-text data format). The JSON has keys
  `resolutionX`, `resolutionY`, `refreshRate`, `_max_w`, `_max_h`.
- The network data is encrypted (AES-GCM). Packet capture cannot see the
  size. The app must read parsecd memory instead.
- Parsecd keeps this JSON in its heap (dynamic memory) during a session.
- Test device: Pixel 10, panel 1080x2424. It reports `resolutionX=2156`,
  `resolutionY=1080`, `refreshRate=60`, `_max_w=0`, `_max_h=0`.
  The reported size is the usable video surface: the panel minus system bars.
- The value is stable. It reproduced byte-identical on two different parsecd
  processes (2026-12-14). It is not stale memory.
- Timing matters: the JSON appears in memory LATE — 20 to 60 seconds after
  connect. Scans at +4/+10/+16 s found nothing; a scan ~60 s later found it.
  The app must retry scans for up to ~90 seconds (section 6).

- The Parsec client app HAS a stream-resolution picker UI. It only appears
  when connecting to a Windows host (user confirmation, 2026-12-14). On
  macOS hosts the client always sends screen-derived values. Memory
  detection is the only source on this platform. Thread closed.

### Memory scan facts

- lldb (the LLVM debugger) can attach without sudo. Condition: parsecd has
  the `get-task-allow` entitlement. The original Parsec binary does not have
  it. The app must re-sign parsecd first (section 7).
- Search cost, measured on this Mac:
  - High address range only (`0x70000000000`–`0x7fffffffffff`): ~2 s.
  - Full range (`0x100000000`–`0x7fffffffffff`): ~75–82 s.
- Runtime copies of the JSON can be in the high range OR the low range.
  Static key tables live below `0x70000000000`. Filter hits by content, not
  by address (section 6).
- A mid-session scan does not drop the session. A 74-second freeze did not
  disconnect the client.
- After every lldb batch, send `kill -CONT <pid>`. Detach leaves the process
  in a stopped state.

### Parsecd lifecycle

- Parsecd runs headless under launchd (parent PID = 1). There is no GUI
  process while hosting (`app_silent=true`).
- `open -a Parsec` starts it reliably. This is the only reliable launch path
  we found.
- Parsecd can restart without warning, even mid-session. Observed twice.
  No crash report. No `disconnected.` line. Launchd respawns it. The app must
  treat `===== Parsec: Started =====` as a session reset (section 4).
- Parsecd can exit minutes after the last disconnect. Scan during or right
  after the session, not later.

### Permissions

- ParsecResync itself needs no screen-recording permission. It never captures
  pixels. It only reads a log file and runs commands.
- The Screen Recording grant for `tv.parsec.www` survives re-signing of
  parsecd (verified). Sessions stream under both the original and the ad-hoc
  signature.

### Dead ends (do not retry)

- Packet capture (tcpdump): wire is encrypted. Blind.
- `metrics_host.json`: host display stats only. No client size.
- `metrics_client.json`: written by Mac clients only. Android sessions do
  not rewrite it.
- Raising `app_log_level` to 2: the log still shows no client resolution.
- DYLD injection via a LaunchAgent: instances with the hook often started
  silent (no log lines, no sockets). Cause unknown. Abandoned.
- Hooking internal parsecd functions: the binary is stripped. No symbols.

## 3. App design

The app has seven parts:

1. **Log watcher.** Follows `/Users/Shared/.parsec/log.txt` and `log.1.txt`
   with FSEvents (the macOS file-change system). Parses session lines.
   Emits events: connect, disconnect, restart.
2. **Session state machine.** Tracks active sessions. Runs the policy layer.
   Triggers actions. Saves state to
   `~/Library/Application Support/ParsecResync/state.json`. This lets the
   app recover after its own crash.
3. **Memory scanner.** Runs lldb against parsecd. Finds the config JSON.
   Extracts `resolutionX`, `resolutionY`, `refreshRate` (section 6).
4. **Policy layer.** Maps detected geometry to a display mode (section 5).
   Applies rules from `config.json`.
5. **Action engine.** Runs the embedded `displayplacer` binary. Sets modes.
   Restores modes.
6. **Re-sign helper.** Checks the parsecd signature. Re-signs it after a
   Parsec update (section 7).
7. **Menu bar UI.** Shows status, active sessions, detected size vs applied
   size. Menu items: Reload config, Launch at Login, Reset state, Quit.

No dylib injection. No LaunchAgent. No sudo.

## 4. Behavior spec

### Normal flow

1. The watcher sees `<Name>#<ID> connected.` The app records the session.
   It starts the scan schedule (section 6).
2. A scan returns a valid JSON. The policy layer computes the target mode.
3. The app reads the captured display id from the log line
   `find_stream_display[513] = N`. It maps N to a persistent display UUID
   with `displayplacer list`. Fallback order: conf override `display=<uuid>`,
   then the main display.
4. The app saves the current mode as the restore command.
5. The app applies the target mode with displayplacer.
6. The menu shows: session, detected size, applied mode.
7. The watcher sees `<Name>#<ID> disconnected.` If this is the last active
   session, the app restores the saved mode and clears state.

### Restarts and failures

- `===== Parsec: Started =====` while a session is recorded:
  treat it as an orphan reset. Re-resolve the parsecd PID. Resume the scan
  schedule for that session. If no new activity for 5 minutes, drop the
  session. (`shortcut:` heuristic timeout; upgrade to a liveness check if
  users report stuck states.)
- Scan fails (parsecd gone, lldb error, no JSON): apply conf rules for the
  device name. Show a warning in the menu. `shortcut:` conf-only fallback;
  upgrade to re-sign + rescan prompts if failures become frequent.
- Parsecd exits after the last disconnect: normal. State is already cleared.

### Concurrent sessions

- The first applied change wins. A second client that joins during an active
  session gets no new change until all clients leave. Documented limit.

For install-time behavior and failure edge cases, see section 14.

## 5. Policy layer

Inputs: detected width/height and refresh rate (or none), device name,
`config.json`.

Steps, in order:

1. **Conf override.** Per-device rules can set: a size cap, a forced size,
   or `keep` (do not touch the display). Conf wins over detection.
2. **Normalize orientation.** If height > width, swap the two values.
   Streams are landscape.
3. **Classify the device.**
   - No conf rule and the short side of the normalized geometry ≤ 1200 px →
     mobile class → cap 1280x720. (`shortcut:` geometry heuristic; upgrade to
     explicit per-device classes if misclassification is reported.)
   - Otherwise → desktop class → no artificial cap. Apply the detected size,
     limited only by the modes the host display supports.
4. **Pick a mode.** Run `displayplacer list`. From the supported landscape
   modes, pick the one with the closest aspect ratio at size ≤ cap. Prefer
   the detected aspect ratio. Break ties toward the smaller size.
5. **No match?** Keep the current mode. Warn in the menu.

Worked examples:

- Pixel 10 reports 2156x1080 → short side 1080 → mobile class → apply
  1280x720@60.
- Mac client reports 3024x1964 → desktop class → nearest supported mode,
  e.g. 2560x1440. The client's specified size is honored as closely as the
  host display allows.

### Touch-friendliness (the real goal behind mobile sessions)

The user streams from a phone to tap Mac UI with fingers. macOS 27
("Golden Gate") has touch accommodations: traffic-light buttons enlarge on
touch, menu items expand, checkboxes accept text taps. These fire ONLY on
real digitizer touch events (MacBook Pro touchscreen, touch external
displays, Sidecar).

parsecd injects phone taps as mouse-style clicks — evidence: no touch
strings in the binary, links only CoreGraphics/Carbon/AppKit, no IOHID
touch APIs. So macOS never enters touch mode during Parsec sessions;
targets stay mouse-sized. Confirmed by user complaint (hard-to-tap
buttons) and the 2026-12-14 binary check.

Levers, in order of impact:

1. **Lower resolution for mobile sessions** (already in this plan): 1280x720
   makes every UI element ~2x larger on the phone screen than native
   1440p. Bigger targets = easier taps. This is the primary fix.
2. **Prefer scaled mode variants** where available: same size, sharper text
   (`displayplacer list` shows scaled vs non-scaled modes; pick the one with
   better readability). No extra code — just selection preference in step 4.
3. **Client-side check (zero code):** look for input/touch settings in the
   Parsec Android app (touch mode vs trackpad mode). If a touch mode exists,
   enable it and re-test.
4. **Optional conf knob (v1.x, not v1):** enlarge Dock size during mobile
   sessions, restore after. Same apply/restore pattern as resolution.

Deferred spike (only if levers 1–3 are not enough): test whether synthetic
touch-event injection from ParsecResync can trigger macOS touch
accommodations, and observe in a live session whether tapped traffic lights
ever enlarge. (`shortcut:` no persistent touch mode exists as far as we
know; upgrade path is an IOHID touch-event injector if the OS proves to
have one.)

## 6. Scan schedule

Run this after a connect event, and after a restart-resume:

1. At t+10 s, +25 s, +45 s, +75 s: run a high-range scan (~2 s each).
   Search string: `resolutionX":` (with quote and colon). This matches only
   runtime JSON, not static key tables. Range: `0x70000000000` to
   `0x7fffffffffff`.
2. For each hit: read memory from address−128 to address+384. Extract the
   full `{...}` object that contains `resolutionX`. Parse `resolutionX`,
   `resolutionY`, `refreshRate`.
3. First valid parse wins. Stop scanning. Go to policy (section 5).
4. If no hits by t+90 s: run one full-range scan (~80 s). Range:
   `0x100000000` to `0x7fffffffffff`. Same parsing and filtering.
5. If still nothing: conf fallback + menu warning (section 4).
6. Stop conditions: valid parse; last disconnect; 5 minutes with no session
   activity.

lldb command template (no shell needed; pass args directly):

```
lldb -b -p <pid>
  -o 'memory find -s "resolutionX\":"' -c 40 <start> <end>
  -o detach -o quit
```

Then send `kill -CONT <pid>`.

## 7. Re-signing parsecd

Why: lldb attach needs `get-task-allow`. The original binary lacks it.

User decision (2026-12-14): parsecd stays re-signed permanently. Never
revert to the original binary. The app performs the re-sign during its
guided first-run setup — no manual steps from the user. Robustness against
Parsec updates: the signature check runs before every scan schedule; a
needed re-sign is deferred to the last disconnect (section 14, item 9).

When: first app run, and after every Parsec update. Detect the need with
`codesign -dvv`: re-signed = `flags=0x2(adhoc)` + `TeamIdentifier=not set`;
original = Developer ID + `flags=0x10000(runtime)`.

Recipe (proven; follow exactly):

1. If no backup exists, copy the original binary to
   `~/Library/Application Support/ParsecResync/parsecd.original`. Never back
   up an ad-hoc binary.
2. Make a FRESH copy: `cp parsecd.original <tmpfile>`. Repeated `codesign -f`
   on the same file corrupts it (the process gets SIGKILL at exec).
3. Sign the fresh copy ONCE:
   `codesign -f -s - --identifier tv.parsec.www --entitlements ent3.plist <tmpfile>`
   `ent3.plist` holds exactly three keys, all true:
   `com.apple.security.get-task-allow`,
   `com.apple.security.cs.allow-dyld-environment-variables`,
   `com.apple.security.cs.disable-library-validation`.
   Do NOT add team-prefixed keys (`application-identifier`,
   `com.apple.developer.*`). They are kill-prone.
4. Move the signed file over `/Applications/Parsec.app/Contents/MacOS/parsecd`.
   Keep owner `root:wheel` and mode 755. Use sudo if needed.
5. Verify: `codesign -dvv` shows `flags=0x2(adhoc)`.
6. Restart Parsec with `open -a Parsec`. Verify registration: log line
   `BG: me_rate set to ... after successful /me`.

If parsecd fails to start (SIGKILL / OS_REASON_EXEC): restore the backup,
then redo from step 2 with another fresh copy.

Permission note: after re-signing, Screen Recording for `tv.parsec.www`
keeps working (verified). No user action needed.

## 8. Proven commands (reference)

Display (persistent UUID from the dev machine; get yours via
`displayplacer list`):

- List modes: `displayplacer list`
- Set mode: `displayplacer "id:B2D24922-BAFF-448C-A431-E39A2C833D02 res:1280x720 hz:60 color_depth:8"`
- Restore: `displayplacer "id:<uuid> res:2560x1440 hz:100 scaling:on"`

Memory scan and dump: see section 6. After each batch: `kill -CONT <pid>`.

Signature check: `codesign -dvv /Applications/Parsec.app/Contents/MacOS/parsecd`

Log patterns (from `/Users/Shared/.parsec/log.txt`):

- `[I <ts>] <Name>#<ID> connected.`
- `[I <ts>] <Name>#<ID> disconnected.`
- `[F <ts>] ===== Parsec: Started =====`
- `find_stream_display[513] = N` (N identifies the captured display)
- `BG: me_rate set to <s> seconds after successful /me` (host registered)

Note: `Socket is not connected` lines appear in healthy logs too. They are
not an error signal by themselves.

## 9. Build and packaging

- Language: Swift. Compile with `swiftc`. No Xcode project needed.
- UI: SwiftUI `MenuBarExtra` if it builds cleanly with plain `swiftc`;
  otherwise AppKit `NSStatusItem`. Icon: SF Symbols. No asset files.
- Bundle: `ParsecResync.app`. `CFBundleIdentifier = io.github.jef1056.parsecresync`.
  `LSUIElement = true`. Minimal `Info.plist`.
- Embed the `displayplacer` binary (MIT license) in `Contents/Resources/`.
  Target Macs need no Homebrew.
- `build.sh`: compile → assemble bundle → copy displayplacer → ad-hoc sign
  (`codesign -s -`) → zip to `dist/ParsecResync.zip`.
- Config file: `~/Library/Application Support/ParsecResync/config.json`.
  Ship an example in the README. Hot-reload on file change.
- Launch at Login: `SMAppService.mainApp.register()` when the user enables
  the menu toggle.
- README must cover: install (right-click → Open on first launch), config
  reference, the re-sign step after Parsec updates, and known limits.

## 10. Test plan

1. Parser tests: feed fixture strings — the real captured JSON, zero-template
   entries (`resolutionX":0`), static-table fragments — assert correct
   extraction and correct rejection.
2. State machine tests: fake log event sequences with a fake displayplacer
   that records calls. Sequences: normal connect/disconnect; restart marker
   mid-session; two concurrent sessions; unknown device (conf fallback).
   Assert: apply once, restore on last disconnect, keep-rule honored, cap
   honored.
3. Live test on the dev Mac: connect the Pixel 10. Assert: detection returns
   2156x1080; applied mode is 1280x720; `screencapture` shows target pixels;
   after disconnect, restore to 2560x1440@100.
4. Restart resilience: kill parsecd mid-session. Assert: app recovers state,
   no double-apply, session clears after the timeout.
5. Clean-account check: first launch shows no unexpected permission prompts.

## 11. Known limits (state in README)

- One display change at a time. No mid-session re-switch for a second client.
- Detection needs the re-signed parsecd binary. If the user restores the
  original binary, detection stops and conf rules apply.
- Every Parsec update replaces the binary. The user must click one re-sign
  action in the app menu.
- The detected size is the client's usable surface, not the panel spec. The
  policy maps it to a standard mode. An exact pixel match is not guaranteed
  (a 2:1 phone gets a 16:9 mode with letterboxing).
- If parsecd exits and no client reconnects within ~5 minutes, the app drops
  the session.

## 12. Decisions (answered by user, 2026-12-14)

1. Name and bundle id: **ParsecResync** / `io.github.jef1056.parsecresync`.
2. Distribution: ad-hoc signed zip on GitHub releases. Users right-click →
   Open. Notarization deferred.
3. Re-signing: parsecd stays re-signed permanently; never revert to the
   original binary. The app does it during first-run setup (one admin
   dialog). Update-proof via per-session signature checks + deferred re-sign.
4. Caps: mobile-class devices → 1280x720. Desktop/Mac clients → their
   specified resolution, nearest supported mode. Classification by geometry
   heuristic (section 5); conf overrides per device.
5. Admin rights: one password dialog at first run. Decline = degraded mode;
   retry only by menu click.
6. Host screen: not watched during sessions. Physical mode switch approved.
   HARD REQUIREMENT: always restore pre-connection display settings after
   the last client disconnects.
7. Notifications: menu bar only. No system notifications in v1.
8. Client resolution picker: exists but only shows for Windows hosts.
   Closed — memory detection is the only source on macOS.
9. Target Macs: this mini only during development. Packaging stays generic.

## 13. Current machine state (dev rig, 2026-12-14 evening)

- `/Applications/Parsec.app/Contents/MacOS/parsecd` = ORIGINAL Developer ID
  binary (restored 19:50). DECISION: leave it as-is for now. ParsecResync
  performs the re-sign during its first-run setup; no manual re-sign steps
  from here on. lldb attach fails until then — expected state.
- Original backup: `/Users/Shared/.parsec/parsecd.loader.bak-20261214`.
- Re-signed copy staged at `/tmp/pc.ent3` + entitlements at `/tmp/ent3.plist`.
  `/tmp` clears on reboot → copy both into Application Support before building.
- `app_log_level = 2` sits in `/Users/Shared/.parsec/config.json`. Harmless;
  can stay or be removed.
- LaunchAgent `tv.parsec.host.injected` is booted out but the plist remains at
  `~/Library/LaunchAgents/`. Delete it during cleanup.
- Zsh prototype: `~/Documents/GitHub/parsec-mac-resolution/`. Port its log
  patterns, then delete.

## 14. Install experience and edge cases

### Install flow (what the user does)

1. Download the zip. Unzip it. Move `ParsecResync.app` to `/Applications`.
   (Moving to /Applications first gives a stable path; Launch-at-Login needs
   it.)
2. First launch: right-click → Open. On newer macOS versions, also open
   System Settings → Privacy & Security → "Open Anyway". The README shows
   both steps with screenshots or exact button names.
3. The app checks the parsecd signature. If original, it asks for the admin
   password ONCE. One dialog covers copy + sign + move (one privileged shell
   call, not many).
4. Done. "Launch at Login" is an optional menu toggle.

Rules:

- If the user declines the password: degraded mode. Conf rules still work.
  The menu shows "Re-sign needed". Retry only on a menu click — never in an
  automatic loop.
- Never show more than one password dialog during first run.

### Edge cases the app must handle (v1)

1. **Orphaned applied state.** The app crashed mid-session, or the Mac
   rebooted while a 720p mode was applied. On launch: if state.json says
   "applied" and the current mode ≠ the saved normal mode → restore once,
   clear state, note it in the menu. This prevents a stuck-at-720p desktop.
2. **lldb hang.** Put a timeout on every lldb call (30 s high-range, 150 s
   full-range). On timeout or error: send `kill -CONT <pid>`, mark the scan
   failed, continue the schedule or fall back to conf. Without this, a hung
   debugger leaves parsecd stopped and the stream frozen forever.
3. **Fast connect/disconnect race.** The client connects and leaves before
   the first scan finishes. Re-check that the session is still active
   immediately before applying a mode. If it is gone → skip the apply.
4. **Manual display change mid-session.** The user changes resolution in
   System Settings during a session. On disconnect: restore ONLY if the
   current mode equals the applied mode. Otherwise keep the user's choice and
   clear state.
5. **Two app instances.** Write a lock file with the PID into the Application
   Support directory. A second instance checks the lock, sees a live PID, and
   quits at once. This prevents double-apply and double-restore.
6. **App starts while a session is already active.** The `connected.` line
   scrolled past before the app started. On launch: read the last 200 log
   lines. A `connected.` without a matching `disconnected.` → resume that
   session (run the scan schedule).
7. **Parsec not installed, or parsecd moved.** Show idle state "Parsec not
   found". Support conf key `parsecd_path`. No crash, no prompts.
8. **Malformed config.json.** Use defaults. Menu warning "Config error".
   Keep watching; reload when the file becomes valid again.
9. **Parsec updates mid-day.** The signature check runs before EVERY scan
   schedule, not only at launch. If a re-sign is needed while a session is
   active: defer it to the last disconnect. Menu shows "Update pending —
   will re-sign after session".
10. **displayplacer failure.** Retry once after 2 s. Then show a menu warning
    and keep state so "Reset state" can clean up.

### Menu states (the visible face of all of the above)

- **Idle** — no sessions.
- **Scanning** — session detected; waiting for the client config value.
- **Applied** — shows detected size → applied mode.
- **Degraded** — conf rules only (no re-sign, or scans keep failing).
- **Action needed** — re-sign pending, config error, or restore failed.

Every state gets a one-line tooltip explanation. The user must always know
why the icon looks the way it does.

### README content (documented, not built)

- Uninstall: quit the app. Optional: restore the original parsecd from the
  backup path printed in the menu.
- Keeping parsecd re-signed is harmless; Parsec works normally under it.
- What the app touches: the Parsec log file (read), its own config and state
  files, and `/Applications/Parsec.app/Contents/MacOS/parsecd` (only on
  re-sign).

### Skipped for v1 (documented limits)

- Notarization / Developer ID signing.
- Auto-recovery when a macOS update resets permissions.
- Per-client display targets (one change at a time, section 4).