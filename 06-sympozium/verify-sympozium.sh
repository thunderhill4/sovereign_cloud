#!/usr/bin/env bash
# Deterministic post-install / post-upgrade check. Exit 0 = the agent layer is
# what the repo says it is. Never asks a model whether things are healthy.
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck disable=SC1091
source "$DIR/model.env"
CTX="${CLUSTER2_CONTEXT:-kind-cluster2}"; NS="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
OLLAMA_URL="${OLLAMA_URL:-http://172.18.0.1:11434}"
fail=0; ok() { echo "ok    $*"; }; bad() { echo "FAIL  $*"; fail=1; }

# EXPECT_CHART overrides the pin: a rehearsal or promote verifies the version it
# just upgraded to, before install-sympozium.sh's pin is bumped.
PIN=${EXPECT_CHART:-}; [[ -n "$PIN" ]] || PIN=$(sed -n -E 's|^SYMPOZIUM_CHART_VERSION="\$\{SYMPOZIUM_CHART_VERSION:-([^}]+)\}"|\1|p' "$DIR/install-sympozium.sh")
CUR=$(helm --kube-context "$CTX" list -n "$NS" -f '^sympozium$' -o json 2>/dev/null | sed -n 's/.*"chart":"sympozium-\([^"]*\)".*/\1/p')
[[ -n "$CUR" && "$CUR" == "$PIN" ]] && ok "chart $CUR == pin" || bad "installed chart '${CUR:-none}' != pinned '$PIN' (upgrade, or set the pin to what is verified)"

# VERIFY_AGENTS: the agents expected to serve (a staging replica has no target-cluster-agent).
for a in ${VERIFY_AGENTS:-cluster2-agent mesh-sre-agent target-cluster-agent}; do
    kubectl --context "$CTX" get agent "$a" -n "$NS" >/dev/null 2>&1 || { bad "Agent $a missing"; continue; }
    d="$a-web-endpoint-server"
    avail=$(kubectl --context "$CTX" get deploy "$d" -n "$NS" -o jsonpath='{.status.availableReplicas}' 2>/dev/null)
    [[ "${avail:-0}" -ge 1 ]] && ok "$d available" || bad "$d not available"
    rs=$(kubectl --context "$CTX" get pods -n "$NS" -l "sympozium.ai/instance=$a,sympozium.ai/component=agent-server" \
         -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.restartCount}{"\n"}{end}{end}' 2>/dev/null | sort -n | tail -1)
    [[ "${rs:-0}" -le 3 ]] && ok "$a serving pod restarts=${rs:-0}" || bad "$a serving pod restarts=$rs (crash loop? see CLAUDE.md 'exit 2, zero log output')"
done

bash "$DIR/../scripts/check-model-consistency.sh" >/dev/null && ok "all runtime paths name $AGENT_MODEL" || bad "model drift (run scripts/check-model-consistency.sh)"
curl -sf --max-time 5 "$OLLAMA_URL/api/show" -d "{\"model\":\"$AGENT_MODEL\"}" >/dev/null && ok "Ollama has $AGENT_MODEL" || bad "Ollama at $OLLAMA_URL lacks $AGENT_MODEL"
n=$(curl -sf "$OLLAMA_URL/api/ps" | python3 -c 'import sys,json;print(len(json.load(sys.stdin).get("models",[])))' 2>/dev/null)
[[ "${n:-0}" -le 1 ]] && ok "resident models: ${n:-0}" || bad "$n models resident - the 6 GB GPU holds one (see snippets/host-ollama/ollama-override.conf)"

if [[ "${VERIFY_SKIP_GOLDEN:-}" != "1" ]]; then
    # VERIFY_GOLDEN_ATTEMPTS: single-round attempts, stop at the first pass. One
    # pass proves the platform path (real tool call, true answer); a 7B model
    # misses some rounds on its own, and a gate that flips on one sample would
    # roll prod back for nothing (staging/promote.sh uses 3).
    attempts="${VERIFY_GOLDEN_ATTEMPTS:-1}"; gpass=0; : > /tmp/sympozium-verify-golden.log
    for i in $(seq 1 "$attempts"); do
        if bash "$DIR/golden/run.sh" --cases c2-nodes --rounds 1 >>/tmp/sympozium-verify-golden.log 2>&1; then gpass=$i; break; fi
    done
    (( gpass )) && ok "golden c2-nodes: real tool call + correct answer (attempt $gpass/$attempts)" \
        || bad "golden c2-nodes failed $attempts/$attempts attempts (a single failure can be the model, not the platform: see /tmp/sympozium-verify-golden.log and run make sympozium-golden)"
fi
exit $fail
