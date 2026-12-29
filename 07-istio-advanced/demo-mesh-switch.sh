#!/usr/bin/env bash
# demo-mesh-switch.sh - Istio mesh use case: move a live service between clusters.
#
# Story: a shop's "echo" service runs in cluster1 and cluster2. cluster1 needs
# maintenance. Traffic moves to cluster2 and back while a client keeps calling
# the same name, http://echo. The client is never changed or restarted.
#
#   bash demo-mesh-switch.sh check      # is the mesh ready? (changes nothing)
#   bash demo-mesh-switch.sh run        # the demo: both -> cluster2 -> cluster1 -> both
#   bash demo-mesh-switch.sh restore    # put everything back (also automatic on exit)
#
# Every request prints one mark:  1 = answered by cluster1, 2 = by cluster2, x = failed
# Audience view: dashboard > Visual > Service Switch (follows 'run' live)
# Options (environment): NO_PAUSE=1 skips "press Enter"; TIMEOUT=90 seconds per switch
set -uo pipefail

CTX1="${CTX1:-kind-cluster1}"; CTX2="${CTX2:-kind-cluster2}"
NS="demo-apps"; SVC="echo"; CLIENT="client-trusted"
TIMEOUT="${TIMEOUT:-90}"
STREAK=10                                   # this many answers in a row = switched

# Live view in the dashboard (Visual > Service Switch). Optional: without it the demo runs the same.
# shellcheck source=../scripts/lib/demo-events.sh
. "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/demo-events.sh" 2>/dev/null \
  || { emit() { :; }; demo_events_start() { :; }; demo_events_end() { :; }; }

B=$'\033[1m'; C=$'\033[36m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; M=$'\033[35m'; N=$'\033[0m'
step() { printf '\n%s== %s ==%s\n' "$B$C" "$*" "$N"; }
ok()   { printf '%s  ok   %s%s\n' "$G" "$N" "$*"; emit check level=ok text="$*"; }
warn() { printf '%s  warn %s%s\n' "$Y" "$N" "$*"; emit check level=warn text="$*"; }
bad()  { printf '%s  FAIL %s%s\n' "$R" "$N" "$*"; emit check level=fail text="$*"; }
pause(){ [[ "${NO_PAUSE:-}" == 1 ]] || { emit waiting prompt=""; printf '\n  [Enter] '; read -r _; emit resumed; }; }
# scene <n> <title> <caption> - a step in the terminal, and on the audience's page
scene(){ step "$1. $2"; emit step n:="$1" title="$2" caption="$3"; }
ctx()  { [[ "$1" == 1 ]] && echo "$CTX1" || echo "$CTX2"; }
k()    { local c="$1"; shift; kubectl --context "$(ctx "$c")" --request-timeout=20s "$@"; }

TMP="$(mktemp -d)"; GEN=""; CHANGED=0; POS=0; RESULT=PASS

# ---- traffic: one client on cluster1, calling http://echo without stopping ----
owner() { # which cluster owns this pod name? (cached in $TMP/pods)
  local h="$1" c
  c=$(awk -v h="$h" '$1==h{print $2; exit}' "$TMP/pods")
  if [[ -z "$c" ]]; then
    for c in 1 2 ""; do
      [[ -z "$c" ]] && break
      k "$c" get pod "$h" -n "$NS" -o name >/dev/null 2>&1 && { echo "$h $c" >> "$TMP/pods"; break; }
    done
  fi
  echo "${c:-?}"
}
generator() { # short batches, so nothing keeps running in the pod after we stop
  local h
  while [[ ! -e "$TMP/stop" ]]; do
    k 1 exec -n "$NS" "deploy/$CLIENT" -c curl -- sh -c \
      'for i in 1 2 3 4 5 6 7 8 9 10; do h=$(curl -s --max-time 2 http://'"$SVC"'/ | sed -n "s/^Hostname: *//p" | tr -d "\r"); echo "${h:-x}"; sleep 0.2; done' 2>/dev/null \
    | while read -r h; do
        if [[ "$h" == x ]]; then echo "$(date +%s) x"; else echo "$(date +%s) $(owner "$h")"; fi >> "$TMP/log"
      done
    [[ "${PIPESTATUS[0]}" == 0 ]] || sleep 1
  done
}
start_traffic() { : > "$TMP/log"; : > "$TMP/pods"; POS=0; generator & GEN=$!; }
stop_traffic()  { [[ -n "$GEN" ]] || return 0; touch "$TMP/stop"; wait "$GEN" 2>/dev/null; GEN=""; }

mark() { case "$1" in 1) printf '%s1%s' "$C$B" "$N";; 2) printf '%s2%s' "$M$B" "$N";; x) printf '%sx%s' "$R$B" "$N";; *) printf '?';; esac; }

