#!/usr/bin/env bash
# Deletes the staging replica and its docker network. Prod is not touched.
# Snapshots and reports under staging/ are kept.
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"
assert_not_prod "$STG_CONTEXT"

if kind get clusters 2>/dev/null | grep -qx "$STG_NAME"; then
    PREV_CTX="$(kubectl config current-context 2>/dev/null || true)"
    kind delete cluster --name "$STG_NAME"
    # kind removes its context; restore the user's if it was a different one.
    if [[ -n "$PREV_CTX" && "$PREV_CTX" != "$STG_CONTEXT" ]]; then
        kubectl config use-context "$PREV_CTX" >/dev/null
    fi
else
    echo "Kind cluster $STG_NAME not found."
fi

if docker network inspect "$STG_NETWORK" >/dev/null 2>&1; then
    left="$(docker network inspect "$STG_NETWORK" -f '{{range .Containers}}{{.Name}} {{end}}')"
    [[ -z "$left" ]] || die "$STG_NETWORK still has containers: $left"
    docker network rm "$STG_NETWORK" >/dev/null && echo "Removed network $STG_NETWORK."
fi
