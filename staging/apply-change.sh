#!/usr/bin/env bash
# Applies one change (staging/changes/<id>.env) to one cluster. The SAME code
# path serves the staging rehearsal and the prod promote; only the
# context-specific parameters (node container, LB prefix) differ.
#
#   staging/apply-change.sh <context> <change-id>
#
# Supported CHANGE_KIND values:
#   chart-upgrade  -> 06-sympozium/upgrade-sympozium.sh (TARGET_VERSION)
# Refused on purpose:
#   model          -> the host Ollama is shared and holds one model
#                     (MAX_LOADED_MODELS=1): loading a new model on staging
#                     evicts prod's, so a model change cannot be isolated here.
set -euo pipefail
# shellcheck source=staging/staging.env
source "$(dirname "${BASH_SOURCE[0]}")/staging.env"

CTX="${1:?usage: apply-change.sh <context> <change-id>}"
CHANGE="${2:?usage: apply-change.sh <context> <change-id>}"
load_change "$CHANGE"
ctx_params "$CTX"

case "$CHANGE_KIND" in
    chart-upgrade)
        KUBE_CONTEXT="$CTX" KIND_NODE="$CTX_NODE" LB_IP_PREFIX="$CTX_LB_PREFIX" \
        TARGET_VERSION="$TARGET_VERSION" \
            bash "$REPO_DIR/06-sympozium/upgrade-sympozium.sh"
        # Record what staging actually ran, so verify.sh can refuse to vouch for
        # inputs that were edited after the rehearsal.
        if [[ "$CTX" == "$STG_CONTEXT" ]]; then
            mkdir -p "$SNAP_DIR"; inputs_hash "$CHANGE" > "$SNAP_DIR/applied-$CHANGE"
        fi
        ;;
    model)
        die "model changes cannot be rehearsed on this host: staging and prod share one Ollama that holds one model"
        ;;
    *)
        die "unknown CHANGE_KIND '$CHANGE_KIND' in $CHANGE_FILE"
        ;;
esac