# show <count> [cluster] - print marks as they arrive. Without a cluster: stop
# after <count> requests. With one: stop after STREAK answers in a row from it,
# once the drained cluster has no copies left (so a lucky streak cannot count).
# Sets N1 N2 NX NU (NU = answered, but the pod is unknown) and SWITCHED (seconds from T0 to the start of the streak).
show() {
  local count="$1" want="${2:-}" seen=0 streak=0 first=0 t w end=$((SECONDS + TIMEOUT))
  N1=0; N2=0; NX=0; NU=0; SWITCHED=""
  printf '  '
  while (( SECONDS < end )); do
    while IFS=' ' read -r t w; do
      POS=$((POS + 1)); seen=$((seen + 1)); mark "$w"; emit request from="$w"
      (( seen % 60 == 0 )) && printf '\n  '
      case "$w" in 1) N1=$((N1+1));; 2) N2=$((N2+1));; x) NX=$((NX+1));; *) NU=$((NU+1));; esac
      if [[ -n "$want" ]]; then
        if [[ "$w" == "$want" ]]; then (( streak == 0 )) && first=$t; streak=$((streak+1)); else streak=0; fi
        (( streak >= STREAK )) && [[ -e "$TMP/drained" ]] && { SWITCHED=$((first - T0)); (( SWITCHED < 0 )) && SWITCHED=0; echo; return 0; }
      elif (( seen >= count )); then echo; return 0; fi
    done < <(tail -n +$((POS + 1)) "$TMP/log")
    sleep 0.3
  done
  echo; return 1
}
skip_backlog() { POS=$(wc -l < "$TMP/log"); }

# ---- changes to the clusters ----
scale() { # <cluster> up|down
  local a=2 b=1; [[ "$2" == down ]] && { a=0; b=0; }
  k "$1" scale deploy/echo-v1 -n "$NS" --replicas=$a >/dev/null && k "$1" scale deploy/echo-v2 -n "$NS" --replicas=$b >/dev/null
}
ready() { kubectl --context "$(ctx "$1")" rollout status deploy/echo-v1 -n "$NS" --timeout=90s >/dev/null 2>&1 \
       && kubectl --context "$(ctx "$1")" rollout status deploy/echo-v2 -n "$NS" --timeout=90s >/dev/null 2>&1; }
restore() {
  local rc=0
  scale 1 up || rc=1; scale 2 up || rc=1
  k 2 label svc "$SVC" -n "$NS" istio.io/global=true --overwrite >/dev/null 2>&1 || rc=1
  k 1 label svc "$SVC" -n "$NS" istio.io/use-waypoint- >/dev/null 2>&1 || rc=1
  return $rc
}
on_exit() {
  local rc=$?
  trap - EXIT; trap '' INT TERM HUP
  stop_traffic
  if (( CHANGED )); then
    if restore; then emit check level=ok text="Restored: both clusters are starting their copies again"; echo "  Restored: both clusters serve again."; else bad "restore incomplete; run: bash $0 restore"; fi
  fi
  case "$rc" in 0) demo_events_end PASS;; 129|130|143) demo_events_end interrupted;; *) demo_events_end FAIL;; esac
  rm -rf "$TMP"; exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP

replicas() { # one line per cluster
  local c out n
  for c in 1 2; do
    out=$(k "$c" get deploy echo-v1 echo-v2 -n "$NS" --no-headers -o custom-columns=N:.metadata.name,R:.status.readyReplicas 2>/dev/null | sed 's/<none>/0/')
    printf '  cluster%s: %s\n' "$c" "$(awk '{printf "%s=%s  ", $1, $2}' <<<"$out")"
    n=$(awk '{n+=$2} END{print n+0}' <<<"$out")
    emit replicas cluster:="$c" ready:="$n"
  done
}

