#!/usr/bin/env bash
# demo-gpu-sre.sh - Sympozium use case: AI on-call engineer, on the local GPU.
#
# Story: a new release of payments-api is stuck. An agent, running as an
# AgentRun on cluster2, investigates with kubectl. Its model runs on this
# laptop's GPU. A human approves the fix. GPU use is measured, not assumed.
#
#   bash demo-gpu-sre.sh check    # is the model really on the GPU? (run first)
#   bash demo-gpu-sre.sh run      # the demo
#   bash demo-gpu-sre.sh clean    # remove everything it created
#
# Audience view: dashboard > AI > On-call Demo (follows 'run' live)
# Options (environment): NO_PAUSE=1  skip "press Enter"
#                        REQUIRE_GPU=0  continue even if the GPU check fails
#                        AGENT_MODEL, OLLAMA_URL, ATTEMPTS (default 3)
set -uo pipefail

REPO="${REPO:-/mnt/mil}"
CTX="${CLUSTER2_CONTEXT:-kind-cluster2}"
NS="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
APP_NS="shop-demo"
APP="payments-api"
GOOD_IMAGE="nginx:1.27-alpine"
BAD_IMAGE="nginx:1.27-alpine-hotfix9"      # does not exist, on purpose
AGENT="cluster2-agent"
ATTEMPTS="${ATTEMPTS:-3}"
OLLAMA_URL="${OLLAMA_URL:-http://172.18.0.1:11434}"
BASEURL="http://host-ollama.${NS}.svc.cluster.local:11434/v1"
MIN_UTIL=30                                 # peak GPU % that counts as "used"
if [[ -z "${AGENT_MODEL:-}" && -r "$REPO/06-sympozium/model.env" ]]; then
  # shellcheck disable=SC1091
  source "$REPO/06-sympozium/model.env"
fi
MODEL="${AGENT_MODEL:-qwen2.5:7b}"

# Live view in the dashboard (AI > On-call Demo). Optional: without it the demo runs the same.
# shellcheck source=../scripts/lib/demo-events.sh
. "$(dirname "${BASH_SOURCE[0]}")/../scripts/lib/demo-events.sh" 2>/dev/null \
  || { emit() { :; }; demo_events_start() { :; }; demo_events_end() { :; }; }

B=$'\033[1m'; C=$'\033[36m'; G=$'\033[32m'; Y=$'\033[33m'; R=$'\033[31m'; N=$'\033[0m'
step() { printf '\n%s== %s ==%s\n' "$B$C" "$*" "$N"; }
ok()   { printf '%s  ok   %s%s\n' "$G" "$N" "$*"; emit check level=ok text="$*"; }
warn() { printf '%s  warn %s%s\n' "$Y" "$N" "$*"; emit check level=warn text="$*"; }
bad()  { printf '%s  FAIL %s%s\n' "$R" "$N" "$*"; emit check level=fail text="$*"; }
pause(){ [[ "${NO_PAUSE:-}" == 1 ]] || { emit waiting prompt=""; printf '\n  [Enter] '; read -r _; emit resumed; }; }
# scene <n> <title> <caption> - a step in the terminal, and on the audience's page
scene(){ step "$1. $2"; emit step n:="$1" title="$2" caption="$3"; }
k()    { kubectl --context "$CTX" "$@"; }

TMP="$(mktemp -d)"; SAMPLER=""
stop_sampler() { [[ -n "$SAMPLER" ]] && kill "$SAMPLER" 2>/dev/null; [[ -n "$SAMPLER" ]] && wait "$SAMPLER" 2>/dev/null; SAMPLER=""; }
on_exit() {
  local rc=$?
  stop_sampler
  case "$rc" in 0) demo_events_end PASS;; 129|130|143) demo_events_end interrupted;; *) demo_events_end FAIL;; esac
  rm -rf "$TMP"
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP

