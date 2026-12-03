#!/usr/bin/env bash
# Rebuilds prod's agent layer on the staging replica, at prod's CURRENT versions
# (read from a fresh snapshot, not from the repo's pins, which can lag: on
# 2026-11-27 prod ran cert-manager v1.21.1 / MetalLB v0.14.9 while the repo
# pinned v1.21.3 / v0.16.1). Then runs the parity check.
#
# Reads prod (snapshot + the llm-credentials value); writes only to staging.
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"
assert_not_prod "$STG_CONTEXT"
kubectl --context "$STG_CONTEXT" get node "$STG_NODE" >/dev/null 2>&1 || die "staging cluster missing: make staging-up"

say "1/5 Snapshot prod ($PROD_CONTEXT, read-only)"
TS="$(date +%Y%m%d-%H%M%S)"
PROD_SNAP="$SNAP_DIR/$TS-prod"
bash "$STAGING_DIR/snapshot.sh" "$PROD_CONTEXT" "$PROD_SNAP"
ln -sfn "$TS-prod" "$SNAP_DIR/prod-latest"

read -r CHART CM_VER < <(python3 - "$PROD_SNAP/state.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
img = s["versions"]["images"].get("cert-manager/deployments/cert-manager/cert-manager-controller", "")
print(s["versions"]["sympozium_chart"] or "", img.rsplit(":", 1)[-1] if img else "")
PY
)
[[ -n "$CHART" && -n "$CM_VER" ]] || die "could not read chart / cert-manager version from $PROD_SNAP"
echo "prod runs: Sympozium chart $CHART, cert-manager $CM_VER"

# Prod's live Helm values (they can differ from 06-sympozium/values.yaml: on
# 2026-11-27 prod had llm.model=llama3.2 while the repo said qwen2.5:7b). The
# replica must start from what prod runs; the repo's file is part of the change.
helm --kube-context "$PROD_CONTEXT" get values sympozium -n "$SYMPOZIUM_NS" -o yaml > "$PROD_SNAP/helm-values.yaml"

# The only non-git state copied over. Read once, passed by env, never written to disk.
LLM_KEY="$(kubectl --context "$PROD_CONTEXT" -n "$SYMPOZIUM_NS" get secret llm-credentials \
           -o jsonpath='{.data.apiKey}' | base64 -d)"

say "2/5 install-sympozium.sh on $STG_CONTEXT"
KUBE_CONTEXT="$STG_CONTEXT" NODE_CONTAINER="$STG_NODE" \
KUSTOMIZE_DIR="$STAGING_DIR/overlays/sympozium" INSTALL_TARGET_AGENT=0 \
VALUES_FILE="$PROD_SNAP/helm-values.yaml" \
SYMPOZIUM_CHART_VERSION="$CHART" CERT_MANAGER_VERSION="$CM_VER" \
LLM_API_KEY="$LLM_KEY" DOCKER_BRIDGE_GATEWAY="$STG_GATEWAY" \
    bash "$REPO_DIR/06-sympozium/install-sympozium.sh"

say "3/5 Prod's post-install fixes (web-proxy image pin)"
KUBE_CONTEXT="$STG_CONTEXT" KIND_NODE="$STG_NODE" SYMPOZIUM_CHART_VERSION="$CHART" \
    bash "$REPO_DIR/06-sympozium/fix-web-proxy-image.sh"

say "4/5 LoadBalancer IPs ($STG_LB_PREFIX.x)"
KUBE_CONTEXT="$STG_CONTEXT" LB_IP_PREFIX="$STG_LB_PREFIX" bash "$REPO_DIR/sympozium-lb-setup.sh"

say "5/5 Parity"
bash "$STAGING_DIR/parity.sh"
