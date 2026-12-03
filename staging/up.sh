#!/usr/bin/env bash
# Creates the staging replica's empty cluster: an isolated docker network, a
# Kind cluster on it using prod's exact node image, and MetalLB at prod's
# version with the staging pool. Idempotent. Reads prod; never writes to it.
#
# Isolation is checked, not assumed: prod's LoadBalancer allocations and its
# view of the `kind` network are recorded before and compared after.
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

for bin in docker kind kubectl helm python3; do
    command -v "$bin" >/dev/null || die "$bin not found"
done
kubectl --context "$PROD_CONTEXT" get --raw /readyz >/dev/null || die "prod context $PROD_CONTEXT not reachable"

prod_lb() {  # namespace/name=ip for every LoadBalancer Service on prod
    kubectl --context "$PROD_CONTEXT" get svc -A -o jsonpath='{range .items[?(@.spec.type=="LoadBalancer")]}{.metadata.namespace}/{.metadata.name}={.status.loadBalancer.ingress[0].ip}{"\n"}{end}' | sort
}
kind_net() {  # containers on prod's network and their IPs
    docker network inspect kind -f '{{range .Containers}}{{.Name}}={{.IPv4Address}}{{"\n"}}{{end}}' | sort
}
BEFORE_LB="$(prod_lb)"; BEFORE_NET="$(kind_net)"

say "1/4 Docker network $STG_NETWORK ($STG_SUBNET)"
if docker network inspect "$STG_NETWORK" >/dev/null 2>&1; then
    got="$(docker network inspect "$STG_NETWORK" -f '{{(index .IPAM.Config 0).Subnet}}')"
    [[ "$got" == "$STG_SUBNET" ]] || die "$STG_NETWORK exists with subnet $got, expected $STG_SUBNET"
    echo "exists."
else
    docker network create "$STG_NETWORK" --driver bridge \
        --subnet "$STG_SUBNET" --gateway "$STG_GATEWAY" \
        -o com.docker.network.bridge.enable_ip_masquerade=true >/dev/null
    echo "created."
fi

say "2/4 Kind cluster $STG_NAME"
NODE_IMAGE="$(docker inspect "$PROD_NODE" -f '{{.Config.Image}}')"
if kind get clusters 2>/dev/null | grep -qx "$STG_NAME"; then
    echo "exists."
else
    # kind switches current-context to the new cluster; put the user's back so a
    # later plain `kubectl`/`make` does not silently target staging (or vice versa).
    PREV_CTX="$(kubectl config current-context 2>/dev/null || true)"
    echo "node image (same as $PROD_NODE): $NODE_IMAGE"
    KIND_EXPERIMENTAL_DOCKER_NETWORK="$STG_NETWORK" \
        kind create cluster --name "$STG_NAME" --image "$NODE_IMAGE" --wait 180s
    [[ -n "$PREV_CTX" ]] && kubectl config use-context "$PREV_CTX" >/dev/null
fi
got_net="$(docker inspect "$STG_NODE" -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}')"
[[ "$got_net" == "$STG_NETWORK " ]] || die "$STG_NODE is on networks '$got_net', expected only $STG_NETWORK"

say "3/4 Host Ollama reachable from the replica ($STG_GATEWAY:11434)"
docker exec "$STG_NODE" curl -sf --max-time 5 "http://$STG_GATEWAY:11434/api/tags" >/dev/null \
    || die "Ollama not reachable from $STG_NODE at $STG_GATEWAY:11434 (bound to 0.0.0.0? host firewall?)"
echo "ok."

say "4/4 MetalLB (prod's version) with pool $STG_LB_POOL"
MLB_VER="$(kubectl --context "$PROD_CONTEXT" -n metallb-system get deploy controller \
           -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://')"
[[ -n "$MLB_VER" ]] || die "could not read prod's MetalLB version"
echo "MetalLB $MLB_VER"
kubectl --context "$STG_CONTEXT" apply -f \
    "https://raw.githubusercontent.com/metallb/metallb/${MLB_VER}/config/manifests/metallb-native.yaml" >/dev/null
kubectl --context "$STG_CONTEXT" -n metallb-system wait --for=condition=ready pod \
    -l app=metallb --timeout=180s >/dev/null
kubectl --context "$STG_CONTEXT" apply -f - <<EOF
apiVersion: metallb.io/v1beta1
kind: IPAddressPool
metadata: {name: staging-pool, namespace: metallb-system}
spec: {addresses: ["$STG_LB_POOL"]}
---
apiVersion: metallb.io/v1beta1
kind: L2Advertisement
metadata: {name: staging-l2, namespace: metallb-system}
spec: {ipAddressPools: [staging-pool]}
EOF

say "Isolation check"
AFTER_LB="$(prod_lb)"; AFTER_NET="$(kind_net)"
[[ "$BEFORE_LB" == "$AFTER_LB" ]] || { diff <(echo "$BEFORE_LB") <(echo "$AFTER_LB"); die "prod LoadBalancer IPs changed"; }
[[ "$BEFORE_NET" == "$AFTER_NET" ]] || { diff <(echo "$BEFORE_NET") <(echo "$AFTER_NET"); die "prod's kind network changed"; }
echo "prod LoadBalancer IPs ($(echo "$AFTER_LB" | grep -c .)) and the kind network unchanged."
echo ""
echo "Staging cluster ready: context $STG_CONTEXT. Next: make staging-replicate"