# switch_to <cluster>: make the target ready first, then drain the other one
switch_to() {
  local to="$1" from=$((3 - $1))
  scale "$to" up && ready "$to" || { bad "cluster$to did not become ready"; RESULT=FAIL; return 1; }
  replicas >/dev/null
  local lost=0 unknown=0 took=""
  skip_backlog; T0=$(date +%s)
  # The client is on cluster1. When cluster2 is just scaled down, cluster1 keeps
  # sending it traffic until its pods are fully gone (30s), and that traffic
  # fails. So cluster2 first leaves the global service, and shuts down after the
  # traffic has moved. Draining cluster1 needs no such step: it is local.
  if [[ "$from" == 2 ]]; then
    echo "  \$ kubectl --context $(ctx 2) label svc/$SVC istio.io/global-      # leave the shared service"
    k 2 label svc "$SVC" -n "$NS" istio.io/global- >/dev/null || { bad "could not withdraw cluster2"; RESULT=FAIL; return 1; }
    touch "$TMP/drained"                    # nothing to wait for yet: a long streak is enough
    STREAK=20 show 0 "$to" || { bad "traffic did not move to cluster$to within ${TIMEOUT}s"; RESULT=FAIL; return 1; }
    lost=$NX; unknown=$NU; took=$SWITCHED
  fi
  echo "  \$ kubectl --context $(ctx "$from") scale deploy/echo-v1 deploy/echo-v2 --replicas=0"
  scale "$from" down || { bad "could not drain cluster$from"; RESULT=FAIL; return 1; }
  emit draining cluster:="$from"
  rm -f "$TMP/drained"
  ( kubectl --context "$(ctx "$from")" wait --for=delete pod -l "app=$SVC" -n "$NS" --timeout="${TIMEOUT}s" >/dev/null 2>&1 && { touch "$TMP/drained"; emit replicas cluster:="$from" ready:=0; } ) &
  if ! show 0 "$to"; then
    bad "traffic did not settle on cluster$to within ${TIMEOUT}s"; RESULT=FAIL; return 1
  fi
  lost=$((lost + NX)); unknown=$((unknown + NU)); took=${took:-$SWITCHED}
  show 20
  local got; [[ "$to" == 1 ]] && got=$N1 || got=$N2
  replicas
  emit switched to:="$to" seconds:="$took" lost:="$lost" unknown:="$unknown" confirmed:="$got"
  if (( got == 20 )); then ok "20 of 20 requests now answered by cluster$to"
  else bad "only $got of 20 answered by cluster$to (failed: $NX)"; RESULT=FAIL; fi
  echo "       switched in ${took}s | requests lost while switching: $lost"
  (( unknown == 0 )) || echo "       $unknown answered by a pod that was gone before it could be identified"
}

