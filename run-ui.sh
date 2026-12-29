#!/usr/bin/env bash
set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UI_DIR="$SCRIPT_DIR/ui"

# Start any stopped Kind clusters (e.g. after scripts/stop-kind-clusters.sh or a
# host reboot) and wait for their API servers. Export START_KIND=0 to skip.
# Only restarts existing node containers; it never creates a cluster.
if [[ "${START_KIND:-1}" != "0" ]]; then
    mapfile -t _kind_stopped < <(docker ps -aq --filter label=io.x-k8s.kind.cluster --filter status=exited --filter status=created 2>/dev/null || true)
    if [[ ${#_kind_stopped[@]} -gt 0 ]]; then
        echo "Starting ${#_kind_stopped[@]} stopped Kind node container(s)..."
        docker start "${_kind_stopped[@]}" >/dev/null
    fi
    mapfile -t _kind_clusters < <(kind get clusters 2>/dev/null | grep -v '^No kind clusters' || true)
    for _c in "${_kind_clusters[@]}"; do
        _ready=""
        for _ in $(seq 1 60); do
            if kubectl --context "kind-${_c}" get --raw /readyz >/dev/null 2>&1; then _ready=1; break; fi
            sleep 2
        done
        if [[ -n "$_ready" ]]; then
            echo "Kind cluster ${_c}: API ready"
        else
            echo "WARNING: Kind cluster ${_c} API not ready after 120s"
        fi
    done
    # A restart can move the registry's kind-network IP; re-sync containerd's mapping.
    if [[ ${#_kind_stopped[@]} -gt 0 && -x "$SCRIPT_DIR/scripts/fix-registry-hosts.sh" ]]; then
        "$SCRIPT_DIR/scripts/fix-registry-hosts.sh" >/dev/null 2>&1 || echo "WARNING: fix-registry-hosts.sh failed; run 'make registry-fix'"
    fi
fi

SYMPOZIUM_NAMESPACE="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
SYMPOZIUM_DEFAULT_AGENT="${SYMPOZIUM_DEFAULT_AGENT:-cluster2-agent}"

# MetalLB LoadBalancer IPs for Sympozium serving-mode Services (see sympozium-lb-setup.sh)
SYMPOZIUM_AGENT_URL="${SYMPOZIUM_AGENT_URL:-http://172.18.255.213:8080/}"
SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT="${SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT:-http://172.18.255.214:8080/}"
SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT="${SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT:-http://172.18.255.222:8080/}"
# Upstream for the backend's de-branding console proxy (served on :8081,
# embedded in the AI tab). Server-side only — needs to be reachable from the
# backend process, not the browser.
SYMPOZIUM_DASHBOARD_URL="${SYMPOZIUM_DASHBOARD_URL:-http://172.18.255.212:8080}"
SYMPOZIUM_API_TOKEN="${SYMPOZIUM_API_TOKEN:-}"
if [[ -z "$SYMPOZIUM_API_TOKEN" ]]; then
    SYMPOZIUM_API_TOKEN="$(kubectl --context kind-cluster2 get secret -n "$SYMPOZIUM_NAMESPACE" "${SYMPOZIUM_DEFAULT_AGENT}-web-proxy-key" -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d || true)"
    if [[ -n "$SYMPOZIUM_API_TOKEN" ]]; then
        echo "Loaded SYMPOZIUM_API_TOKEN from secret ${SYMPOZIUM_DEFAULT_AGENT}-web-proxy-key"
    else
        echo "WARNING: could not fetch ${SYMPOZIUM_DEFAULT_AGENT}-web-proxy-key — agent calls will likely 401"
    fi
fi

SECURITY_AGENT_URL="${SECURITY_AGENT_URL:-http://localhost:8082}"

# Pre-model guard (ui/backend/handlers/guard.go). Opt-in: RUN_LAYA_GUARD=1 starts
# laya-serve from LAYA_ENV on loopback and points the backend at it. Or set
# LAYA_URL yourself to use an already-running laya-serve. Unset = guard off.
LAYA_ENV="${LAYA_ENV:-$HOME/laya-env}"
LAYA_PORT="${LAYA_PORT:-8095}"
LAYA_BLOCK_THRESHOLD="${LAYA_BLOCK_THRESHOLD:-0.6}"
if [[ "${RUN_LAYA_GUARD:-}" == "1" ]]; then
    LAYA_URL="${LAYA_URL:-http://127.0.0.1:${LAYA_PORT}}"
    LAYA_API_KEY="${LAYA_API_KEY:-$(head -c 24 /dev/urandom | base64 | tr -d '/+=')}"
fi
LAYA_URL="${LAYA_URL:-}"
LAYA_API_KEY="${LAYA_API_KEY:-}"

# Local container registry.
#
# REGISTRY_ALIAS is the fixed name image references use (and what the UI shows).
# REGISTRY_URL is where the backend actually dials — they are NOT the same.
# 172.18.0.2 is an alias docker assigns to whichever container joined the kind
# network first (usually a kind node); the registry's own IP drifts. Image pulls
# survive that via scripts/fix-registry-hosts.sh writing containerd's certs.d,
# but that mapping is containerd-only — a plain HTTP client gets connection
# refused. Hence the split.
#
# The backend runs on the host here, so prefer the registry's published port on
# localhost (stable across IP drift); fall back to its live kind-network IP.
REGISTRY_ALIAS="${REGISTRY_ALIAS:-172.18.0.2:5000}"
if [[ -z "${REGISTRY_URL:-}" ]]; then
    if curl -sf --max-time 3 http://localhost:5000/v2/ >/dev/null 2>&1; then
        REGISTRY_URL="http://localhost:5000"
    else
        _reg_ip="$(docker inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}'                    "${REGISTRY_CONTAINER:-registry}" 2>/dev/null || true)"
        if [[ -n "$_reg_ip" ]]; then
            REGISTRY_URL="http://${_reg_ip}:5000"
        else
            REGISTRY_URL="http://${REGISTRY_ALIAS}"
            echo "WARNING: local registry not reachable — Registry tab will show disconnected"
        fi
    fi
fi
echo "Registry: dialing ${REGISTRY_URL} (displayed as ${REGISTRY_ALIAS})"
export REGISTRY_URL REGISTRY_ALIAS

# Warm pool config for target-cluster pre-deployment.
# On by default (2026-09-30): the backend keeps one standby cluster built in the
# background, so Deploy claims it in ~0.5s instead of building (~25s). Export
# POOL_ENABLED=false to turn it off. An existing unlabeled target-cluster is left
# alone; the pool builds only when no target-cluster exists.
# Standby sizing is controlled by POOL_STANDBY_MANIFEST (point it at a
# lite/parallel variant for smaller standbys) — there is no separate profile knob.
# Default switched 2026-09-18 from target-cluster-parallel.yaml (:latest image,
# still carrying the pre-upgrade k3s v1.31.4 binary per CLAUDE.md) to the warm
# manifest, which matches the on-demand deploy path's default image.
# Target control plane (2026-10-21, docs/sub-60s-cluster-strategy.md §12):
#   hosted (default) — the k3s server is a resident pod on cluster2 (namespace
#                      target-cp) owning 172.18.255.215; builds boot two agent VMs
#                      from the :agent image, both nodes Ready in ~9s.
#   vm               — the legacy VM control plane (target-cluster-warm, ~18s).
# The two cannot run at once: both claim 172.18.255.215. To switch hosted -> vm,
# delete the target cluster, then `kubectl delete ns target-cp`.
export TARGET_CP_MODE="${TARGET_CP_MODE:-hosted}"
if [[ "$TARGET_CP_MODE" == "vm" ]]; then
    _default_manifest=03-target-cluster/target-cluster-warm.yaml
else
    _default_manifest=03-target-cluster/target-cluster-hosted.yaml
fi
export POOL_ENABLED="${POOL_ENABLED:-true}"
export POOL_STANDBY_MANIFEST="${POOL_STANDBY_MANIFEST:-$_default_manifest}"
export POOL_POLL_SECONDS="${POOL_POLL_SECONDS:-5}"
# On-demand mode (default since 2026-10-13): no target cluster while nobody uses
# it. The first access builds one (API answering in under 20s) and it is deleted
# again after POOL_IDLE_TTL without use. "Access" is Deploy, chat to
# target-cluster-agent, or any request through the front door at
# 172.18.255.223:6443, which is where the published target-cluster-kubeconfig
# points. Export POOL_MODE=standby for the old always-built standby.
export POOL_MODE="${POOL_MODE:-ondemand}"
export POOL_IDLE_TTL="${POOL_IDLE_TTL:-1h}"
export TARGET_FRONTDOOR_ADDR="${TARGET_FRONTDOOR_ADDR:-172.18.0.1:16443}"
if [[ "$POOL_MODE" == "ondemand" && "$POOL_ENABLED" != "false" ]]; then
    kubectl --context kind-cluster2 apply -f "$SCRIPT_DIR/ui/k8s/target-frontdoor.yaml" >/dev/null \
        || echo "WARNING: could not apply ui/k8s/target-frontdoor.yaml — kubectl via 172.18.255.223 will not work"
fi
# Hosted mode: start the resident control plane now, so the target API answers
# before any wake. Idempotent; the backend re-ensures it before every build.
# seed-hosted-cp.sh refuses (and this only warns) while a legacy VM-control-plane
# target-cluster holds the VIP.
if [[ "$TARGET_CP_MODE" != "vm" ]]; then
    if ( cd "$SCRIPT_DIR" && ./scripts/seed-hosted-cp.sh >/dev/null \
         && kubectl --context kind-cluster2 apply -k 03-target-cluster/hosted-cp >/dev/null ); then
        echo "Hosted control plane: target-cp/k3s-server on 172.18.255.215"
    else
        echo "WARNING: hosted control plane not started — see scripts/seed-hosted-cp.sh output above"
    fi
fi

cleanup() {
    echo "Shutting down..."
    kill $BACKEND_PID $FRONTEND_PID ${SECURITY_PID:-} ${LAYA_PID:-} 2>/dev/null
    wait $BACKEND_PID $FRONTEND_PID ${SECURITY_PID:-} ${LAYA_PID:-} 2>/dev/null
    echo "Done."
}
trap cleanup EXIT INT TERM

if [[ "${RUN_LAYA_GUARD:-}" == "1" ]]; then
    echo "Starting laya-serve (pre-model guard) on 127.0.0.1:${LAYA_PORT}..."
    HF_HUB_OFFLINE=1 LAYA_HOST=127.0.0.1 LAYA_PORT="$LAYA_PORT" LAYA_MODELS=english \
    LAYA_API_KEY="$LAYA_API_KEY" LAYA_LOG_LEVEL=warning \
    "$LAYA_ENV/bin/laya-serve" &
    LAYA_PID=$!
fi

echo "Starting backend on :8080..."
cd "$UI_DIR/backend"
SYMPOZIUM_NAMESPACE="$SYMPOZIUM_NAMESPACE" \
SYMPOZIUM_DEFAULT_AGENT="$SYMPOZIUM_DEFAULT_AGENT" \
SYMPOZIUM_AGENT_URL="$SYMPOZIUM_AGENT_URL" \
SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT="$SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT" \
SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT="$SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT" \
SYMPOZIUM_API_TOKEN="$SYMPOZIUM_API_TOKEN" \
SYMPOZIUM_DASHBOARD_URL="$SYMPOZIUM_DASHBOARD_URL" \
SECURITY_AGENT_URL="$SECURITY_AGENT_URL" \
LAYA_URL="$LAYA_URL" \
LAYA_API_KEY="$LAYA_API_KEY" \
LAYA_BLOCK_THRESHOLD="$LAYA_BLOCK_THRESHOLD" \
AI_CHAT_TIMEOUT="${AI_CHAT_TIMEOUT:-5m}" \
AGENT_MODEL="${AGENT_MODEL:-$(. "$SCRIPT_DIR/06-sympozium/model.env"; echo "$AGENT_MODEL")}" \
STUDIO_OLLAMA_URL="${STUDIO_OLLAMA_URL:-http://localhost:11434}" \
CLAUDE_DIR="$SCRIPT_DIR" \
go run . &
BACKEND_PID=$!

if [[ "${RUN_SECURITY_AGENT:-}" == "1" ]]; then
  echo "Starting security agent on :8082..."
  cd "$SCRIPT_DIR/ui/security"
  OPA_POLICIES_DIR=./opa/policies \
  OLLAMA_URL="${OLLAMA_URL:-http://localhost:11434}" \
  OLLAMA_MODEL="${OLLAMA_MODEL:-$(. "$SCRIPT_DIR/06-sympozium/model.env"; echo "$AGENT_MODEL")}" \
  go run . &
  SECURITY_PID=$!
  cd "$SCRIPT_DIR"
fi

echo "Starting frontend on :5173..."
cd "$UI_DIR/frontend"
npm run dev -- --host 0.0.0.0 &
FRONTEND_PID=$!

echo ""
echo "UI is running:"
echo "  Frontend:              http://localhost:5173"
echo "  Frontend (host):       http://192.168.1.14:5173"
echo "  Backend:               http://localhost:8080"
echo "  AI console proxy:      http://localhost:8081  (embedded in the AI tab)"
echo "  Sympozium default:     ${SYMPOZIUM_AGENT_URL}  (${SYMPOZIUM_DEFAULT_AGENT})"
echo "  Sympozium target:      ${SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT}  (target-cluster-agent)"
echo "  Sympozium mesh SRE:    ${SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT}  (mesh-sre-agent)"
echo "  Security agent:        ${SECURITY_AGENT_URL}"
echo "  Pre-model guard:       ${LAYA_URL:-off}  (threshold ${LAYA_BLOCK_THRESHOLD})"
echo ""
echo "Press Ctrl+C to stop."

wait
