# ParsecResync config schema (v1)

File: `~/Library/Application Support/ParsecResync/config.json`
Hot-reloaded on file change. Malformed JSON → defaults + menu warning.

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

Fields:

- `parsecd_path` (string, optional): location of parsecd. Default as shown.
  If the file is missing → app shows "Parsec not found", no crash.
- `parsec_log_dir` (string, optional): directory ParsecResync follows first
  for `log.txt` / `log.1.txt`. It also always follows `/Users/Shared/.parsec`
  and `~/.parsec`, so you rarely need this key. Parsec logs under the home of
  the account that runs it. A host started as root writes to
  `/var/root/.parsec`; set this key to match.
- `display` (string, optional): persistent display UUID to control.
  Empty or absent → every connected display is changed (each display that
  lacks the target mode is skipped with a warning). A UUID pins exactly one
  display. Get your UUIDs with `displayplacer list`.
- `devices` (object, optional): keys are device-name substrings matched
  case-insensitively against the name in `<Name>#<ID> connected.` lines.
  First matching key wins. Each value has exactly one of:
  - `"force": "<W>x<H>[@hz]"` — apply this mode regardless of detection.
    Default hz when omitted: the detected refreshRate, else 60.
  - `"cap": "<W>x<H>"` — cap detected geometry at this size (mobile-class
    default behavior; see PLAN section 5).
  - `"keep": true` — never touch the display for this device.

Defaults when no rule matches: plan section 5 classification
(short side ≤ 1200 px → cap 1280x720; otherwise detected size, nearest
supported mode).