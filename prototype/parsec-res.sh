#!/bin/zsh
# parsec-res: set macOS host display resolution per Parsec client.
#
# Parsec on macOS never changes the host display (Windows-only feature).
# This daemon tails the Parsec host log, and when a configured device
# connects it switches the display Parsec captures to that device's
# resolution; when the last session ends it restores the original mode.
#
# Usage:
#   parsec-res.sh            run as daemon (LaunchAgent)
#   parsec-res.sh selftest   fixture check, no display changes
#
# Config: ~/.config/parsec-res.conf, one rule per line:
#   <device-name-substring>=<WxH>[@hz]     e.g.  Pixel=1280x720@60
#   <device-name-substring>=keep           force no change for this device
# First matching rule wins. Names come from log lines like:
#   [I ...] JEF1056#6600252 connected.
# shortcut: rules key on device name, not the client's real resolution;
# upgrade path = parse negotiated size from the Parsec protocol or metrics.

set -u
LOG=${PARSEC_RES_LOG:-/Users/Shared/.parsec/log.txt}
CONF=${PARSEC_RES_CONF:-$HOME/.config/parsec-res.conf}
STATE_DIR=${PARSEC_RES_STATE_DIR:-/tmp/parsec-res}
ACTIVE="$STATE_DIR/active"      # one line per live session: device name
SAVEFILE="$STATE_DIR/restore"   # displayplacer restore commands, one per line
DP=$(command -v displayplacer || echo /opt/homebrew/bin/displayplacer)
DRY=${PARSEC_RES_DRYRUN:-0}

mkdir -p "$STATE_DIR"

log() { print -r -- "[$(date '+%F %T')] $*" >> "$STATE_DIR/daemon.log"; }

run() { if (( DRY )); then print -r -- "DRY: $*" >> "$STATE_DIR/dryrun.out"; else "$@"; fi; }

# Parsec captures one display; its contextual id is logged at session start
# ("find_stream_display[513] = 2"). Map that to a persistent screen id.
# Falls back to the main display. Override with PARSEC_RES_FORCE_DISPLAY.
captured_persistent_id() {
  if [[ -n ${PARSEC_RES_FORCE_DISPLAY:-} ]]; then
    print -r -- "$PARSEC_RES_FORCE_DISPLAY"
    return
  fi
  local ctx
  ctx=$(tail -80 "$LOG" 2>/dev/null | grep 'find_stream_display' | tail -1 | sed 's/.*= *//')
  [[ -z $ctx ]] && ctx=-1
  "$DP" list 2>/dev/null | awk -v ctx="$ctx" '
    /^Persistent screen id:/ { pid = $NF; ismain = 0 }
    /main display/           { ismain = 1; mainpid = pid }
    /^Contextual screen id:/ { if ($NF == ctx) { print pid; exit } }
    END                      { print mainpid }
    ' | head -1
}

# Current mode of a display as a displayplacer restore command.
restore_cmd() {
  "$DP" list 2>/dev/null | awk -v want="$1" '
    /^Persistent screen id:/ { on = ($NF == want) }
    on && /^Resolution:/      { res = $2 }
    on && /^Hertz:/           { hz = $2 }
    on && /^Color Depth:/     { d = $2 }
    on && /^Scaling:/         { sc = $2; printf "id:%s res:%s hz:%s color_depth:%s scaling:%s\n", want, res, hz, d, sc; exit }
  '
}