check() {
  local bads=0 c peer a b v ip
  step "Is the mesh ready?"
  need() { bad "$1"; echo "         fix: $2"; bads=$((bads + 1)); }
  for c in 1 2; do
    k "$c" get ns >/dev/null 2>&1 || { need "cluster$c is not reachable" "docker start cluster$c-control-plane"; continue; }
    v=$(k "$c" get deploy istiod -n istio-system -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    [[ "${v:-0}" -ge 1 ]] && ok "cluster$c: Istio is running" \
      || need "cluster$c: Istio is not running" "make istio-adv-prereqs istio-adv-install"
    v=$(k "$c" get gateway.gateway.networking.k8s.io istio-eastwest -n istio-system -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null)
    [[ "$v" == True ]] && ok "cluster$c: east-west gateway is up" \
      || need "cluster$c: no east-west gateway" "NONINTERACTIVE=1 make istio-adv-act3"
    v=$(k "$c" get svc "$SVC" -n "$NS" -o jsonpath='{.metadata.labels.istio\.io/global}' 2>/dev/null)
    [[ "$v" == true ]] && ok "cluster$c: service 'echo' is global" \
      || need "cluster$c: service 'echo' is not global" "bash $0 restore   # or, if it was never set up: NONINTERACTIVE=1 make istio-adv-act1 istio-adv-act3"
    v=$(k "$c" get deploy echo-v1 -n "$NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    [[ "${v:-0}" -ge 1 ]] && ok "cluster$c: echo has $v ready copies of v1" \
      || need "cluster$c: echo has no ready copies" "bash $0 restore"
    # After a reboot, Docker can give the Kind nodes new addresses. The mesh then
    # still looks healthy but can no longer discover the other cluster.
    peer=$((3 - c))
    a=$(k "$c" get secret "istio-remote-secret-cluster$peer" -n istio-system -o jsonpath="{.data.cluster$peer}" 2>/dev/null | base64 -d 2>/dev/null | sed -n 's|.*server: https://\([0-9.]*\):.*|\1|p' | head -1)
    ip=$(docker inspect "cluster$peer-control-plane" -f '{{.NetworkSettings.Networks.kind.IPAddress}}' 2>/dev/null)
    if [[ -z "$a" ]]; then need "cluster$c cannot discover cluster$peer (no remote secret)" "NONINTERACTIVE=1 make istio-adv-act3"
    elif [[ -n "$ip" && "$a" != "$ip" ]]; then need "cluster$c looks for cluster$peer at $a, but it is now at $ip" "NONINTERACTIVE=1 make istio-adv-act3"
    else ok "cluster$c knows where cluster$peer is ($a)"; fi
  done
  a=$(k 1 get secret cacerts -n istio-system -o jsonpath='{.data.root-cert\.pem}' 2>/dev/null)
  b=$(k 2 get secret cacerts -n istio-system -o jsonpath='{.data.root-cert\.pem}' 2>/dev/null)
  [[ -n "$a" && "$a" == "$b" ]] && ok "both clusters trust the same root certificate" \
    || need "the clusters do not share a root certificate" "make istio-adv-install"
  v=$(k 1 get deploy "$CLIENT" -n "$NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [[ "${v:-0}" -ge 1 ]] && ok "the test client is running on cluster1" \
    || need "no test client on cluster1" "NONINTERACTIVE=1 make istio-adv-act3"
  echo
  if (( bads )); then bad "$bads problem(s). Run the fixes from /mnt/mil, top to bottom, then check again."; return 1; fi
  ok "ready: rehearse with 'run'"
}

run() {
  demo_events_start mesh-switch
  emit step n:=0 title="Is the mesh ready?" caption="Two Kubernetes clusters, joined into one service mesh."
  check || exit 1
  pause
  CHANGED=1
  # A waypoint only knows local copies of a service, so take echo out of its
  # path for the demo (the dashboard's Run failover does the same).
  k 1 label svc "$SVC" -n "$NS" istio.io/use-waypoint=none --overwrite >/dev/null || exit 1

  scene 1 "One service, two clusters" "The echo service runs in both clusters. A client keeps calling one name: http://echo"
  replicas
  echo "  A client on cluster1 calls http://echo again and again."
  echo "  1 = cluster1 answered   2 = cluster2 answered   x = failed"
  start_traffic
  show 40 && (( N1 + N2 + NU > 0 )) || { bad "the client gets no answers from http://echo"; exit 1; }
  echo "  cluster1: $N1   cluster2: $N2   failed: $NX"
  pause

  scene 2 "Maintenance on cluster1: switch to cluster2" "cluster1 is taken out of service. The client is not changed or restarted."
  switch_to 2
  pause

  scene 3 "cluster1 is back: switch to cluster1" "cluster2 first leaves the shared service, then shuts down."
  switch_to 1
  pause

  scene 4 "Back to normal: both clusters serve" "Both clusters run the service again."
  stop_traffic
  restore && ready 1 && ready 2 && CHANGED=0 || { bad "restore incomplete"; RESULT=FAIL; }
  replicas
  echo
  if [[ "$RESULT" == PASS ]]; then ok "The service moved between clusters twice. The client was never changed."
  else bad "At least one switch did not complete cleanly."; return 1; fi
}

case "${1:-}" in
  check)   check ;;
  run)     run ;;
  restore) if restore && ready 1 && ready 2; then replicas; ok "both clusters serve"; else bad "restore incomplete"; exit 1; fi ;;
  *)       sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
