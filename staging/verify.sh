#!/usr/bin/env bash
# Verifies the rehearsed change on staging and writes the evidence report that
# staging/promote.sh requires.
#
#   staging/verify.sh <change-id>
#
# Report: staging/reports/<change-id>.json  (committed; it is the audit trail)
#   passed, from/to versions, the prod fingerprint the replica was built from,
#   the inputs hash, the commit, and the full verify output.
set -uo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

CHANGE="${1:?usage: verify.sh <change-id>}"
load_change "$CHANGE"
ctx_params "$STG_CONTEXT"
PROD_SNAP="$SNAP_DIR/prod-latest"
[[ -f "$PROD_SNAP/fingerprint" ]] || die "no prod snapshot: run make staging-replicate first"
APPLIED="$SNAP_DIR/applied-$CHANGE"
[[ -f "$APPLIED" ]] || die "$CHANGE was never applied to staging: make staging-change CHANGE=$CHANGE"
[[ "$(cat "$APPLIED")" == "$(inputs_hash "$CHANGE")" ]] \
    || die "inputs changed since staging-change ran; re-run make staging-change CHANGE=$CHANGE (or rebuild staging)"

say "verify-sympozium.sh on $STG_CONTEXT (expects chart $TARGET_VERSION)"
LOG="$(mktemp)"
CLUSTER2_CONTEXT="$STG_CONTEXT" VERIFY_AGENTS="$CTX_AGENTS" EXPECT_CHART="$TARGET_VERSION" VERIFY_GOLDEN_ATTEMPTS=3 \
    bash "$REPO_DIR/06-sympozium/verify-sympozium.sh" 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}

mkdir -p "$REPORT_DIR"
python3 - "$REPORT_DIR/$CHANGE.json" "$CHANGE" "$FROM_VERSION" "$TARGET_VERSION" \
    "$(cat "$PROD_SNAP/fingerprint")" "$(readlink "$PROD_SNAP" || echo prod-latest)" \
    "$(inputs_hash "$CHANGE")" "$(git -C "$REPO_DIR" rev-parse HEAD)" \
    "$(git -C "$REPO_DIR" status --porcelain -- "${CHANGE_INPUTS[@]/#/$REPO_DIR/}" | wc -l)" \
    "$rc" "$LOG" <<'PY'
import datetime, json, sys
out, change, frm, to, fp, snap, ih, sha, dirty, rc, log = sys.argv[1:12]
report = {
    "change": change, "from_version": frm, "to_version": to,
    "passed": rc == "0",
    "verified_on": "staging",
    "verified_at": datetime.datetime.now().astimezone().isoformat(timespec="seconds"),
    "prod_fingerprint": fp, "prod_snapshot": snap,
    "inputs_sha256": ih, "commit": sha, "uncommitted_inputs": int(dirty),
    "verify_output": open(log).read().splitlines(),
}
json.dump(report, open(out, "w"), indent=1)
print(f"\nreport: {out} (passed={report['passed']})")
PY
rm -f "$LOG"
exit "$rc"
