#!/usr/bin/env bash
# Golden set: the regression test for the agent layer and the model chooser.
#
# For every model x case x round it creates ONE AgentRun (sequentially - the GPU
# holds one model), computes the ground truth with kubectl at that moment, and
# scores the run. A run PASSES only if BOTH hold:
#   1. .status.tokenUsage.toolCalls >= 1   (a real tool call, not printed text)
#   2. the answer contains the ground truth (see cases.tsv `match`)
# Reply text alone never passes: a correct-looking answer with 0 tool calls is
# a confabulation that happened to be right.
#
# Usage:
#   bash 06-sympozium/golden/run.sh                         # AGENT_MODEL, 5 rounds
#   bash 06-sympozium/golden/run.sh --models "qwen2.5:7b qwen2.5-8k:7b qwen3-8k:8b" --rounds 5
#   bash 06-sympozium/golden/run.sh --cases c2-nodes --rounds 1
# Output: 06-sympozium/golden/results/<batch>.tsv (+ .fit.tsv with the GPU fit per model)
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$DIR/../model.env"
CTX="${CLUSTER2_CONTEXT:-kind-cluster2}"; export CTX
NS="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
OLLAMA_URL="${OLLAMA_URL:-http://172.18.0.1:11434}"
BASEURL="http://host-ollama.${NS}.svc.cluster.local:11434/v1"
MODELS="$AGENT_MODEL"; ROUNDS=5; ONLY=""; RUN_TIMEOUT="${GOLDEN_RUN_TIMEOUT:-360}"
while [[ $# -gt 0 ]]; do case "$1" in
    --models) MODELS="$2"; shift 2;; --rounds) ROUNDS="$2"; shift 2;;
    --cases) ONLY="$2"; shift 2;; *) echo "unknown arg $1" >&2; exit 2;; esac; done
BATCH="g$(date +%Y%m%d-%H%M%S)"
OUT="$DIR/results/$BATCH.tsv"; FIT="$DIR/results/$BATCH.fit.tsv"
mkdir -p "$DIR/results"
printf 'batch\tmodel\tcase\tround\tphase\ttoolCalls\tinTok\toutTok\tdurationMs\ttruthFound\tverdict\n' > "$OUT"
printf 'model\tdigest\tsizeBytes\tsizeVramBytes\tgpuPct\tctx\tnvidiaUsedMiB\tnvidiaTotalMiB\n' > "$FIT"

curl -sf --max-time 5 "$OLLAMA_URL/api/tags" >/dev/null || { echo "ERROR: Ollama not reachable at $OLLAMA_URL" >&2; exit 1; }
sanitize() { echo "$1" | tr ':.' '--' | tr -cd '[:alnum:]-' | tr '[:upper:]' '[:lower:]'; }

load_model() { # one resident model: unload everything else, load this one
    local m="$1" other
    for other in $(curl -sf "$OLLAMA_URL/api/ps" | python3 -c 'import sys,json;[print(x["name"]) for x in json.load(sys.stdin).get("models",[])]' 2>/dev/null); do
        [[ "$other" == "$m" ]] || curl -sf --max-time 60 "$OLLAMA_URL/api/generate" -d "{\"model\":\"$other\",\"keep_alive\":0}" >/dev/null || true
    done
    curl -sf --max-time 300 "$OLLAMA_URL/api/generate" \
        -d "{\"model\":\"$m\",\"prompt\":\"hi\",\"stream\":false,\"keep_alive\":\"60m\",\"options\":{\"num_predict\":1}}" >/dev/null \
        || { echo "ERROR: cannot load $m (run: make sympozium-models)" >&2; return 1; }
}
record_fit() { # how much of the model is on the GPU, from Ollama itself + nvidia-smi
    local m="$1" nv="-\t-"
    command -v nvidia-smi >/dev/null && nv=$(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader,nounits | head -1 | sed 's/, */\t/')
    curl -sf "$OLLAMA_URL/api/ps" | M="$m" NV="$nv" python3 -c '
import sys,json,os
for x in json.load(sys.stdin).get("models",[]):
    if x.get("name")==os.environ["M"]:
        s=x.get("size",0); v=x.get("size_vram",0)
        print("\t".join([x["name"],x.get("digest","")[:12],str(s),str(v),("%.0f"%(100*v/s) if s else "-"),str(x.get("context_length","-")),os.environ["NV"].replace("\\t","\t")]))
' >> "$FIT"
}

