#!/usr/bin/env bash
# Read-only capture of a cluster's agent layer, normalized so two clusters (or
# one cluster at two moments) can be compared.
#
#   staging/snapshot.sh <context> <out-dir>
#
# Writes <out-dir>/state.json and <out-dir>/fingerprint (sha256 of everything
# except the "_meta" section). Never writes to the cluster: only get/list/helm get.
#
# What is captured (and therefore what "parity" and "prod has not changed" mean):
#   versions  - Sympozium chart, kubelet, and the image of every Deployment /
#               DaemonSet in cert-manager, metallb-system and the Sympozium ns
#   values    - `helm get values` (user-supplied values only)
#   crds      - sympozium.ai CRDs and their served versions
#   objects   - .spec of Agents, SympoziumPolicies, SkillPacks, SympoziumSchedules,
#               MCPServers, NetworkPolicies, and .subsets of Endpoints in the ns
#   secrets   - Secret NAMES in the ns (never data)
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

CTX="${1:?usage: snapshot.sh <context> <out-dir>}"
OUT="${2:?usage: snapshot.sh <context> <out-dir>}"
mkdir -p "$OUT"

python3 - "$CTX" "$SYMPOZIUM_NS" "$OUT" <<'PY'
import hashlib, json, subprocess, sys, datetime

ctx, ns, out = sys.argv[1:4]

def run(*args, ok_fail=False):
    r = subprocess.run(list(args), capture_output=True, text=True)
    if r.returncode != 0:
        if ok_fail:
            return None
        sys.exit(f"snapshot: {' '.join(args)} failed: {r.stderr.strip()}")
    return r.stdout

def kget(*args, ok_fail=True):
    o = run("kubectl", "--context", ctx, "get", *args, "-o", "json", ok_fail=ok_fail)
    return json.loads(o) if o else {"items": []}

def helm(*args):
    return run("helm", "--kube-context", ctx, *args, "-n", ns, ok_fail=True)

state = {}

# versions
rel = json.loads(helm("list", "-f", "^sympozium$", "-o", "json") or "[]")
chart = rel[0]["chart"].removeprefix("sympozium-") if rel else None
nodes = kget("nodes")["items"]
images = {}
for namespace in ("cert-manager", "metallb-system", ns):
    for kind in ("deployments", "daemonsets"):
        for o in kget(kind, "-n", namespace)["items"]:
            for c in o["spec"]["template"]["spec"]["containers"]:
                images[f"{namespace}/{kind}/{o['metadata']['name']}/{c['name']}"] = c["image"]
state["versions"] = {
    "sympozium_chart": chart,
    "kubelet": sorted({n["status"]["nodeInfo"]["kubeletVersion"] for n in nodes}),
    "images": images,
}

# values
vals = helm("get", "values", "sympozium", "-o", "json")
state["values"] = json.loads(vals) if vals and vals.strip() != "null" else {}

# crds
crds = {}
for c in kget("crds")["items"]:
    if c["spec"]["group"] == "sympozium.ai":
        crds[c["metadata"]["name"]] = sorted(v["name"] for v in c["spec"]["versions"] if v.get("served"))
state["crds"] = crds

# objects
objects = {}
for kind in ("agents.sympozium.ai", "sympoziumpolicies.sympozium.ai", "skillpacks.sympozium.ai",
             "sympoziumschedules.sympozium.ai", "mcpservers.sympozium.ai", "networkpolicies"):
    for o in kget(kind, "-n", ns)["items"]:
        objects[f"{kind.split('.')[0]}/{o['metadata']['name']}"] = o.get("spec", {})
for o in kget("endpoints", "-n", ns)["items"]:
    if o["metadata"]["name"] == "host-ollama":
        objects["endpoints/host-ollama"] = o.get("subsets", [])
state["objects"] = objects

# secret names only
state["secrets"] = sorted(o["metadata"]["name"] for o in kget("secrets", "-n", ns)["items"])

body = json.dumps(state, sort_keys=True, indent=1)
fp = hashlib.sha256(body.encode()).hexdigest()
state["_meta"] = {
    "context": ctx,
    "taken": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "helm_revision": rel[0]["revision"] if rel else None,
    "fingerprint": fp,
}
with open(f"{out}/state.json", "w") as f:
    json.dump(state, f, sort_keys=True, indent=1)
with open(f"{out}/fingerprint", "w") as f:
    f.write(fp + "\n")
print(f"snapshot of {ctx}: chart {chart}, {len(objects)} objects, fingerprint {fp[:12]} -> {out}")
PY
