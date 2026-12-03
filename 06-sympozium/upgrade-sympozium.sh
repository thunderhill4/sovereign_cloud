#!/usr/bin/env bash
# Upgrades an existing Sympozium release in place: the procedure from
# UPGRADE-NOTES.md as one script, so a staging rehearsal and the production
# upgrade run exactly the same steps (staging/apply-change.sh calls this).
#
#   KUBE_CONTEXT=<ctx> TARGET_VERSION=<x.y.z> [KIND_NODE=<node>] [LB_IP_PREFIX=..] \
#     bash 06-sympozium/upgrade-sympozium.sh
#
# Both KUBE_CONTEXT and TARGET_VERSION are required: no current-context fallback.
# Steps:
#   1. CRD guard: render the target sympozium-crds chart and compare it with the
#      CRDs in the cluster. A removed served version, a removed field or a changed
#      field type is refused unless ALLOW_CRD_CHANGE=1, because `helm rollback`
#      never rolls CRDs back. Additions are fine.
#   2. Apply the CRDs server-side (Helm never upgrades crds/).
#   3. helm upgrade --server-side=true --force-conflicts, WITHOUT --wait (it
#      always times out on the deliberately Suspended `postgres` MCPServer).
#   4. Post-upgrade checklist: fix-web-proxy-image.sh (re-pins the sidecar,
#      regenerates serving runs, rootfs fix, waits), fix-missing-builtin-skillpacks.sh,
#      sympozium-lb-setup.sh (regenerated Services come back as ClusterIP).
#   5. Per-run identity: the Group-bound RBAC still covers a sympozium-run-* SA.
# Exit 0 only if every step succeeded. It does not judge health: run
# verify-sympozium.sh afterwards (staging/verify.sh and staging/promote.sh do).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KUBE_CONTEXT="${KUBE_CONTEXT:?set KUBE_CONTEXT (no current-context fallback for upgrades)}"
TARGET_VERSION="${TARGET_VERSION:?set TARGET_VERSION, e.g. 0.12.2}"
NS="${SYMPOZIUM_NAMESPACE:-sympozium-system}"
export KUBE_CONTEXT KIND_NODE="${KIND_NODE:-cluster2-control-plane}"

k() { kubectl --context "$KUBE_CONTEXT" "$@"; }
h() { helm --kube-context "$KUBE_CONTEXT" "$@"; }
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT

