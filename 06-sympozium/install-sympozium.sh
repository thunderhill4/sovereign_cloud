#!/usr/bin/env bash
# Installs Sympozium (AI agent control plane) and its agents on cluster2.
#
# Prerequisites: kubectl context pointing at cluster2, helm, internet access.
# Safe to re-run: every step is idempotent. Does NOT upgrade an existing release
# (see UPGRADE-NOTES.md).
#
# Env overrides: KUBE_CONTEXT, NODE_CONTAINER, KUSTOMIZE_DIR, VALUES_FILE, INSTALL_TARGET_AGENT,
#                SYMPOZIUM_NAMESPACE, CERT_MANAGER_VERSION, SYMPOZIUM_CHART_VERSION,
#                LLM_API_KEY, TARGET_KUBECONFIG
# KUBE_CONTEXT defaults to the current context and is exported, so every child
# script acts on the same cluster. NODE_CONTAINER (the Kind node the docker-exec
# fixes touch) must be a node of that context, or the script refuses to start.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SYMPOZIUM_NS="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
CERT_MANAGER_VERSION="${CERT_MANAGER_VERSION:-v1.21.3}"
# Pinned to the version these manifests/labs are verified against. Upgrade
# history and procedure: UPGRADE-NOTES.md. verify-sympozium.sh parses this
# line with sed; keep its shape.
SYMPOZIUM_CHART_VERSION="${SYMPOZIUM_CHART_VERSION:-0.12.2}"
# Ollama needs no auth; Sympozium only requires the Secret to exist and be
# non-empty. Local endpoint only (Architecture Constraint 1).
LLM_API_KEY="${LLM_API_KEY:-ollama-dummy-key}"
TARGET_KUBECONFIG="${TARGET_KUBECONFIG:-$SCRIPT_DIR/../target-cluster-kubeconfig}"
INSTALL_TARGET_AGENT="${INSTALL_TARGET_AGENT:-1}"
KUSTOMIZE_DIR="${KUSTOMIZE_DIR:-$SCRIPT_DIR}"
# The staging replica installs with prod's live `helm get values`, not this repo's.
VALUES_FILE="${VALUES_FILE:-$SCRIPT_DIR/values.yaml}"
KUBE_CONTEXT="${KUBE_CONTEXT:-$(kubectl config current-context)}"
NODE_CONTAINER="${NODE_CONTAINER:-cluster2-control-plane}"
export KUBE_CONTEXT KIND_NODE="$NODE_CONTAINER"

k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
h() { helm --kube-context "$KUBE_CONTEXT" "$@"; }

# Agents in the kustomize bundle (kustomization.yaml).
CORE_AGENTS=(cluster2-agent mesh-sre-agent)
# 0.11.0+: an Agent may not share a key Secret with another Agent (the admission
# webhook refuses the serving run). cluster2-agent keeps llm-credentials; these
# get their own copy of the same key.
SEPARATE_KEY_AGENTS=(mesh-sre-agent target-cluster-agent incident-responder cost-analyzer)

TOTAL_STEPS=8
STEP=0
step() {
    STEP=$((STEP + 1))
    echo ""
    echo "== ${STEP}/${TOTAL_STEPS} $* =="
}

# apply_secret <name> <create-secret args...>: create-or-update a generic Secret.
apply_secret() {
    local name="$1"; shift
    k create secret generic "$name" "$@" -n "$SYMPOZIUM_NS" \
        --dry-run=client -o yaml | k apply -f -
}

# fix_rootfs <agent...>: patch each agent's serving Deployment (waits for it).
fix_rootfs() {
    local deploys=()
    local a
    for a in "$@"; do deploys+=("${a}-web-endpoint-server"); done
    bash "$SCRIPT_DIR/fix-web-proxy-rootfs.sh" "${deploys[@]}"
}

