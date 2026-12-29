#!/usr/bin/env bash
# Tests for demo-events.sh. Run: bash scripts/lib/demo-events_test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"; trap 'chmod -R u+w "$TMP"; rm -rf "$TMP"' EXIT
fails=0
eq() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: want [$3] got [$2]"; fails=1; fi; }

export DEMO_EVENTS_DIR="$TMP/ev"
# shellcheck source=demo-events.sh
. "$HERE/demo-events.sh"
F="$TMP/ev/x.jsonl"

emit early a=b
eq "no file before start" "$([[ -e $F ]] && echo yes || echo no)" no

demo_events_start x
nasty=$'say "hi" \\ back\nline2\ttab \033[1mbold é ✓ \r end'
emit answer text="$nasty" tools:=2 rolled:=true eq="a=b:=c"
eq "every line is JSON"   "$(jq -c . "$F" | wc -l)" 2
eq "start has our pid"    "$(sed -n 1p "$F" | jq .pid)" "$$"
eq "time is a number"     "$(sed -n 1p "$F" | jq -r '.t|type')" number
eq "text round-trips"     "$(sed -n 2p "$F" | jq -j .text)" "$nasty"
eq "raw number"           "$(sed -n 2p "$F" | jq '.tools+1')" 3
eq "raw bool"             "$(sed -n 2p "$F" | jq .rolled)" true
eq "value may contain =" "$(sed -n 2p "$F" | jq -r .eq)" "a=b:=c"

demo_events_end PASS; demo_events_end FAIL
eq "first end wins"       "$(jq -r 'select(.type=="end").result' "$F")" PASS

exec 9<"$F"
demo_events_start x
eq "new run replaces old" "$(wc -l < "$F")" 1
eq "new run is a new file" "$([[ /dev/fd/9 -ef $F ]] && echo same || echo new)" new
exec 9<&-

mkdir "$TMP/ro"; chmod 555 "$TMP/ro"
out="$(DEMO_EVENTS_DIR="$TMP/ro/sub" bash -c '. "$1"; demo_events_start x; emit a b=c; demo_events_end PASS' _ "$HERE/demo-events.sh" 2>&1)"; rc=$?
eq "unwritable dir: exit 0" "$rc" 0
eq "unwritable dir: silent" "$out" ""
exit $fails