total=0; passed=0
for m in $MODELS; do
    echo "== model $m =="
    load_model "$m" || continue
    first=1
    while IFS=$'\t' read -r id agent skills secret match truth_cmd prompt; do
        [[ -z "${id:-}" || "$id" == \#* ]] && continue
        [[ -n "$ONLY" && " $ONLY " != *" $id "* ]] && continue
        for r in $(seq 1 "$ROUNDS"); do
            truth=$(eval "$truth_cmd" 2>/dev/null | tr -s '[:space:]' ' ' | sed 's/^ //;s/ $//')
            if [[ -z "$truth" ]]; then echo "   SKIP $id (no ground truth right now)"; break; fi
            name="golden-$(sanitize "$BATCH")-$(sanitize "$m")-$id-$r"; name="${name:0:63}"; name="${name%-}"
            skills_yaml=""; for s in ${skills//,/ }; do skills_yaml+="    - skillPackRef: $s"$'\n'; done
            kubectl --context "$CTX" apply -f - >/dev/null <<YAML
apiVersion: sympozium.ai/v1alpha1
kind: AgentRun
metadata:
  name: $name
  namespace: $NS
  labels: { golden: "true", golden-batch: "$BATCH" }
spec:
  agentRef: $agent
  agentId: primary
  sessionKey: $name
  mode: task
  cleanup: delete
  model:
    provider: ollama
    model: "$m"
    baseURL: $BASEURL
    authSecretRef: $secret
  skills:
$skills_yaml  task: |
    $prompt
YAML
            ph=""; deadline=$(( SECONDS + RUN_TIMEOUT ))
            while (( SECONDS < deadline )); do
                ph=$(kubectl --context "$CTX" get agentrun "$name" -n "$NS" -o jsonpath='{.status.phase}' 2>/dev/null || true)
                case "$ph" in Succeeded|Failed) break;; esac; sleep 5
            done
            if (( first )); then record_fit "$m"; first=0; fi   # sampled while the model has real context loaded
            jp() { kubectl --context "$CTX" get agentrun "$name" -n "$NS" -o jsonpath="$1" 2>/dev/null; }
            result=$(jp '{.status.result}' | tr -cd '[:print:]\n')
            printf '### %s %s r%s\n%s\n\n' "$m" "$id" "$r" "$result" >> "$DIR/results/$BATCH.answers"  # the evidence behind each verdict
            tools=$(jp '{.status.tokenUsage.toolCalls}'); intok=$(jp '{.status.tokenUsage.inputTokens}')
            outtok=$(jp '{.status.tokenUsage.outputTokens}'); dur=$(jp '{.status.tokenUsage.durationMs}')
            found=1
            if [[ "$match" == "count" ]]; then echo "$result" | grep -qwE "$truth" || found=0
            else for tok in $truth; do echo "$result" | grep -qF -- "$tok" || { found=0; break; }; done; fi
            verdict=FAIL; [[ "${tools:-0}" -ge 1 && $found -eq 1 && "$ph" == "Succeeded" ]] && verdict=PASS
            total=$((total+1)); [[ $verdict == PASS ]] && passed=$((passed+1))
            printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$BATCH" "$m" "$id" "$r" "${ph:-Timeout}" "${tools:-0}" "${intok:-}" "${outtok:-}" "${dur:-}" "$found" "$verdict" >> "$OUT"
            printf '   %-22s r%s  %-9s tools=%-2s truth=%s  %s\n' "$id" "$r" "${ph:-Timeout}" "${tools:-0}" "$found" "$verdict"
            kubectl --context "$CTX" delete agentrun "$name" -n "$NS" --ignore-not-found >/dev/null 2>&1 || true
        done
    done < "$DIR/cases.tsv"
done

echo ""; echo "== summary (pass = tool call AND ground truth) =="
awk -F'\t' 'NR>1{n[$2]++; if($11=="PASS")p[$2]++; if($6>=1)t[$2]++; d[$2]+=$9}
    END{printf "%-20s %6s %10s %12s\n","model","pass","toolcall","mean_sec"; for(m in n) printf "%-20s %3d/%-3d %6d/%-3d %10.1f\n",m,p[m]+0,n[m],t[m]+0,n[m],d[m]/n[m]/1000}' "$OUT"
echo ""; echo "== GPU fit per model (gpuPct < 100 means CPU offload) =="; column -t -s$'\t' "$FIT" 2>/dev/null || cat "$FIT"
echo ""; echo "results: $OUT"
# leave the configured model resident
load_model "$AGENT_MODEL" >/dev/null 2>&1 || true
[[ $total -gt 0 && $passed -eq $total ]]
