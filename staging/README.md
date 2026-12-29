# Staging replica and promotion

cluster2 is production. A change to it is rehearsed on a replica first, and it
reaches cluster2 only through a gate that checks the rehearsal's evidence:

```
make staging-up                                    # empty replica, isolated
make staging-replicate                             # prod snapshot -> rebuild -> parity
make staging-change  CHANGE=sympozium-0.12.2       # the change, on staging
make staging-verify  CHANGE=sympozium-0.12.2       # -> reports/sympozium-0.12.2.json
make promote         CHANGE=sympozium-0.12.2       # gate, backup, apply, verify, or roll back
make staging-down
```

Only `promote` writes to cluster2. Every other step only reads it.

## What the replica is

- **Its own cluster**: Kind cluster `stg` (context `kind-stg`), built from the
  **same node image** as `cluster2-control-plane`.
- **Its own docker network**: `kind-staging`, `172.30.0.0/16`. Nothing on prod's
  `kind` network can collide with it: the MetalLB pool, the `172.18.0.2` registry
  alias, or the `.215` target VIP.
- **Isolation is checked, not assumed.** `up.sh` compares prod's LoadBalancer IPs
  and the `kind` network's members before and after.
- **Prod's real versions.** It installs the Sympozium chart, cert-manager, MetalLB
  and Helm values at what prod actually runs, read from a live snapshot. It does
  not use the repo's pins, which drift: on 2026-11-27 prod ran cert-manager
  v1.21.1, MetalLB v0.14.9 and `llm.model: llama3.2`, while the repo said v1.21.3,
  v0.16.1 and `qwen2.5:7b`.
- **The agent layer only (the `agents` profile).** That is cert-manager, MetalLB,
  Sympozium, the policies, `cluster2-agent` and `mesh-sre-agent`. There is no
  CAPI, KubeVirt or target cluster, and so no `target-cluster-agent`.
  `overlays/sympozium/` is the 06-sympozium bundle with prod's docker gateway
  `172.18.0.1` replaced by `172.30.0.1`.

## The guarantees, and where they are enforced

| Guarantee | Enforced by |
|---|---|
| A staging step never touches prod | `assert_not_prod`. Every script passes an explicit context. `install-sympozium.sh` refuses if `NODE_CONTAINER` is not a node of `KUBE_CONTEXT`. |
| The replica matches prod before the change | `parity.sh` diffs every leaf of the two snapshots. Only `parity-ignore.txt` rules, each with a reason, are allowed. |
| Staging and prod run the same procedure | `apply-change.sh` is the only path for both. The upgrade is `06-sympozium/upgrade-sympozium.sh`, not pasted commands. |
| Prod gets the inputs staging verified | `inputs_hash` over `CHANGE_INPUTS` (files as they are on disk) is recorded at apply time, checked at verify time, and checked again by promote. |
| Prod hasn't changed since the rehearsal | Promote re-snapshots prod and refuses if its fingerprint differs from the one the replica was built from. |
| A bad promote is undone | Promote takes a backup (`backups/`, mode 700), then on failure runs `helm rollback`, re-runs the post-upgrade fixes for the old version, and verifies again. |
| A rollback can't strand the CRDs | `upgrade-sympozium.sh`'s CRD guard refuses removed versions, removed fields or changed field types unless `ALLOW_CRD_CHANGE=1`, so rolled-back charts always meet CRDs they understand. |

## Known limits

- **One Ollama for both clusters.** Staging's golden runs queue behind prod's
  chats (`OLLAMA_NUM_PARALLEL=1`). A model change (`CHANGE_KIND=model`) is
  refused: loading a new model on staging would evict prod's
  (`MAX_LOADED_MODELS=1`).
- **The golden check is statistical.** A 7B model sometimes misses on its own,
  so the pipeline allows 3 single-round attempts and stops at the first pass
  (`VERIFY_GOLDEN_ATTEMPTS`). One pass proves the platform path works. Without
  this, one unlucky sample after a promote would roll prod back for nothing.
- **CRDs are never rolled back.** That is safe only because the CRD guard admits
  additive changes only.
- **Not covered:** changes to CAPI, KubeVirt, the target cluster or Istio. That
  needs a `full` profile, with ~12 GiB more memory and the
  one-target-cluster-at-a-time CA rule.

## Rollback drill (staging only)

```
PROMOTE_CONTEXT=kind-stg PROMOTE_DRILL_FAIL=1 PROMOTE_YES=1 bash staging/promote.sh <id>
```

The target must be at the change's `FROM_VERSION`. The drill upgrades, forces the
verify step to fail, rolls back, and verifies the old version. It refuses to run
against prod.

## Adding a change

Create `changes/<id>.env` with `CHANGE_KIND`, `FROM_VERSION` and `TARGET_VERSION`.
After a successful promote, bump the pin in `06-sympozium/install-sympozium.sh`
and commit it together with `reports/<id>.json`, which is the audit trail of what
was verified and promoted.
