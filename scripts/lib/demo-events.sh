# shellcheck shell=bash
# demo-events.sh - let a terminal demo be watched live in the dashboard.
#
# Source it, then:
#   demo_events_start mesh-switch          # new run: replaces the previous one
#   emit step n:=1 title="One service"     # key=text, key:=raw JSON (number, bool, array)
#   demo_events_end PASS                   # PASS | FAIL | interrupted; the first call wins
#
# Events are JSON lines in $DEMO_EVENTS_DIR (default <repo>/.demo-events). The
# backend serves them at /api/v1/demos/<demo>/events. Before demo_events_start,
# and whenever the file cannot be written, every call here does nothing: the
# demo must run the same with the dashboard closed.

DEMO_EVENTS_FILE=""

_demo_json() { # sets REPLY to $1 as a JSON string; no subshell, it runs per request
  local s="$1" i c h
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"; s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"
  if [[ "$s" == *[$'\001'-$'\037']* ]]; then
    for ((i = 1; i < 32; i++)); do
      printf -v h '%03o' "$i"; printf -v c "\\$h"
      printf -v h '\\u%04x' "$i"; s="${s//"$c"/"$h"}"
    done
  fi
  REPLY="\"$s\""
}

emit() {
  [[ -n "$DEMO_EVENTS_FILE" ]] || return 0
  local line kv REPLY us="${EPOCHREALTIME//[!0-9]/}"
  _demo_json "$1"; line="{\"type\":$REPLY,\"t\":${us%???}"; shift
  for kv in "$@"; do
    if [[ "${kv%%=*}" == *: ]]; then
      line+=",\"${kv%%:=*}\":${kv#*:=}"
    else
      _demo_json "${kv#*=}"; line+=",\"${kv%%=*}\":$REPLY"
    fi
  done
  { printf '%s}\n' "$line" >> "$DEMO_EVENTS_FILE"; } 2>/dev/null
  return 0
}

demo_events_start() {
  local dir="${DEMO_EVENTS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/.demo-events}" tmp
  DEMO_EVENTS_FILE=""; DEMO_EVENTS_ENDED=0
  mkdir -p "$dir" 2>/dev/null || return 0
  # Rename a new file into place, so a reader can tell a new run from more output.
  tmp="$dir/.$1.$$"
  { : > "$tmp"; } 2>/dev/null || return 0
  DEMO_EVENTS_FILE="$tmp"
  emit start demo="$1" pid:=$$
  if mv -f "$tmp" "$dir/$1.jsonl" 2>/dev/null; then DEMO_EVENTS_FILE="$dir/$1.jsonl"; else DEMO_EVENTS_FILE=""; fi
  return 0
}

demo_events_end() {
  [[ -n "$DEMO_EVENTS_FILE" && "${DEMO_EVENTS_ENDED:-0}" == 0 ]] || return 0
  DEMO_EVENTS_ENDED=1
  emit end result="$1"
}