echo "Upgrading Sympozium on context ${KUBE_CONTEXT} to ${TARGET_VERSION}"
CURRENT="$(h list -n "$NS" -f '^sympozium$' -o json | sed -n 's/.*"chart":"sympozium-\([^"]*\)".*/\1/p')"
[[ -n "$CURRENT" ]] || { echo "ERROR: no sympozium release in $NS on $KUBE_CONTEXT (use install-sympozium.sh)" >&2; exit 1; }
echo "Current chart: ${CURRENT}"
# Already at the target (e.g. a re-run after a later step failed): skip the chart
# steps, still run the idempotent post-upgrade checklist and identity check.
RESUME=0
[[ "$CURRENT" == "$TARGET_VERSION" ]] && RESUME=1

h repo add sympozium https://deploy.sympozium.ai/charts >/dev/null 2>&1 || true
h repo update sympozium >/dev/null

if [[ $RESUME -eq 1 ]]; then
    echo "Already at ${TARGET_VERSION}: skipping steps 1-3 (CRDs, helm upgrade)."
else

echo ""
echo "== 1/5 CRD guard (${CURRENT} -> ${TARGET_VERSION}) =="
h template sympozium-crds sympozium/sympozium-crds --version "$TARGET_VERSION" > "$WORK/crds.yaml"
k get crds -o json > "$WORK/live.json"
python3 - "$WORK/crds.yaml" "$WORK/live.json" "${ALLOW_CRD_CHANGE:-0}" <<'PY'
import json, sys, yaml

new_docs = [d for d in yaml.safe_load_all(open(sys.argv[1])) if d and d.get("kind") == "CustomResourceDefinition"]
live = {c["metadata"]["name"]: c for c in json.load(open(sys.argv[2]))["items"]}
allow = sys.argv[3] == "1"

def fields(schema, path=""):
    """property path -> type, for every property in an openAPIV3Schema."""
    out = {}
    for name, sub in (schema.get("properties") or {}).items():
        p = f"{path}.{name}"
        out[p] = sub.get("type", "")
        out.update(fields(sub, p))
    if isinstance(schema.get("items"), dict):
        out.update(fields(schema["items"], path + "[]"))
    return out

def versions(crd):
    return {v["name"]: fields((v.get("schema") or {}).get("openAPIV3Schema") or {})
            for v in crd["spec"]["versions"] if v.get("served")}

breaking, added_crds, added_fields = [], [], 0
for crd in new_docs:
    name = crd["metadata"]["name"]
    if name not in live:
        added_crds.append(name)
        continue
    old, new = versions(live[name]), versions(crd)
    for v in old:
        if v not in new:
            breaking.append(f"{name}: served version {v} removed")
            continue
        gone = []  # report a removed subtree once, at its top
        for path, typ in sorted(old[v].items()):
            if path not in new[v]:
                if not any(path.startswith(g + ".") or path.startswith(g + "[]") for g in gone):
                    gone.append(path)
                    breaking.append(f"{name}/{v}: field {path} removed")
            elif new[v][path] != typ:
                breaking.append(f"{name}/{v}: field {path} type {typ} -> {new[v][path]}")
        added_fields += len(set(new[v]) - set(old[v]))

print(f"  {len(new_docs)} CRDs in target; new CRDs: {', '.join(added_crds) or 'none'}; fields added: {added_fields}")
if breaking:
    print(f"  {len(breaking)} breaking CRD change(s) (helm rollback will NOT undo these):")
    for b in breaking[:40]:
        print("    - " + b)
    if not allow:
        sys.exit("  refusing. Review them, then re-run with ALLOW_CRD_CHANGE=1 if acceptable.")
    print("  ALLOW_CRD_CHANGE=1: continuing.")
else:
    print("  additive only: safe to roll the chart back without touching CRDs.")
PY

echo ""
echo "== 2/5 Applying CRDs server-side =="
k apply --server-side --force-conflicts -f "$WORK/crds.yaml" | sed 's/^/  /'

echo ""
echo "== 3/5 helm upgrade (no --wait) =="
h upgrade sympozium sympozium/sympozium --version "$TARGET_VERSION" \
    -n "$NS" -f "$SCRIPT_DIR/values.yaml" \
    --server-side=true --force-conflicts --timeout 12m

fi

echo ""
echo "== 4/5 Post-upgrade checklist =="
SYMPOZIUM_CHART_VERSION="$TARGET_VERSION" bash "$SCRIPT_DIR/fix-web-proxy-image.sh"
bash "$SCRIPT_DIR/fix-missing-builtin-skillpacks.sh"
bash "$SCRIPT_DIR/../sympozium-lb-setup.sh"

echo ""
echo "== 5/5 Per-run identity RBAC =="
# Task pods run as a controller-made sympozium-run-<run> SA (0.10.75+). The repo's
# extra grants (agent-{kubevirt,istio}-rbac.yaml) are bound to the namespace's SA
# Group, so any such name must pass. A raw SubjectAccessReview whose ONLY group
# is that one: `kubectl auth can-i --as` also carries system:authenticated, and
# KubeVirt's own kubevirt.io:default grants VM reads to every authenticated user,
# so on cluster2 can-i said "yes" even without the repo's binding. It also works
# where the CRDs are absent (the staging replica has no KubeVirt / Gateway API).
sar() {  # sar <group> <resource> -> true|false
    k create -o jsonpath='{.status.allowed}' -f - <<EOF
apiVersion: authorization.k8s.io/v1
kind: SubjectAccessReview
spec:
  user: system:serviceaccount:${NS}:sympozium-run-identity-probe
  groups: ["system:serviceaccounts:${NS}"]
  resourceAttributes: {group: "$1", resource: "$2", verb: list}
EOF
}
for gr in kubevirt.io/virtualmachines gateway.networking.k8s.io/gateways; do
    if [[ "$(sar "${gr%%/*}" "${gr##*/}")" == "true" ]]; then
        echo "  ok   a sympozium-run-* SA can list $gr (via the namespace SA group)"
    else
        echo "  FAIL a sympozium-run-* SA cannot list $gr (agent-*-rbac.yaml binding changed?)" >&2
        exit 1
    fi
done
# Negative control: the probe must not pass for everything.
[[ "$(sar "" secrets)" == "false" ]] || { echo "  FAIL negative control: SA group can list secrets" >&2; exit 1; }
echo "  ok   negative control: the SA group alone cannot list secrets"

echo ""
echo "Sympozium on ${KUBE_CONTEXT} is at ${TARGET_VERSION} (was ${CURRENT}). Next: verify-sympozium.sh."
