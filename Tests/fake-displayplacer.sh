#!/bin/sh
# Fake displayplacer for headless state-machine tests.
# Records every call (one line of args per invocation) into $FAKE_DP_LOG.
# `list` prints the fixture at $FAKE_DP_LIST with Resolution:/Hertz: replaced
# by the current mode in $FAKE_DP_CURRENT ("WxH@hz"), so applied changes and
# manual changes are visible to later list calls.
# Set commands exit with $FAKE_DP_EXIT (default 0) and update the current mode.
LOG="${FAKE_DP_LOG:-/tmp/fake-dp.log}"
LIST_FILE="${FAKE_DP_LIST:-/tmp/fake-dp-list.txt}"
CURRENT_FILE="${FAKE_DP_CURRENT:-/tmp/fake-dp-current}"
EXIT_CODE="${FAKE_DP_EXIT:-0}"

printf '%s\n' "$@" >> "$LOG"

if [ "$1" = "list" ]; then
  CUR="$(cat "$CURRENT_FILE" 2>/dev/null || echo 2560x1440@100)"
  W="${CUR%%@*}"
  HZ="${CUR##*@}"
  sed -e "s/^Resolution: .*/Resolution: $W/" \
      -e "s/^Hertz: .*/Hertz: $HZ/" "$LIST_FILE" 2>/dev/null
  exit 0
fi

# Set command form: id:UUID res:WxH hz:N color_depth:D [scaling:on]
RES=""
HZ=""
for tok in $1; do
  case "$tok" in
    res:*) RES="${tok#res:}" ;;
    hz:*)  HZ="${tok#hz:}" ;;
  esac
done
if [ "$EXIT_CODE" = "0" ] && [ -n "$RES" ] && [ -n "$HZ" ]; then
  printf '%s@%s' "$RES" "$HZ" > "$CURRENT_FILE"
fi
exit "$EXIT_CODE"