# One line per sample: util %, memory MiB, power W
gpu_now() { nvidia-smi --query-gpu=utilization.gpu,memory.used,power.draw --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' '; }
start_sampler() { : > "$TMP/gpu"; ( while :; do gpu_now >> "$TMP/gpu"; sleep 0.4; done ) & SAMPLER=$!; }
gpu_peak() { awk -F, '{if($1+0>u)u=$1+0; if($2+0>m)m=$2+0; if($3+0>p)p=$3+0} END{printf "%d %d %.0f", u, m, p}' "$TMP/gpu"; }

gpu_check() {
  step "Is the model on the GPU?"
  command -v nvidia-smi >/dev/null || { bad "nvidia-smi not found"; return 1; }
  nvidia-smi --query-gpu=name,memory.total --format=csv,noheader >/dev/null 2>&1 \
    || { bad "the NVIDIA driver is not answering"; return 1; }
  ok "$(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader | head -1)"
  curl -sf --max-time 5 "$OLLAMA_URL/api/tags" >/dev/null || { bad "Ollama not reachable at $OLLAMA_URL"; return 1; }

  curl -sf --max-time 180 "$OLLAMA_URL/api/generate" \
    -d "{\"model\":\"$MODEL\",\"prompt\":\"hi\",\"stream\":false,\"keep_alive\":\"24h\",\"options\":{\"num_predict\":1}}" >/dev/null \
    || { bad "cannot load $MODEL"; return 1; }
  start_sampler
  curl -sf --max-time 180 "$OLLAMA_URL/api/generate" \
    -d "{\"model\":\"$MODEL\",\"prompt\":\"Explain what a Kubernetes Deployment does.\",\"stream\":false,\"keep_alive\":\"24h\",\"options\":{\"num_predict\":150}}" > "$TMP/gen"
  stop_sampler
  local tps util mem watt
  tps=$(python3 -c 'import json,sys;d=json.load(open(sys.argv[1]));print("%.0f"%(d["eval_count"]/(d["eval_duration"]/1e9)))' "$TMP/gen" 2>/dev/null || echo 0)
  read -r util mem watt <<<"$(gpu_peak)"
  echo "       $MODEL: ${tps} tokens/s | GPU peak ${util}% | ${mem} MiB | ${watt} W"
  emit model name="$MODEL" tps:="${tps:-0}" util:="${util:-0}"
  curl -sf "$OLLAMA_URL/api/ps" | M="$MODEL" python3 -c '
import json,os,sys
for x in json.load(sys.stdin).get("models",[]):
    if x.get("name")==os.environ["M"] and x.get("size"):
        print("       Ollama itself reports %.0f%% of the model on the GPU" % (100*x.get("size_vram",0)/x["size"]))' 2>/dev/null
  nvidia-smi --query-compute-apps=process_name,used_memory --format=csv,noheader 2>/dev/null | sed 's/^/       on the GPU: /'
  if (( util >= MIN_UTIL )); then ok "the GPU did the work"; return 0; fi
  bad "GPU peak was ${util}%: the model is running on the CPU"
  return 1
}

require_gpu() {
  gpu_check && return 0
  cat <<'EOF'

  Try, in this order, then run `check` again:
    1. ollama ps ; nvidia-smi          # is another program filling the GPU?
    2. sudo systemctl restart ollama
    3. After laptop sleep, the driver can lose the GPU:
         sudo systemctl stop ollama
         sudo rmmod nvidia_uvm && sudo modprobe nvidia_uvm
         sudo systemctl start ollama
EOF
  [[ "${REQUIRE_GPU:-1}" == 0 ]] && { warn "continuing without the GPU (REQUIRE_GPU=0)"; return 0; }
  exit 1
}

# show_pods - the demo's pods, in the terminal and on the audience's page
show_pods() {
  local out; out=$(k get pods -n "$APP_NS")
  sed 's/^/  /' <<<"$out"
  emit pods pods:="$(awk 'NR>1{printf "%s{\"name\":\"%s\",\"ready\":\"%s\",\"status\":\"%s\"}", (n++?",":""), $1, $2, $3} BEGIN{printf "["} END{printf "]"}' <<<"$out")"
}