lookup_profile() {
  local name=${1:l} line key val
  [[ -r $CONF ]] || return 1
  while IFS= read -r line; do
    line=${line%%#*}
    [[ $line == *=* ]] || continue
    key=${line%%=*}; val=${line##*=}
    key=${key//[[:space:]]/}; val=${val//[[:space:]]/}
    [[ -n $key ]] || continue
    if [[ ${name} == *${key:l}* ]]; then print -r -- "$val"; return 0; fi
  done < "$CONF"
  return 1
}

save_state() { print -r -- "$1" >> "$ACTIVE"; }

clear_session() { # remove one line equal to $1 from $ACTIVE
  local name=$1 found=0 out
  out=$(awk -v n="$name" 'BEGIN{done=0} { if (!done && $0 == n) { done=1; next } print }' "$ACTIVE" 2>/dev/null)
  print -r -- "$out" > "$ACTIVE"
}

apply_for() { # $1 = device name, $2 = profile value (WxH[@hz])
  local name=$1 res=${2%%@*} hz=${2##*@} pid cmd
  [[ $hz == "$res" ]] && hz=60
  if [[ -e $STATE_DIR/applied ]]; then
    log "session already active for $name; keeping current mode (shortcut: no mid-session switches)"
    return
  fi
  sleep 2 # let Parsec log which display it captures
  pid=$(captured_persistent_id)
  [[ -n $pid ]] || { log "no persistent id for display; skip"; return; }
  cmd=$(restore_cmd "$pid")
  [[ -n $cmd ]] && print -r -- "$cmd" >> "$SAVEFILE"
  run "$DP" "id:$pid" "res:$res" "hz:$hz" "color_depth:8"
  touch "$STATE_DIR/applied"
  log "applied ${res}@${hz} to $pid for $name"
}

restore_all() {
  local cmd
  while IFS= read -r cmd; do
    [[ -n $cmd ]] && run "$DP" ${=cmd}
  done < "$SAVEFILE" 2>/dev/null
  : > "$SAVEFILE"
  rm -f "$STATE_DIR/applied"
  log "restored original display mode"
}

handle() {
  local line=$1 ident name profile
  case $line in
    *'] '*'#'*'*' connected.')
      ident="${line##*] }"; ident="${ident% connected.}"; name="${ident%%#*}"
      log "connected: $ident"
      save_state "$name"
      profile=$(lookup_profile "$name") || { log "no profile for '$name'; untouched"; return; }
      [[ -z $profile || $profile == keep ]] && { log "profile says keep for '$name'"; return; }
      apply_for "$name" "$profile"
      ;;
    *'] '*'#'*'*' disconnected.')
      ident="${line##*] }"; ident="${ident% disconnected.}"; name="${ident%%#*}"
      log "disconnected: $ident"
      clear_session "$name"
      if [[ ! -s $ACTIVE ]]; then restore_all; fi
      ;;
  esac
}

if [[ ${1:-} == selftest ]]; then
  export PARSEC_RES_DRYRUN=1 PARSEC_RES_STATE_DIR=$(mktemp -d) PARSEC_RES_FORCE_DISPLAY=TESTID
  STATE_DIR="$PARSEC_RES_STATE_DIR"
  ACTIVE="$STATE_DIR/active"; SAVEFILE="$STATE_DIR/restore"
  TCONF=$(mktemp); printf 'Pixel=1280x720@60\nOtherMac=keep\n' > "$TCONF"; CONF=$TCONF
  handle '[I 2026-12-12 10:00:00] Pixel 9#123 connected.'
  grep -q 'DRY.*id:TESTID res:1280x720 hz:60 color_depth:8' "$PARSEC_RES_STATE_DIR/dryrun.out" || { echo FAIL: apply; exit 1; }
  handle '[I 2026-12-12 10:00:02] Pixel 9#123 connected.'    # duplicate while applied -> no second switch
  grep -c 'DRY' "$PARSEC_RES_STATE_DIR/dryrun.out" | grep -q '^1$' || { echo FAIL: double apply; exit 1; }
  handle '[I 2026-12-12 10:00:05] OtherMac#123 connected.'   # keep -> no display change, still counts as session
  handle '[I 2026-12-12 10:00:06] Pixel 9#123 disconnected.' # one session left -> no restore yet
  grep -q 'restored' "$PARSEC_RES_STATE_DIR/daemon.log" && { echo FAIL: early restore; exit 1; }
  handle '[I 2026-12-12 10:00:07] OtherMac#123 disconnected.' # last one -> restore
  grep -q 'restored original display mode' "$PARSEC_RES_STATE_DIR/daemon.log" || { echo FAIL: restore; exit 1; }
  echo SELFTEST OK
  exit 0
fi

log "parsec-res started (log=$LOG conf=$CONF)"
# -F follows by name and retries, so log rotation and Parsec restarts are safe.
tail -n 0 -F "$LOG" 2>/dev/null | while IFS= read -r line; do handle "$line"; done
