#!/usr/bin/env bash
# Promotes a change that passed on staging to production, or rolls it back.
#
#   staging/promote.sh <change-id>
#
#   1. Gate. Refuses unless ALL hold:
#        - staging/reports/<id>.json exists and passed
#        - the report verified the same target version as the change file
#        - the inputs hash matches (prod gets exactly what staging verified)
#        - the target runs the change's FROM_VERSION
#        - prod's fingerprint still equals the one the replica was built from
#          (prod changed since? re-run make staging-replicate + staging-verify)
#   2. Confirm: type the context name (PROMOTE_YES=1 skips; for scripted runs).
#   3. Backup to staging/backups/<ts>-<ctx>/ (helm history/values/manifest,
#      snapshot, the namespace's Secrets). Gitignored, mode 700.
#   4. staging/apply-change.sh <ctx> <id>  (the same path staging ran)
#   5. verify-sympozium.sh against the target.
#   6. Any failure in 4-5: helm rollback to the previous revision, re-run the
#      post-upgrade fixes for the old version, verify again. CRDs stay at the
#      new version; upgrade-sympozium.sh's guard only lets additive CRD changes
#      through, which is what makes that safe.
#
# Rollback drill (never on prod): PROMOTE_CONTEXT=kind-stg PROMOTE_DRILL_FAIL=1
# forces step 5 to fail so steps 6 run for real against staging.
set -uo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

CHANGE="${1:?usage: promote.sh <change-id>}"
CTX="${PROMOTE_CONTEXT:-$PROD_CONTEXT}"
DRILL="${PROMOTE_DRILL_FAIL:-0}"
load_change "$CHANGE"
ctx_params "$CTX"
[[ "$CHANGE_KIND" == "chart-upgrade" ]] || die "promote supports chart-upgrade changes only"
if [[ "$DRILL" == "1" && "$CTX" == "$PROD_CONTEXT" ]]; then
    die "PROMOTE_DRILL_FAIL is for staging only"
fi

chart_on() { helm --kube-context "$1" list -n "$SYMPOZIUM_NS" -f '^sympozium$' -o json \
             | sed -n 's/.*"chart":"sympozium-\([^"]*\)".*/\1/p'; }
rev_on()   { helm --kube-context "$1" list -n "$SYMPOZIUM_NS" -f '^sympozium$' -o json \
             | python3 -c 'import sys,json; r=json.load(sys.stdin); print(r[0]["revision"] if r else "")'; }
verify_on() {  # verify_on <expected-chart>
    CLUSTER2_CONTEXT="$CTX" VERIFY_AGENTS="$CTX_AGENTS" EXPECT_CHART="$1" VERIFY_GOLDEN_ATTEMPTS=3 \
        bash "$REPO_DIR/06-sympozium/verify-sympozium.sh"
}