install_cert_manager() {
    step "Installing cert-manager (${CERT_MANAGER_VERSION})"
    if k get deployment cert-manager -n cert-manager &>/dev/null; then
        echo "cert-manager already installed, skipping."
        return
    fi
    k apply -f "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml"
    echo "Waiting for cert-manager pods to be Ready..."
    k wait --for=condition=Available --timeout=180s \
        -n cert-manager deployment/cert-manager \
        deployment/cert-manager-cainjector \
        deployment/cert-manager-webhook
}

# Re-applies the pinned chart over a failed install, once the chart's own
# webhook is serving. Same version only: this is a repair, never an upgrade.
reapply_chart() {
    k -n "$SYMPOZIUM_NS" rollout status deploy/sympozium-webhook --timeout=300s
    h upgrade sympozium sympozium/sympozium \
        --version "$SYMPOZIUM_CHART_VERSION" \
        -n "$SYMPOZIUM_NS" -f "$VALUES_FILE" \
        --server-side=true --force-conflicts --timeout 12m
}

install_chart() {
    step "Installing Sympozium Helm chart (${SYMPOZIUM_CHART_VERSION})"
    h repo add sympozium https://deploy.sympozium.ai/charts 2>/dev/null || true
    h repo update sympozium

    # No --wait: it polls every MCPServer's status and never finishes on the
    # deliberately Suspended `postgres` one (UPGRADE-NOTES.md).
    if ! h status sympozium -n "$SYMPOZIUM_NS" &>/dev/null; then
        if h install sympozium sympozium/sympozium \
            --version "$SYMPOZIUM_CHART_VERSION" \
            -n "$SYMPOZIUM_NS" --create-namespace \
            -f "$VALUES_FILE" \
            --timeout 5m; then
            return
        fi
        # Admission race: the chart applies its SkillPacks before its own
        # validating webhook serves. Helm 4 fails the whole install on it
        # (Helm 3 left a "deployed" release with SkillPacks missing).
        echo "First install failed (expected: SkillPack webhook race); re-applying once the webhook serves."
        reapply_chart
        return
    fi
    if [[ "$(h status sympozium -n "$SYMPOZIUM_NS" -o json | python3 -c 'import sys,json;print(json.load(sys.stdin)["info"]["status"])')" == "failed" ]]; then
        echo "Release 'sympozium' exists but its last revision failed; re-applying ${SYMPOZIUM_CHART_VERSION}."
        reapply_chart
        return
    fi

    # The controller mutates its own built-in SkillPacks after install, so a
    # plain helm upgrade conflicts: only install when the release is absent.
    local current
    current="$(h list -n "$SYMPOZIUM_NS" -f '^sympozium$' -o json 2>/dev/null \
               | sed -n 's/.*"chart":"sympozium-\([^"]*\)".*/\1/p')"
    echo "Helm release 'sympozium' already exists (chart ${current:-unknown}), skipping install."
    if [[ -n "$current" && "$current" != "$SYMPOZIUM_CHART_VERSION" ]]; then
        cat <<EOF

  WARNING: installed chart ${current} != pinned ${SYMPOZIUM_CHART_VERSION}.
  This script does NOT upgrade in place. Apply the CRDs first, then upgrade
  server-side:

    helm template sympozium-crds sympozium/sympozium-crds \\
      --version $SYMPOZIUM_CHART_VERSION | kubectl apply --server-side --force-conflicts -f -
    helm upgrade sympozium sympozium/sympozium --version $SYMPOZIUM_CHART_VERSION \\
      -n $SYMPOZIUM_NS -f $SCRIPT_DIR/values.yaml \\
      --server-side=true --force-conflicts --timeout 12m

  Then run the post-upgrade fixes. Details: $SCRIPT_DIR/UPGRADE-NOTES.md

EOF
    fi
}

run_post_install_fixes() {
    step "Ensuring built-in SkillPacks (helm install can silently drop some)"
    bash "$SCRIPT_DIR/fix-missing-builtin-skillpacks.sh"

    step "Fixing node-probe loopback (Ollama runs on the Docker host, not in-cluster)"
    # One-shot immediate fix; the kustomize bundle also installs
    # node-probe-loopback-ds.yaml, which keeps the rule re-applied after restarts.
    bash "$SCRIPT_DIR/fix-node-probe-loopback.sh" "$NODE_CONTAINER"

    step "Injecting nvidia-smi shim into llmfit-daemon (GPU otherwise reported as AMD)"
    bash "$SCRIPT_DIR/fix-llmfit-nvidia-smi.sh" "$NODE_CONTAINER"
}

create_llm_secrets() {
    step "Creating LLM credentials Secrets"
    apply_secret llm-credentials --from-literal=apiKey="$LLM_API_KEY"
    local agent
    for agent in "${SEPARATE_KEY_AGENTS[@]}"; do
        apply_secret "${agent}-llm-credentials" --from-literal=apiKey="$LLM_API_KEY"
    done
}

apply_core_bundle() {
    step "Applying core bundle (policies + ${CORE_AGENTS[*]})"
    k apply -k "$KUSTOMIZE_DIR"
    fix_rootfs "${CORE_AGENTS[@]}"

    # skills-webhook retired: since 0.10.47 the apiserver copies an Agent's
    # spec.skills onto the runs it creates, so the webhook only no-ops. Remove a
    # previously deployed one so nothing sits in the AgentRun admission path.
    if [[ -f "$SCRIPT_DIR/skills-webhook/deploy.yaml" ]]; then
        k delete -f "$SCRIPT_DIR/skills-webhook/deploy.yaml" --ignore-not-found >/dev/null 2>&1 || true
    fi
    k delete mutatingwebhookconfiguration agentrun-skills-injector --ignore-not-found >/dev/null 2>&1 || true
}

apply_target_agent() {
    # target-cluster-agent mounts the target-cluster kubeconfig Secret; applying
    # the Agent before that Secret exists leaves its pod stuck on the mount.
    if [[ "$INSTALL_TARGET_AGENT" != "1" ]]; then
        step "Applying target-cluster-agent: SKIPPED (INSTALL_TARGET_AGENT=$INSTALL_TARGET_AGENT)"
        return
    fi
    if [[ ! -f "$TARGET_KUBECONFIG" ]]; then
        step "Applying target-cluster-agent: SKIPPED"
        echo "WARNING: $TARGET_KUBECONFIG not found — target-cluster-agent NOT applied."
        echo "After running 'make verify' to generate target-cluster-kubeconfig, re-run this script."
        return
    fi
    step "Applying target-cluster-agent (kubeconfig found at $TARGET_KUBECONFIG)"
    apply_secret target-cluster-kubeconfig --from-file=kubeconfig="$TARGET_KUBECONFIG"
    k apply -f "$SCRIPT_DIR/target-cluster-agent.yaml"
    fix_rootfs target-cluster-agent
}

print_next_steps() {
    cat <<'EOF'

Sympozium installed. Next steps:
  1. ./sympozium-lb-setup.sh        # expose served agents via MetalLB
  2. make sympozium-warm            # load the agent model (model.env)
  3. make sympozium-verify          # deterministic check + one golden case
  4. make ui                         # launch the UI
EOF
}

# Refuse before touching anything if the docker-exec fixes would hit a node
# that is not part of the cluster being installed (e.g. staging run, prod node).
check_target() {
    echo "Target context: $KUBE_CONTEXT (node container: $NODE_CONTAINER)"
    if ! k get node "$NODE_CONTAINER" &>/dev/null; then
        echo "ERROR: node '$NODE_CONTAINER' is not a node of context '$KUBE_CONTEXT'." >&2
        echo "       Set NODE_CONTAINER to one of: $(k get nodes -o name 2>/dev/null | sed 's|node/||' | tr '\n' ' ')" >&2
        exit 1
    fi
}

main() {
    check_target
    install_cert_manager
    install_chart
    run_post_install_fixes
    create_llm_secrets
    apply_core_bundle
    apply_target_agent
    print_next_steps
}

main "$@"
