#!/usr/bin/env bash
# Switch every agent to one model: model.env + the three Agent CRs.
# Usage: bash 06-sympozium/set-agent-model.sh qwen2.5-8k:7b
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NEW="${1:?usage: set-agent-model.sh <ollama-model-tag>}"
OLLAMA_URL="${OLLAMA_URL:-http://172.18.0.1:11434}"
if ! curl -sf --max-time 10 "${OLLAMA_URL}/api/show" -d "{\"model\":\"${NEW}\"}" >/dev/null; then
    echo "ERROR: '${NEW}' is not present in Ollama at ${OLLAMA_URL} (run: make sympozium-models)" >&2; exit 1
fi
sed -i -E "s|^AGENT_MODEL=.*|AGENT_MODEL=\"${NEW}\"|" "$DIR/model.env"
for f in cluster2-agent.yaml mesh-sre-agent.yaml target-cluster-agent.yaml; do
    # only the 6-space-indented `model:` under spec.agents.default
    sed -i -E "s|^(      model: ).*|\1${NEW}|" "$DIR/$f"
done
sed -i -E "s|^(  model: ).*|\1${NEW}|" "$DIR/values.yaml"
bash "$DIR/../scripts/check-model-consistency.sh"
echo "Now apply:  kubectl apply -k 06-sympozium/ && kubectl apply -f 06-sympozium/target-cluster-agent.yaml"
echo "Then:       make sympozium-verify"