clean() {
  k delete agentrun -n "$NS" -l demo=gpu-sre --ignore-not-found >/dev/null 2>&1
  k delete namespace "$APP_NS" --ignore-not-found >/dev/null 2>&1
}

num() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] && echo "$1" || echo null; }   # nvidia-smi can say [N/A]

# investigate <attempt> - one AgentRun; sets VERDICT
investigate() {
  local name="gpu-sre-$(date +%s)-$1" ph="" line="" deadline=$((SECONDS + 240)) t0=$SECONDS i u m w
  emit attempt n:="$1" of:="$ATTEMPTS"
  start_sampler
  k apply -f - >/dev/null <<YAML || { stop_sampler; bad "could not create the AgentRun"; exit 1; }
apiVersion: sympozium.ai/v1alpha1
kind: AgentRun
metadata:
  name: $name
  namespace: $NS
  labels: { demo: gpu-sre }
spec:
  agentRef: $AGENT
  agentId: primary
  sessionKey: $name
  mode: task
  cleanup: delete
  model:
    provider: ollama
    model: "$MODEL"
    baseURL: $BASEURL
    authSecretRef: llm-credentials
  skills:
    - skillPackRef: k8s-ops
  task: |
    A release in the namespace $APP_NS is stuck. Use your tool to run:
    kubectl get events -n $APP_NS --field-selector type=Warning
    Wait for the output. It names the unhealthy workload and the ROOT CAUSE.
    Do not change anything. Then answer in English with exactly three lines,
    copying names from the output:
    Workload: <name>
    Root cause: <one line, including the exact image>
    Fix: <one line>
YAML
  echo "  AgentRun $name created"
  while (( SECONDS < deadline )); do
    ph=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null)
    line=$(tail -1 "$TMP/gpu")
    printf '\r  %3ds  agent: %-10s  GPU %3s%%  %5s MiB  %5s W ' "$((SECONDS - t0))" "${ph:-Pending}" \
      "$(cut -d, -f1 <<<"$line")" "$(cut -d, -f2 <<<"$line")" "$(cut -d, -f3 <<<"$line")"
    IFS=, read -r u m w <<<"$line"
    emit gpu util:="$(num "$u")" mem:="$(num "$m")" watt:="$(num "$w")" phase="${ph:-Pending}" elapsed:=$((SECONDS - t0))
    [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
    sleep 1
  done
  stop_sampler; echo
  local result="" tools intok outtok dur util mem watt
  for i in 1 2 3 4 5 6 7 8; do      # the answer can land shortly after Succeeded
    result=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.result}' 2>/dev/null)
    [[ -n "$result" || "$ph" != Succeeded ]] && break; sleep 2
  done
  tools=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.tokenUsage.toolCalls}' 2>/dev/null)
  intok=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.tokenUsage.inputTokens}' 2>/dev/null)
  outtok=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.tokenUsage.outputTokens}' 2>/dev/null)
  dur=$(k get agentrun "$name" -n "$NS" -o jsonpath='{.status.tokenUsage.durationMs}' 2>/dev/null)
  read -r util mem watt <<<"$(gpu_peak)"

  step "What the agent said"
  printf '%s\n' "${result:-(empty answer)}" | sed 's/^/  /'

  emit answer text="$result" tools:="$(num "${tools:-0}")" tokensIn:="$(num "$intok")" tokensOut:="$(num "$outtok")" seconds:=$(( ${dur:-0} / 1000 ))

  step "Evidence"
  echo "  tool calls: ${tools:-0} | tokens in/out: ${intok:-?}/${outtok:-?} | agent time: $(( ${dur:-0} / 1000 ))s"
  echo "  GPU during the run: peak ${util}% | ${mem} MiB | ${watt} W"
  VERDICT=PASS
  if [[ "${tools:-0}" -ge 1 ]]; then ok "it really used kubectl"; else bad "no tool call: the answer is a guess"; VERDICT=FAIL; fi
  if grep -qF "$APP" <<<"$result"; then ok "named the right workload"; else bad "did not name $APP"; VERDICT=FAIL; fi
  # The real image, not just "image not found": the model has invented one before.
  if grep -qF "$BAD_IMAGE" <<<"$result"; then ok "named the broken image"; else bad "did not name the broken image, $BAD_IMAGE"; VERDICT=FAIL; fi
  if (( util >= MIN_UTIL )); then ok "the GPU did the work"; else bad "GPU peak only ${util}%"; [[ "${REQUIRE_GPU:-1}" == 0 ]] || VERDICT=FAIL; fi
}

