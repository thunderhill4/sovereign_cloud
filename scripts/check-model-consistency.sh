#!/usr/bin/env bash
# Fails if anything on the runtime path names a model other than AGENT_MODEL.
# Labs and the golden harness are exempt (they compare models on purpose).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
source "$ROOT/06-sympozium/model.env"
bad=0
check() { # file, extracted value
    if [[ "$2" != "$AGENT_MODEL" ]]; then echo "DRIFT  $1: '$2' != AGENT_MODEL '$AGENT_MODEL'"; bad=1; else echo "ok     $1"; fi
}
for f in cluster2-agent.yaml mesh-sre-agent.yaml target-cluster-agent.yaml; do
    check "06-sympozium/$f" "$(sed -n -E 's|^      model: *([^ #]+).*|\1|p' "$ROOT/06-sympozium/$f" | head -1)"
done
check "06-sympozium/values.yaml" "$(sed -n -E 's|^  model: *([^ #]+).*|\1|p' "$ROOT/06-sympozium/values.yaml" | head -1)"
check "07-istio-advanced/act4-ai-gateway/02-inference-pool.yaml" \
      "$(sed -n -E 's|^  modelName: *([^ #]+).*|\1|p' "$ROOT/07-istio-advanced/act4-ai-gateway/02-inference-pool.yaml" | head -1)"
# any other model tag hard-coded on the runtime path
stray=$(grep -rnE '(llama3\.[0-9]|gemma[0-9]?:|qwen[0-9.]+(-[0-9]+k)?:[0-9]+b)' \
        "$ROOT/06-sympozium" "$ROOT/run-ui.sh" "$ROOT/Makefile" "$ROOT/07-istio-advanced/act4-ai-gateway" \
        --include='*.sh' --include='*.yaml' --include='Makefile' --include='run-ui.sh' 2>/dev/null \
        | grep -vE '/labs/|/golden/|model\.env|cost-analyzer|incident-responder' \
        | grep -vE '^[^:]+:[0-9]+:\s*#' | grep -vF "$AGENT_MODEL" || true)
if [[ -n "$stray" ]]; then echo "STRAY model references (not AGENT_MODEL):"; echo "$stray"; bad=1; fi
exit $bad
