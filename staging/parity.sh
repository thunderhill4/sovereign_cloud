#!/usr/bin/env bash
# Proves the replica matches prod before anything is changed on it.
#
#   staging/parity.sh [prod-snapshot-dir]     (default: snapshots/prod-latest)
#
# Snapshots staging, maps its addresses back to prod's (172.30.0.1 -> 172.18.0.1,
# 172.30.255.x -> 172.18.255.x), and compares every leaf value. A difference is
# allowed only if a pattern in parity-ignore.txt matches its path; anything
# else fails (exit 1). Read-only on both clusters.
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

PROD_SNAP="${1:-$SNAP_DIR/prod-latest}"
[[ -f "$PROD_SNAP/state.json" ]] || die "no prod snapshot at $PROD_SNAP (run make staging-replicate)"
STG_SNAP="$SNAP_DIR/$(date +%Y%m%d-%H%M%S)-staging"
bash "$STAGING_DIR/snapshot.sh" "$STG_CONTEXT" "$STG_SNAP" >/dev/null

python3 - "$PROD_SNAP/state.json" "$STG_SNAP/state.json" "$STAGING_DIR/parity-ignore.txt" \
          "$STG_GATEWAY" "$STG_LB_PREFIX" <<'PY'
import fnmatch, json, sys

prod_f, stg_f, ignore_f, stg_gw, stg_lb = sys.argv[1:6]

def load(path, remap):
    text = open(path).read()
    if remap:
        text = text.replace(stg_gw, "172.18.0.1").replace(stg_lb + ".", "172.18.255.")
    s = json.loads(text)
    s.pop("_meta", None)
    return s

def flat(o, path=""):
    if isinstance(o, dict):
        out = {}
        for k, v in o.items():
            out.update(flat(v, f"{path}/{k}"))
        return out or {path: "{}"}
    if isinstance(o, list):
        if all(not isinstance(x, (dict, list)) for x in o):
            return {f"{path}[{x}]": "present" for x in o} or {path: "[]"}
        out = {}
        for i, v in enumerate(o):
            out.update(flat(v, f"{path}[{i}]"))
        return out or {path: "[]"}
    return {path: json.dumps(o)}

rules = []
for line in open(ignore_f):
    line = line.split("#", 1)[0].strip()
    if line:
        rules.append(line.replace("[", "[[]"))  # brackets are literal in paths

prod, stg = flat(load(prod_f, False)), flat(load(stg_f, True))
diffs = []
for p in sorted(set(prod) | set(stg)):
    a, b = prod.get(p), stg.get(p)
    if a != b:
        diffs.append((p, a, b))

allowed = [d for d in diffs if any(fnmatch.fnmatchcase(d[0], r) for r in rules)]
unexpected = [d for d in diffs if d not in allowed]
used = {r for r in rules if any(fnmatch.fnmatchcase(d[0], r) for d in diffs)}

print(f"parity: {len(prod)} prod leaves, {len(stg)} staging leaves, "
      f"{len(diffs)} differences ({len(allowed)} allowed by parity-ignore.txt)")
for r in rules:
    if r not in used:
        print(f"  note: ignore rule no longer matches anything: {r.replace('[[]', '[')}")
if unexpected:
    print(f"UNEXPECTED ({len(unexpected)}):")
    for p, a, b in unexpected[:60]:
        print(f"  {p}\n      prod:    {a if a is not None else '(absent)'}\n      staging: {b if b is not None else '(absent)'}")
    if len(unexpected) > 60:
        print(f"  ... {len(unexpected) - 60} more")
    sys.exit(1)
print("PARITY OK: the replica matches prod except for the allowed differences.")
PY