# --- 1. gate -----------------------------------------------------------------
say "1/6 Gate"
REPORT="$REPORT_DIR/$CHANGE.json"
[[ -f "$REPORT" ]] || die "no staging report $REPORT: run make staging-verify CHANGE=$CHANGE"
read -r R_PASSED R_TO R_FP R_IH < <(python3 -c '
import json,sys; r=json.load(open(sys.argv[1]))
print(r["passed"], r["to_version"], r["prod_fingerprint"], r["inputs_sha256"])' "$REPORT")
[[ "$R_PASSED" == "True" ]] || die "staging report did not pass: $REPORT"
[[ "$R_TO" == "$TARGET_VERSION" ]] || die "report verified $R_TO, change targets $TARGET_VERSION"
IH="$(inputs_hash "$CHANGE")"
[[ "$IH" == "$R_IH" ]] || die "inputs changed since staging verified them (hash ${IH:0:12} != ${R_IH:0:12}): re-run staging-change + staging-verify"
echo "ok   report passed for $TARGET_VERSION; inputs unchanged (${IH:0:12})"

CUR="$(chart_on "$CTX")"
[[ "$CUR" == "$FROM_VERSION" ]] || die "$CTX runs chart '${CUR:-none}', change expects $FROM_VERSION"
echo "ok   $CTX runs $FROM_VERSION"

TS="$(date +%Y%m%d-%H%M%S)"
BK="$BACKUP_DIR/$TS-$CTX"
( umask 077; mkdir -p "$BK" )
bash "$STAGING_DIR/snapshot.sh" "$CTX" "$BK/snapshot" >/dev/null
if [[ "$CTX" == "$PROD_CONTEXT" ]]; then
    NOW_FP="$(cat "$BK/snapshot/fingerprint")"
    [[ "$NOW_FP" == "$R_FP" ]] || die "prod changed since the replica was built (fingerprint ${NOW_FP:0:12} != ${R_FP:0:12}): re-run make staging-replicate, then rehearse again"
    echo "ok   prod unchanged since the replica was built (${NOW_FP:0:12})"
else
    echo "skip prod-fingerprint check: drill/target is $CTX, not prod"
fi

# --- 2. confirm --------------------------------------------------------------
say "2/6 Confirm"
echo "About to upgrade Sympozium $FROM_VERSION -> $TARGET_VERSION on $CTX."
if [[ "${PROMOTE_YES:-0}" != "1" ]]; then
    read -r -p "Type the context name ($CTX) to continue: " answer
    [[ "$answer" == "$CTX" ]] || die "not confirmed"
fi

# --- 3. backup ---------------------------------------------------------------
say "3/6 Backup -> $BK"
PREV_REV="$(rev_on "$CTX")"
[[ -n "$PREV_REV" ]] || die "could not read the current helm revision on $CTX"
helm --kube-context "$CTX" history sympozium -n "$SYMPOZIUM_NS" -o json > "$BK/helm-history.json"
helm --kube-context "$CTX" get values sympozium -n "$SYMPOZIUM_NS" -o yaml > "$BK/helm-values.yaml"
helm --kube-context "$CTX" get manifest sympozium -n "$SYMPOZIUM_NS" > "$BK/helm-manifest.yaml"
( umask 077; kubectl --context "$CTX" get secrets -n "$SYMPOZIUM_NS" -o yaml > "$BK/secrets.yaml" )
echo "helm revision $PREV_REV ($FROM_VERSION); $(grep -c '^- apiVersion\|^  kind: Secret' "$BK/secrets.yaml") secrets saved"

rollback() {
    say "ROLLBACK to revision $PREV_REV ($FROM_VERSION)"
    helm --kube-context "$CTX" rollback sympozium "$PREV_REV" -n "$SYMPOZIUM_NS" \
        --server-side=true --force-conflicts --timeout 12m || return 1
    KUBE_CONTEXT="$CTX" KIND_NODE="$CTX_NODE" SYMPOZIUM_CHART_VERSION="$FROM_VERSION" \
        bash "$REPO_DIR/06-sympozium/fix-web-proxy-image.sh" || return 1
    KUBE_CONTEXT="$CTX" bash "$REPO_DIR/06-sympozium/fix-missing-builtin-skillpacks.sh" || return 1
    KUBE_CONTEXT="$CTX" LB_IP_PREFIX="$CTX_LB_PREFIX" bash "$REPO_DIR/sympozium-lb-setup.sh" || return 1
    say "Verify after rollback (expects $FROM_VERSION)"
    verify_on "$FROM_VERSION"
}
record() {  # record <outcome>: append this promotion to the report
    python3 - "$REPORT" "$CTX" "$1" "$TS" "$PREV_REV" "$BK" <<'PY'
import json, sys
f, ctx, outcome, ts, rev, bk = sys.argv[1:7]
r = json.load(open(f))
r.setdefault("promotions", []).append(
    {"context": ctx, "outcome": outcome, "at": ts, "previous_revision": int(rev), "backup": bk})
json.dump(r, open(f, "w"), indent=1)
PY
}
fail_and_rollback() {
    echo "" >&2; echo "PROMOTION FAILED: $1" >&2
    if rollback; then
        record "rolled-back"
        die "rolled back to $FROM_VERSION and verified. Nothing changed on $CTX except additive CRDs."
    fi
    record "rollback-failed"
    die "ROLLBACK DID NOT VERIFY. $CTX needs a human. Backup: $BK"
}

# --- 4. apply ----------------------------------------------------------------
say "4/6 Apply $CHANGE on $CTX"
bash "$STAGING_DIR/apply-change.sh" "$CTX" "$CHANGE" || fail_and_rollback "apply-change.sh exited non-zero"

# --- 5. verify ---------------------------------------------------------------
say "5/6 Verify on $CTX (expects $TARGET_VERSION)"
verify_on "$TARGET_VERSION"; vrc=$?
if [[ "$DRILL" == "1" ]]; then
    echo "PROMOTE_DRILL_FAIL=1: treating verify as failed (real result: rc=$vrc)"
    vrc=1
fi
[[ $vrc -eq 0 ]] || fail_and_rollback "verify-sympozium.sh failed on $CTX"

# --- 6. done -----------------------------------------------------------------
record "promoted"
say "6/6 Promoted $FROM_VERSION -> $TARGET_VERSION on $CTX"
if [[ "$CTX" == "$PROD_CONTEXT" ]]; then
    echo "Next: bump SYMPOZIUM_CHART_VERSION in 06-sympozium/install-sympozium.sh to $TARGET_VERSION"
    echo "      and commit it together with $REPORT."
fi