run() {
  demo_events_start gpu-sre
  emit step n:=0 title="Is the model on the GPU?" caption="The AI model runs on this laptop. Nothing is sent to a cloud service."
  require_gpu
  pause
  clean

  scene 1 "A healthy service" "payments-api is running normally."
  k create namespace "$APP_NS" >/dev/null || exit 1
  k create deployment "$APP" -n "$APP_NS" --image="$GOOD_IMAGE" >/dev/null || exit 1
  k rollout status "deployment/$APP" -n "$APP_NS" --timeout=120s | tail -1 | sed 's/^/  /'
  show_pods
  pause

  scene 2 "A bad release goes out" "The new version cannot start. The old one still serves, but the release is stuck."
  echo "  \$ kubectl set image deployment/$APP nginx=$BAD_IMAGE"
  k set image "deployment/$APP" -n "$APP_NS" "nginx=$BAD_IMAGE" >/dev/null || exit 1
  local i
  for i in $(seq 1 30); do
    k get pods -n "$APP_NS" --no-headers 2>/dev/null | grep -qE 'ImagePullBackOff|ErrImagePull' && break; sleep 2
  done
  show_pods
  echo "  The old pod still serves. The release is stuck."
  pause

  scene 3 "The AI on-call engineer investigates" "It is told that a release is stuck, and to read the cluster events. Not which workload, and not why."
  echo "  It is told that a release in $APP_NS is stuck, and to read the events. Not which workload, and not why."
  VERDICT=FAIL
  for i in $(seq 1 "$ATTEMPTS"); do
    (( i > 1 )) && warn "attempt $((i-1)) failed its checks; asking again (attempt $i of $ATTEMPTS)"
    investigate "$i"
    [[ "$VERDICT" == PASS ]] && break
  done
  emit verdict accepted:="$([[ "$VERDICT" == PASS ]] && echo true || echo false)"
  [[ "$VERDICT" == PASS ]] && printf '\n  %sDiagnosis accepted%s\n' "$G$B" "$N" \
                           || printf '\n  %sDiagnosis rejected: a human takes over%s\n' "$R$B" "$N"

  scene 4 "A human decides" "The agent only investigated. A person decides what to change."
  k get events -n "$APP_NS" --field-selector type=Warning -o custom-columns='REASON:.reason,MESSAGE:.message' 2>/dev/null | cut -c1-150 | head -4 | sed 's/^/  /'
  local a=y
  [[ "${NO_PAUSE:-}" == 1 ]] || { emit waiting prompt="Roll back the release?"; printf '\n  Roll back the release? [y/N] '; read -r a; emit resumed; }
  if [[ "$a" == [yY]* ]]; then
    emit decision rolledBack:=true
    k rollout undo "deployment/$APP" -n "$APP_NS" | sed 's/^/  /'
    k rollout status "deployment/$APP" -n "$APP_NS" --timeout=60s | tail -1 | sed 's/^/  /'
    show_pods
  else
    emit decision rolledBack:=false
    echo "  Nothing changed."
  fi
  echo; echo "  Clean up later with: bash $0 clean"
  [[ "$VERDICT" == PASS ]]
}

case "${1:-}" in
  check) require_gpu ;;
  run)   run ;;
  clean) clean; echo "Removed $APP_NS and the demo AgentRuns." ;;
  *)     sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
