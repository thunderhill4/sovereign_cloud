# CLAUDE.md — KubeVirt Multi-Cluster Platform

## Project Overview

# Sovereign Cloud × Sympozium: Agentic AI Strategy
## Active Plan
Refer to `Sovereign_Cloud_Agentic_Strategy.md` for the current implementation roadmap. 
Always verify changes against the "Architecture Constraints" section in that file.
This repo provisions Kubernetes target clusters as KubeVirt VMs on a Kind-based management cluster, with Istio ambient mesh for cross-cluster service discovery and a full-stack web UI for cluster management, AI-powered operations, and service mesh visualization.

**Clusters:**
- `cluster1` (Kind) — demo/mesh cluster. Bare by default; `07-istio-advanced/` installs
  MetalLB + Istio 1.31 ambient + Gateway API on it. (It previously hosted an ad-hoc
  ambient mesh with `httpbin`/`sleep`; that was lost in a rebuild and is not recreated
  by any script.)
- `cluster2` (Kind) — Management cluster running CAPI, KubeVirt, CDI, MetalLB, Sympozium
- `target-cluster` — k3s cluster provisioned as KubeVirt VMs on cluster2 via CAPI

## Repository Structure

```
.
├── 00-prereqs/            # clusterctl installation script
├── 01-metallb/            # MetalLB L2 LoadBalancer config + install script
├── 02-capi-init/          # Cluster API provider initialization
├── 03-target-cluster/     # Target cluster YAML manifests + generator
│   ├── target-cluster.yaml          # Full profile (4 CPU, 8Gi CP / 6Gi worker)
│   ├── target-cluster-lite.yaml     # Lite profile (2 CPU, 4Gi)
│   └── target-cluster-parallel.yaml # Full profile, worker boots in parallel (~61s)
├── 04-verify/             # Cluster health verification script
├── 05-istio/              # Istio ambient mode install + cross-cluster demo
├── ui/                    # Web dashboard (React frontend + Go backend)
│   ├── backend/           # Go HTTP API server (port 8080)
│   ├── frontend/          # React 19 + TypeScript + Tailwind v4 (port 5173)
│   └── k8s/               # Kubernetes deployment manifests for the UI
├── Makefile               # All automation targets
├── 06-sympozium/          # Sympozium install + SympoziumInstance manifests
├── run-ui.sh              # Launch UI dev servers with Sympozium env vars
├── sympozium-lb-setup.sh  # Patch Sympozium serving Services to LoadBalancer with MetalLB IPs
├── bake-golden-image.sh   # Bake Ubuntu k3s golden VM image
├── build-containerdisk.sh # Build container disk image
├── demo.sh                # Interactive cluster demo
├── show-cluster.sh        # Display cluster status
└── target-cluster-kubeconfig  # kubeconfig for target cluster
```

## MetalLB IP Assignments

Pool: `172.18.255.200–210` (cluster1, installed by
`07-istio-advanced/00-prereqs/install-metallb-cluster1.sh`), `172.18.255.211–220`
(cluster2, installed by `01-metallb/install-metallb.sh`)

**Do not run `01-metallb/install-metallb.sh` against cluster1.** It computes an IP range
then `sed`s for `IP_RANGE_PLACEHOLDER`, which does not exist in
`01-metallb/metallb-config.yaml` (the pool is hardcoded to `.211-.220`). The sed is a
no-op, so cluster1 would advertise cluster2's range on the shared L2 segment.

| IP              | Service                        | Set In                              |
|-----------------|--------------------------------|-------------------------------------|
| 172.18.255.200  | httpbin-lb (mc-demo, cluster1) | cross-cluster demo manifests        |
| 172.18.255.201  | Act 1 north-south Gateway (cluster1) | `07-istio-advanced/act1-gateway/03-gateway.yaml` |
| 172.18.255.202  | Act 3 east-west gateway (cluster1)  | `07-istio-advanced/act3-multicluster/01-...yaml` |
| 172.18.255.203  | Act 4 agentgateway (cluster1)       | `07-istio-advanced/act4-ai-gateway/01-...yaml` |
| 172.18.255.204  | Kiali (cluster1)                    | `07-istio-advanced/act5-observability/run.sh` |
| 172.18.255.211  | kubeui-frontend                | `ui/k8s/kubeui.yaml`                |
| 172.18.255.212  | sympozium-apiserver (UI)       | `sympozium-lb-setup.sh`             |
| 172.18.255.213  | cluster2-agent (Sympozium)     | `sympozium-lb-setup.sh`             |
| 172.18.255.214  | target-cluster-agent (Sympozium) | `sympozium-lb-setup.sh`           |
| 172.18.255.215  | target-cluster API server — hosted k3s server pod (default) or the VM control plane's CAPK Service (`TARGET_CP_MODE=vm`), never both | `03-target-cluster/hosted-cp/service.yaml` / `target-cluster*.yaml` |
| 172.18.255.216  | target-cluster-nginx proxy (legacy `05-istio` demo, allocated only while it runs) | cross-cluster demo |
| 172.18.255.217  | security-agent                 | `ui/k8s/security-agent.yaml`        |
| 172.18.255.218  | cost-analyzer (Sympozium)      | `sympozium-lb-setup.sh`             |
| 172.18.255.219  | incident-responder (Sympozium) | `sympozium-lb-setup.sh`             |
| 172.18.255.220  | host-ollama-lb (optional)      | `snippets/host-ollama/` (`WITH_LB=1`) |
| 172.18.255.221  | Act 3 east-west gateway (cluster2) | `07-istio-advanced/act3-multicluster/02-...yaml` |
| 172.18.255.222  | mesh-sre-agent (Sympozium)     | `sympozium-lb-setup.sh`             |
| 172.18.255.223  | target-cluster front door (on-demand mode) | `ui/k8s/target-frontdoor.yaml` |

**Note:** `.221` is outside the cluster2 pool as originally configured (`.211-.220`).
`07-istio-advanced` widens that pool to `.211-.225` rather than reusing `.216`, which the
legacy `05-istio` cross-cluster demo claims for its nginx proxy — double-booking it would
make the two demos mutually exclusive.

**Critical:** Never reassign the IPs above without updating the corresponding source file AND `sympozium-lb-setup.sh` AND `run-ui.sh`.

## Development Workflows

### Full Setup (from scratch)

```bash
make all                # prereqs + metallb + capi-init + target-cluster
make verify             # wait for VMs, then verify cluster health
make istio              # install Istio ambient on target cluster
make sympozium-install  # install cert-manager + Sympozium + agents on cluster2
make sympozium-lb       # expose Sympozium serving Services via MetalLB
make ui                 # launch web UI dev servers
```

### Hosted control plane — the default since 2026-10-21

The target cluster's k3s **server** is a resident pod on cluster2 (`03-target-cluster/hosted-cp/`,
namespace `target-cp`, `--disable-agent`, warm CAs + token, LoadBalancer on `.215`), and **both
KubeVirt VMs are agents** booted from the `:agent` image (`BAKE_MODE=agent`). Both nodes Ready in
**~8.5-9.5s** (median ~9s) from apply; a cold on-demand wake answered a plain
`kubectl get nodes` with 2 Ready nodes in 10.4s. Full record, constraints and rejected levers:
`docs/sub-60s-cluster-strategy.md` §12.

- `make target-cluster` = `make target-cluster-hosted` (runs `make hosted-cp`: `scripts/seed-hosted-cp.sh`
  + `kubectl apply -k 03-target-cluster/hosted-cp`). `make hosted-cp-verify` = 24 deterministic checks.
  Time it with `scripts/time-to-ready-hosted.sh --runs 3` (`time-to-ready-by-name.sh` and
  `phase-timings.sh` still assume a `-cp-` node).
- `:agent` image: `make bake-image-agent build-containerdisk-agent pre-pull-agent` (~5 min; delete the
  `ubuntu-noble-k3s-agent` DV first). cloud-init is **disabled** in it; containerd runs as its own
  early unit; the containerDisk is **uncompressed** (`QCOW2_COMPRESS=0`).
- **The UI backend follows `TARGET_CP_MODE`** (`run-ui.sh` default `hosted`; `vm` = the warm VM
  control plane). In hosted mode `run-ui.sh` starts the server pod, Deploy defaults to the `hosted`
  image and refuses VM-control-plane images, the pool builds `target-cluster-hosted.yaml`, and
  every teardown deletes the agents' Node objects (CAPI does not for a cluster without a
  `controlPlaneRef`; the resident server would keep them, still Ready). The front door's "up"
  is "2 target Nodes Ready" (`targetUsable`), since the API always answers and returns 401 to
  unauthenticated `/readyz`.
- **`.215` has one owner.** To go back to the VM control plane: delete the target cluster,
  `kubectl delete ns target-cp`, start the backend with `TARGET_CP_MODE=vm`.
  `seed-hosted-cp.sh` refuses while a `KThreesControlPlane` exists.
- `<cluster>-kubeconfig` is **seeded by us** (client-ca signed admin cert, no ownerReference, so it
  survives Cluster deletion). Without it CAPI auto-creates one from the *server* CA, which k3s rejects.
- Not yet updated: the mesh topology view (`mesh.go`, `TopologyView.tsx`) still draws a
  control-plane VM.

### Cluster Lifecycle

```bash
make target-cluster            # DEFAULT — HOSTED control plane + 2 agent VMs (~9s both nodes, 2026-10-21)
make target-cluster-warm       # VM control plane, warm fast-path (18.1s both nodes, 2026-09-30)
make target-cluster-lite       # legacy lite, 2 CPU / 4Gi (sequential, :latest)
make target-cluster-full       # legacy full, 4 CPU / 8Gi (sequential, :latest)
make target-cluster-parallel   # full profile, worker boots in parallel (~61s, :latest)
make clean                     # delete target cluster (CAPI cleans up VMs)
```

**Warm fast-path** (`target-cluster-warm.yaml` / `.tmpl.yaml`) — **now the default** for
`make target-cluster`, `make all`, and the UI's Deploy Cluster (default image option).
It combines the parallel-boot worker (below) with a **warm-baked golden image** (`:warm`):
the image carries fixed CAs + token (`03-target-cluster/warm-ca/`) so `scripts/seed-cluster-secrets.sh`
can pre-seed matching CAPI secrets — KThrees adopts them, so first boot needs **no
`--cluster-reset` and no cert purge**. **Measured time-to-ready: median 34.5s**
(34.5 / 34.2 / 34.7, spread 0.5s) — the earlier "<40s target" in this file was an
aspiration never met by the image work, and the warm image itself contributes **no** speedup
over the plain parallel build (see `docs/sub-60s-cluster-strategy.md` §5-6; measured
warm 48.5s vs parallel 46.6-50.0s). What actually moved the number was
two one-line config fixes, neither of them an image change (50.0s -> 34.5s, -31%):

1. **`advertise-address` on the control plane** (50.0s -> 42.7s). A KubeVirt VM's pod IP
   is reachable from the node but **not from other pods**, so a worker whose agent is
   handed the CP's pod IP burns a full 10.000s dial timeout — kubelet start is gated on
   it — before falling back to the VIP. In all three target-cluster manifests.
2. **`supportContainerResources` on the KubeVirt CR** (42.7s -> 34.5s). KubeVirt gives
   the `volumesystemdisk` containerDisk container `cpu: 10m` and `guest-console-log`
   `cpu: 15m` by default; CFS throttling then makes the launcher pod take ~8s to reach
   qemu on every VM start. Raised to 1 core by `scripts/configure-kubevirt-perf.sh`
   (`make kubevirt-perf`, auto-run from `02-capi-init/init-management-cluster.sh`).
   **This is cluster state, not manifest state — re-run it after any cluster2 rebuild.**
3. **Patched CAPK controller** (2026-09-23, tail fix, not a median win). Upstream CAPK
   v0.11.2's watches are dead under CAPI v1.11 (it watches v1beta1 types; CAPI's helpers
   assert v1beta2), and while waiting for bootstrap data it dials the backend-less VIP
   (up to a 30s timeout). Together they stalled control-plane VM creation 2-30s per
   deploy: upstream 31.3 / 33.2 / 62.8s vs patched 34.4 / 32.8 / 33.4s (spread 31.5s ->
   1.6s). `02-capi-init/patch-capk.sh` (`make capk-patch`, auto-run from
   `init-management-cluster.sh`) builds from `02-capi-init/capk-patches/<tag>.patch`,
   pushes `capk-manager:<tag>-kubeui2` to the local registry and does nothing on an
   unpatched tag. **Also cluster state — re-run after any cluster2 rebuild.** Rollback:
   `kubectl -n capk-system set image deploy/capk-controller-manager manager=quay.io/capk/capk-manager:v0.11.2`.
   Details: `docs/sub-60s-cluster-strategy.md` §7.
4. **Worker agent gated on `/v1-k3s/readyz`** (2026-09-23, 33.0s -> **29.0s** median,
   28.9 / 29.0 / 30.8). k3s v1.37's agent-config retry is a random 5-10s, so a first
   request landing just before the CP's runtime core is ready wasted 5-10s. The static
   worker bootstrap now polls the supervisor's `/v1-k3s/readyz` before starting the
   agent (NOT `/v1-k3s/config`, which answers 200 ~2s too early). Also dropped the
   worker's `kubelet-arg: cloud-provider=external`: with no CCM its
   `node.cloudprovider.kubernetes.io/uninitialized` taint was never removed, so the
   worker was `NoSchedule` and k3s-agent crash-looped every 15 min.
   That exposed that **VM-to-VM traffic had never worked**: KubeVirt bridge binding gives
   each guest its node's pod /24 as on-link, and kindnet (L3, no proxy ARP) never answers
   the ARP. So flannel VXLAN and every cross-node pod flow were broken, hidden by the
   taint keeping all pods on the CP. **Fixed** by `/usr/local/sbin/pod-subnet-via-gateway.sh`
   in both bootstraps (warm, warm.tmpl, parallel), which routes the two /25 halves via the
   gateway. It must run on BOTH VMs, since routing one side leaves the reply ARPing. The
   legacy KThrees-generated paths (`target-cluster.yaml`, `-lite`) are not fixed. See
   `docs/sub-60s-cluster-strategy.md` §8-9.
5. **Guest boot trims in the `:warm` image** (2026-09-23, 28.8s -> **25.0s** median of 7,
   range 24.0-25.8; control plane alone ~21.4s). `bake-common.sh` step 4e: initrd-less boot
   (`GRUB_FORCE_PARTUUID`; firmware+GRUB 1.73s -> 0.8s, kernel 3.2s -> 1.4s),
   `modprobe.blacklist=ahci,libahci,psmouse`, btrfs-progs/mdadm removed, and
   `LinkLocalAddressing=no` (wait-online was waiting ~1.3s for IPv6 DAD; now ~10ms).
   **At the 25s line, not reliably under it.** The bake now pulls k3s from a host cache
   (`scripts/fetch-k3s-artifacts.sh` + a mirror on `172.18.0.1:18080` during the bake), so
   a clean rebake takes ~205s and no longer depends on GitHub. **Delete the
   `ubuntu-noble-k3s-warm` DV before rebaking**, or the bake runs on top of the old disk.
   See `docs/sub-60s-cluster-strategy.md` §10.

**2026-09-30: under 20s — median 18.1s both nodes** (17.7-18.3, control plane 14.3s), from
24.4s the same session: CAPI `ReconcilerRateLimiting=false` (-5.8s; one reconcile per object
per second was adding ~2s to every CAPI hop; set in `init-management-cluster.sh`, and
**cluster state** — patch `capi-controller-manager`'s `--feature-gates` or re-run `make capi-init`
after any cluster2 rebuild) and `k3s-early.service` baked into `:warm` (-0.5s; starts k3s at
`basic.target`). `time-to-ready-by-name.sh` now waits for the previous run's launcher pods to be
gone — before that, every run paid up to 12s of `Insufficient memory` scheduling. Details:
`docs/sub-60s-cluster-strategy.md` §11.

**Re-measured 2026-09-17 after the Kubernetes/Istio/k3s upgrade** (Kind node image
1.35.0 -> 1.37.0, k3s v1.31.4+k3s1 -> v1.37.0+k3s1, cluster2 fully rebuilt): both nodes
Ready at median **33.7s** (30.4 / 35.1 / 33.7; control plane alone 24.7s) — no measurable
change from the pre-upgrade 34.5s. **An earlier 23.9s figure recorded here was wrong: it
was the control plane only.** Both `scripts/phase-timings.sh` and `scripts/time-to-ready.sh`
wait for "2 nodes Ready" *by count*, and the `:warm` image carries a ghost Node object
(`ubuntu-bake-vm-warm`, from the bake VM, still marked Ready) that the control plane's
async `warm-ghost-node-cleanup` step deletes only after startup. So the count reaches 2
(control plane + ghost) before the worker joins — observed in every run on 2026-09-17.
`phase-timings.sh` then also finds no worker Ready timestamp and treats it as zero, so its
"TOTAL (both nodes)" silently equals the control-plane time. Until the scripts wait for
nodes **by name**, measure by polling `-cp-` and `-workers-` Ready separately. The
worker's `[airgap-install]` output also never prints the "k3s started" line the
instrument looks for, so that worker row is always empty. Both Chapter 8 fixes above
still hold (re-applied fresh on the rebuilt cluster2).

Use `./scripts/phase-timings.sh` (`make phase-timings`; per-phase breakdown, read-only,
no SSH needed) rather than a single aggregate number when judging any change here — the
run-to-run spread is now 0.5s, so regressions are visible, but both fixes above were
invisible against the old 6.1s spread. The Make target runs
`ensure-warm-image` first (pre-pulls the `:warm` image, baking it if absent). Fixed CA + token
are committed — **demo use only**; safe only because exactly one `target-cluster` runs at a time.

**Parallel-boot variant** (`target-cluster-parallel.yaml`): normally CAPI serializes
worker creation behind the control plane (worker starts ~75s in → ~125s end-to-end).
This variant boots the worker VM alongside the CP (~61s end-to-end) via three changes:
a **pre-seeded `target-cluster-token` secret** (KThrees adopts it, so the join token is
known before the CP exists), a **static worker bootstrap** (`bootstrap.dataSecretName`,
bypassing the KThrees provider's wait-for-control-plane-initialized gate), and the
`machineset.cluster.x-k8s.io/skip-preflight-checks: All` annotation (skips CAPI's
`ControlPlaneIsStable` MachineSet gate). The worker's k3s-agent retries the static CP
VIP (`172.18.255.215`) until it answers. Token is static/committed — **demo use only**.

### Web UI Development

```bash
make ui       # runs run-ui.sh — starts Go backend + Vite frontend with hot reload
make ui-build # production build: frontend to ui/dist, backend binary to ui/dist/backend
```

The `run-ui.sh` script sets all Sympozium env vars and launches both servers:
- Frontend: `http://localhost:5173` (Vite dev server)
- Backend: `http://localhost:8080` (Go `go run .`)

Production deploy: `cd ui/k8s && ./build-and-deploy.sh` → available at `http://172.18.255.211`

### `sovctl` — the dashboard from the terminal

`make sovctl` builds `bin/sovctl` (`ui/backend/cmd/sovctl/`, stdlib + gorilla/websocket);
`make sovctl-install` links it into `~/.local/bin`. It is a thin client over the same backend API
the dashboard uses (`--server` / `SOVCTL_SERVER`, default `http://localhost:8080`), so it needs
`make ui` running. `sovctl help [command]` lists everything; `-o json` on any command; destructive
ones ask unless `-y`. Claude Code: `/sovctl <args>` (`.claude/commands/sovctl.md`).

- Clusters: `status`, `clusters`, `cluster deploy|delete|logs|istio|wait`
- Idle auto-delete: `timer`, `timer set 15m|1h30m|never`, `timer reset` (back to `POOL_IDLE_TTL`)
- Resources: `nodes`, `pods`, `namespaces`, `events`, `vms`, `vm <ns>/<name>`, `images`, `registry ls|config|rm`
- Mesh: `mesh topology|overview|gateways|waypoint|multicluster|ai-gateway|observability|probe|identity-probe|failover`;
  `connections [--watch]`, `connections scale`
- AI: `ai agents|chat|approve|config|console`; security: `security rules|scan|scan-registry`
- `config` (all env-driven backend settings, secrets shown only as set/unset), `shell` (web terminal), `completion bash|zsh`

Not covered: the Sympozium console's own features (runs, schedules, policies); `ai console` prints its URL.
`ai agents` adds agents configured only by `SYMPOZIUM_AGENT_URL_*`, which the backend's own list misses.

### Golden Image

```bash
make bake-image   # ~5–8 min, bakes k3s binary + airgap images into a DataVolume
make pre-pull     # pre-pull the container disk on Kind nodes for faster deploys
make registry     # inspect images in local registry at 172.18.0.2:5000
```

## Web UI Architecture

### Frontend (`ui/frontend/`)

- **React 19** + **TypeScript** + **Vite** + **Tailwind CSS v4**
- Dependencies: `lucide-react`, `radix-ui`, `react-markdown` + `remark-gfm`, `react-router-dom v7`, `@xterm/xterm` + `@xterm/addon-fit` (web terminal)
- Path alias: `@/` → `ui/frontend/src/`

**Three operational modes** (toggled via header; state in `useMode` hook):
- `sre` — Cluster management dashboard
- `ai` — AI chat via Sympozium agents
- `visual` — Service mesh visualization

**Key files:**
- `src/App.tsx` — Root: renders `<AppShell />`
- `src/components/layout/AppShell.tsx` — Layout with mode-aware sidebar + main content
- `src/hooks/useMode.ts` — Mode state (`sre` → `ai` → `visual` → `sre` cycle)
- `src/lib/api.ts` — All API calls; streaming operations use `AsyncGenerator` over SSE
- `src/lib/types.ts` — Shared TypeScript types (`AppMode`, `DeployLogEntry`, etc.)

**Page components (`src/pages/`):**
- `SREDashboard.tsx` — Routes to SRE sub-views based on `activePath`
- `AIChat.tsx` — Two tabs: **Agent Studio** (`src/components/ai/AgentStudio.tsx`, see "Agent Studio" below) and **Console**, which renders `AgentConsole` (`src/components/ai/AgentConsole.tsx`): full-page iframe of the de-branded agent console at `<same-hostname>:8081` (the backend's console proxy — vendor top bar hidden, login/namespace pre-seeded; all dashboard side panes work)
- `VisualDashboard.tsx` — Routes to visual sub-views based on `visualPath`

**SRE components (`src/components/sre/`):**
- `Dashboard.tsx`, `NodeList.tsx`, `PodList.tsx`, `VMList.tsx`, `VMDetail.tsx`
- `EventList.tsx`, `NamespaceSelector.tsx`, `ImageRepo.tsx`, `Registry.tsx`
- `ClusterManager.tsx` — Target cluster deploy/delete with streaming log display
- `ResourceTable.tsx` — Reusable table component
- `TerminalView.tsx` — Multi-tab web terminal (xterm.js ↔ `/api/v1/terminal` WebSocket PTY); tabs and sessions persist across SRE sub-view switches (kept mounted in `SREDashboard.tsx`), but not across mode switches

**Visual components (`src/components/visual/`):**
- `TopologyView.tsx`, `TrafficManagement.tsx`, `ServiceManagement.tsx`
- `SecurityCenter.tsx`, `Observability.tsx`, `AmbientMesh.tsx`, `Diagnostics.tsx`
- `VisualSidebar.tsx`

### Backend (`ui/backend/`)

- **Go** with standard library `net/http` (no framework); non-stdlib deps: `k8s.io/client-go`, `gorilla/websocket` + `creack/pty` (web terminal)
- Module: `kubeui/backend` (Go 1.26)
- Kubernetes client: `k8s.io/client-go` v0.36.2

**API routes (`main.go`):**

| Method | Path | Handler |
|--------|------|---------|
| GET | `/api/v1/cluster/status` | Management cluster summary |
| POST | `/api/v1/cluster/deploy?profile=lite\|full` | Deploy target cluster (SSE stream) |
| GET | `/api/v1/cluster/deploy/logs` | Stream current deploy logs (SSE) |
| POST | `/api/v1/cluster/delete` | Delete target cluster (SSE stream) |
| GET | `/api/v1/cluster/target-status` | Target cluster CAPI status |
| GET | `/api/v1/cluster/pool-status` | Pool / on-demand state, idle timer, `deleting` |
| PUT / DELETE | `/api/v1/cluster/pool-settings` | Set idle TTL `{"idleTTLSeconds":N}` (0 = never) / drop the override |
| GET | `/api/v1/config` | Effective env-driven settings (pool, images, profiles, registry, AI); secrets as set/unset only |
| DELETE | `/api/v1/cluster/target-delete` | Delete target cluster |
| POST | `/api/v1/cluster/istio` | Install Istio on target cluster (SSE stream) |
| GET | `/api/v1/images` | CDI DataVolumes |
| GET | `/api/v1/registry/images` | Local container registry catalog |
| DELETE | `/api/v1/registry/images/{name}:{tag}` | Delete registry image |
| GET | `/api/v1/registry/config` | Registry connection status |
| GET | `/api/v1/nodes` | Kubernetes nodes |
| GET | `/api/v1/pods?namespace=` | Pods (optional namespace filter) |
| GET | `/api/v1/namespaces` | Namespaces |
| GET | `/api/v1/events?namespace=` | Events |
| GET | `/api/v1/virtualmachines?namespace=` | All VMs |
| GET | `/api/v1/virtualmachines/{ns}/{name}` | Single VM |
| GET | `/api/v1/terminal` | Web terminal (WebSocket → PTY shell; one shell per connection/tab) |
| POST | `/api/ai/chat` | Proxy to Sympozium agent (SSE stream, OpenAI-compat) |
| GET | `/api/ai/agents` | List serving Sympozium agents (`Agent` CRs with the `web-endpoint` skill) |
| GET / POST | `/api/ai/studio/agents` | Agent Studio: list studio agents / create up to 3 from `{"description"}` (SSE) |
| DELETE | `/api/ai/studio/agents/{name}` | Delete a studio agent (refused unless it carries `kubeui.local/studio=true`) |
| POST | `/api/ai/studio/chat` | Run one studio chat message as an `AgentRun` (SSE: steps, answer, `run_stats`) |
| ANY | `:8081/*` (separate port) | De-branding reverse proxy to the Sympozium dashboard (`handlers/dashboard_proxy.go`): hides the vendor top bar via injected CSS, pre-seeds `sympozium_token`/`sympozium_namespace` in localStorage; separate port because the SPA's absolute `/assets` + `/api/v1` paths would collide with kubeui's routes |
| GET | `/healthz` | Health check |

**CORS:** Allows `localhost:5173`, `127.0.0.1:5173`, `172.18.255.211`

**Handler files:**
- `handlers/ai.go` — OpenAI-compatible chat-completions proxy to Sympozium; SSE streaming
- `handlers/dashboard_proxy.go` — Console proxy on `:8081` (AI tab embed); upstream from `SYMPOZIUM_DASHBOARD_URL`, port from `SYMPOZIUM_CONSOLE_PORT`
- `handlers/cluster_deploy.go` — CAPI cluster lifecycle; streaming log manager
- `handlers/resources.go` — Nodes, pods, VMs, events, namespaces
- `handlers/cdi.go` — CDI DataVolume listing
- `handlers/registry.go` — Container registry catalog + delete

### AI Integration (Sympozium / OpenAI Chat Completions)

The backend proxies AI chat to Sympozium agents via their OpenAI-compatible serving-mode endpoint:

- Endpoint: `POST <agent-base>/v1/chat/completions` with `stream: true`
- Auth: `Authorization: Bearer $SYMPOZIUM_API_TOKEN` (optional; token comes from the `sympozium-ui-token` Secret created by Sympozium)
- Agent URL resolution: env var `SYMPOZIUM_AGENT_URL_<NAME_UPPER>` → `SYMPOZIUM_AGENT_URL` (default agent) → in-cluster DNS `http://<name>-server.<namespace>.svc.cluster.local:8080/`
- Agent list: backend queries the Kubernetes API for `SympoziumInstance` CRs in `$SYMPOZIUM_NAMESPACE` (serving-enabled only) via the dynamic client
- Timeout: `AI_CHAT_TIMEOUT` per chat, tool calls included (default `5m`, accepted 30s-30m; was a fixed 120s, which cut off qwen3:8b's 90-120s answers)
- SSE buffer: 256KB scanner buffer for large lines
- Pre-model guard (`handlers/guard.go`): when `LAYA_URL` is set, the newest user message is first scored by a local Laya classifier (`laya-serve`, `POST /v1/systemone`, english checkpoint) on two yes/no questions: destructive request, and instruction override / secret / privilege request. If either score is ≥ `LAYA_BLOCK_THRESHOLD` (default 0.6), the chat gets an `error` envelope and the agent is never called, so no AgentRun is created. It fails open (logged) when Laya is unset or unreachable. Every verdict is logged. The question wording is what was measured (30 labelled prompts: recall 0.93, FPR 0.00 at 0.6), so re-measure before editing it. This is a mitigation, not a boundary; it doesn't replace toolGating or per-run RBAC.

**Env vars for `run-ui.sh`:**
```
SYMPOZIUM_NAMESPACE=sympozium-system
SYMPOZIUM_DEFAULT_AGENT=cluster2-agent
SYMPOZIUM_AGENT_URL=http://172.18.255.213:8080/
SYMPOZIUM_AGENT_URL_TARGET_CLUSTER_AGENT=http://172.18.255.214:8080/
SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT=http://172.18.255.222:8080/
SYMPOZIUM_API_TOKEN=<token from sympozium-ui-token Secret>
SYMPOZIUM_DASHBOARD_URL=http://172.18.255.212:8080   # console-proxy upstream (server-side; in prod the in-cluster svc DNS)
CLAUDE_DIR=<repo root>
RUN_LAYA_GUARD=1                  # optional: start laya-serve on 127.0.0.1:$LAYA_PORT (8095) from $LAYA_ENV (~/laya-env)
LAYA_URL=                         # or point at an existing laya-serve; unset = guard off
LAYA_API_KEY=                     # generated per run when RUN_LAYA_GUARD=1
LAYA_BLOCK_THRESHOLD=0.6
AI_CHAT_TIMEOUT=5m                # whole-chat deadline; shown by `sovctl ai config`
POOL_MODE=ondemand                # or standby; see "On-demand mode"
TARGET_CP_MODE=hosted             # or vm; see "Hosted control plane"
POOL_IDLE_TTL=1h
TARGET_FRONTDOOR_ADDR=172.18.0.1:16443
```

### Model selection and the golden set (2026-11-16)

- **One model.** `06-sympozium/model.env` holds `AGENT_MODEL`; the three Agent CRs, `values.yaml`,
  `ollama-warm.sh`, the security agent default in `run-ui.sh` and Act 4 must all name it.
  `make sympozium-model-check` fails on drift. Change it only with
  `bash 06-sympozium/set-agent-model.sh <tag>`.
- **Golden set** (`06-sympozium/golden/`, `make sympozium-golden`): a run passes only when
  `status.tokenUsage.toolCalls >= 1` and the answer contains ground truth fetched by `kubectl` at
  the same moment. `make sympozium-golden-matrix` compares the candidates and records each one's
  CPU/GPU split; the decision rule is in `golden/README.md`. **The agents still run the
  4k-context `qwen2.5:7b` until that matrix has been run and committed.**
- **Warmth** is host-level now (`snippets/host-ollama/ollama-override.conf`); the `ollama-warm`
  schedule is out of the kustomize bundle. `make sympozium-verify` is the post-install and
  post-upgrade check. The skills-webhook is no longer installed.

### `mesh-sre-agent` — Istio ambient mesh observability

Third serving agent (`06-sympozium/mesh-sre-agent.yaml`, in the `kubectl apply -k
06-sympozium/` bundle), serving on `172.18.255.222`. Answers "is the mesh healthy /
what is degraded" for **cluster2's** Istio 1.31 ambient mesh: istiod / ztunnel /
istio-cni readiness, Gateway API `Programmed` status, waypoint enrollment,
AuthorizationPolicy coverage, east-west wiring. Model `qwen2.5:7b` (not llama3.2 —
it confabulates kubectl output when a tool call fails silently).

Skills: `web-endpoint` (declarative serving) + `sre-observability` (triage playbooks)
+ `k8s-ops` (the kubectl sidecar task/chat runs actually use). All three must be
listed on the Agent CR — see the 0.10.47 propagation note in `cluster2-agent.yaml`.

**`sre-observability`'s bundled clusterRBAC covers no Istio API groups** (core, apps,
autoscaling, metrics only), so every mesh query dead-ends on "permission issue" until
`06-sympozium/agent-istio-rbac.yaml` grants read on `networking.istio.io`,
`security.istio.io`, `telemetry.istio.io`, and `gateway.networking.k8s.io` to the
`sympozium-agent` SA. Same gap and same additive-ClusterRole fix as
`agent-kubevirt-rbac.yaml` for `kubevirt.io`.

**Scope is deliberately cluster2-only, and two things enforce that** — do not assume
the SkillPack's `prometheus-query` / `loki-and-logs` skills work here:
1. cluster1's Prometheus is a **ClusterIP** Service, unreachable from a cluster2 pod.
   Kiali is a LoadBalancer (`.204`) but shows cluster1's view.
2. Agent egress is denied by default — `sandbox-restricted`'s `networkPolicy`
   (`denyAll` + `allowedEgress` for Ollama and the K8s API), reinforced by the
   `sympozium-allow-ollama` NetworkPolicy. Neither Kiali nor Prometheus is allowlisted.

Opening the metrics path needs **both** the policy and the NetworkPolicy widened —
RBAC alone will not do it.

**Do not rely on the `systemPrompt` to enforce that.** The briefing opens with a
RULE 1 telling the agent to refuse metrics questions verbatim and never estimate.
Measured on qwen2.5:7b across repeated attempts, it does **not** reliably comply: it
ignores "do not run a command", and in one run answered "we can make an educated
guess based on the availability of related metrics". It never actually emitted a
fabricated number in testing — but the guard is a nudge, not a control. Moving the
rule to the top of the prompt did not fix it. If refusal must be guaranteed, enforce
it below the model (policy `toolGating`, or egress that fails closed and is surfaced
as an error), not in the prompt. Same class of limitation as the 7B tool-calling
ceiling already noted for llama3.2.

Verify reach deterministically, never by trusting the model:
`kubectl get gateways.gateway.networking.k8s.io -A --as=system:serviceaccount:sympozium-system:sympozium-agent`

**Demo:** `06-sympozium/demo-mesh-sre.sh` drives the real agent through 7 scenes and
(with `SCENE_DIR=<dir>`) writes a transcript; `scripts/render-demo-video.sh <dir>
<out.mp4>` renders it to `docs/demo/mesh-sre-agent-demo.mp4`. Frames are HTML rendered
by headless Chrome and stitched with ffmpeg — there is no asciinema/vhs/agg on this
host. The demo re-asks a question only when the reply is *structurally* broken (empty,
or a raw tool call leaked as text); a well-formed but unhelpful answer is kept, so the
video shows the agent's real hit rate rather than a curated one.

**Explainer:** `docs/demo/sympozium-agents-explainer.mp4` is a separate 5-minute motion-graphics
overview of all three agents (platform, Agent CR anatomy, one question's path, guardrails, reach),
silent with on-screen captions. Source is a Remotion project in `video/sympozium-explainer/`
(`npm run studio` to preview, `make motion-video` to re-render; uses the host's Chrome).

**In kubeui's agent dropdown since 2026-12-15**: `HandleListAgents` now lists `Agent` CRs that
carry the `web-endpoint` skill (before, it queried the removed `SympoziumInstance` CRD and showed
only the default agent). Its URL still comes from `SYMPOZIUM_AGENT_URL_MESH_SRE_AGENT` (`.222`).

### Live demo pages (2026-12-30)

Two demos are presented from a terminal while the dashboard shows them to the audience:

| Script (`check` / `run`) | Page |
|---|---|
| `07-istio-advanced/demo-mesh-switch.sh` | Visual → Service Switch |
| `06-sympozium/demo-gpu-sre.sh` | AI → On-call Demo |

- The scripts append JSON events to `.demo-events/<demo>.jsonl` (gitignored) through
  `scripts/lib/demo-events.sh`; the backend replays and follows the file at
  `GET /api/v1/demos/{mesh-switch|gpu-sre}/events` (`handlers/demo_events.go`). Read-only: the pages
  cannot start, stop or approve anything. The demos run the same with the dashboard closed.
- Script and backend must share a host (`make ui`), not the in-cluster dashboard.
- Multicluster's "Run failover" answers 409 while the mesh demo runs (same deployments).
- To show something new, `emit <type> key=text key:=rawjson` in the script and handle the type in
  `foldDemo` (`ui/frontend/src/lib/demoEvents.ts`). Tests: `bash scripts/lib/demo-events_test.sh`.
- **Drain a remote cluster by withdrawing it first.** With a plain scale to 0 on cluster2, cluster1's
  ztunnel keeps cluster2's east-west gateway as an `echo` endpoint until the pods are fully gone (30s
  grace period) and ~40% of requests fail. Removing `istio.io/global` from cluster2's Service first moves
  the traffic in ~1s with 0 lost (measured 2026-12-30). The script does this; `restore` puts the label back.
- **The diagnosis passes only if it names the real broken image.** The 7B model invents one when it skips
  the tool call: 12 of 19 single attempts passed, and every one that ran the command was right. Hence
  `ATTEMPTS=3`. A rejected diagnosis is still possible on stage.

### Agent Studio (user-created agents, 2026-12-15)

AI mode → **Agent Studio**: the user describes agents in plain English, the backend creates them,
the user chats with one. `ui/backend/handlers/studio.go`; CLI `sovctl ai studio create|ls|rm|chat`.

- **The LLM only proposes.** Host Ollama (`STUDIO_OLLAMA_URL`, default `http://localhost:11434`;
  model `AGENT_MODEL`, which `run-ui.sh` reads from `model.env`) returns
  `{name, description, instructions, target}` under a JSON schema. The server picks everything else:
  `target` → SkillPack (`cluster2` → `k8s-ops`, `target-cluster` → `target-k8s-ops`, anything else →
  no skills), `policyRef: sandbox-restricted`, model/baseURL copied from `SYMPOZIUM_DEFAULT_AGENT`,
  a DNS-safe `studio-` name, a fixed preamble above the user's instructions; 3 agents per request,
  10 in total. The Laya guard (`guardMessage`) screens both the description and every chat message.
- **No serving endpoint.** Studio agents have no `web-endpoint` skill, so no Deployment and no MetalLB
  IP. Each chat message is one `AgentRun` built like `06-sympozium/golden/run.sh` builds them (explicit
  `agentId`, `sessionKey`, `model`, `skills`, `systemPrompt`), with earlier turns folded into `task`
  (6000-char budget). The run is deleted after its answer is read. Expect ~10-60s per message.
- **Each agent needs its own model-key Secret** (0.11+ webhook: `model key Secret "llm-credentials"
  belongs to Agent/cluster2-agent`). The studio copies the default key into
  `<agent>-llm-credentials`, owned by the Agent, so deleting the agent garbage-collects it.
- **Empty answers.** The first 3 live runs all came back with an empty `status.result`, so the handler
  now waits up to 15s for a result after `Succeeded` before it deletes the run. That is a guard, not a
  proven root cause: the next 3 runs answered, then one UI run was empty again with `toolCalls: 0` and
  ~30 output tokens (most likely the model emitting something the runner drops). The UI asks the user to
  resend. To dig in, rerun with `cleanup: keep` and read the agent container log.
- **Measured 2026-12-15** (golden rule: tool call + the `kubectl` ground truth in the answer): "how many
  pods in `kubevirt`" passed 1 of 3. All 3 runs succeeded with 1 real tool call; the failures were
  qwen2.5:7b answering in Chinese and printing its tool call as text, the same 7B limits noted above.
  The UI marks `toolCalls == 0` answers as "answered without running a tool".
- A no-skill agent still sees built-in tools; a call has no sidecar and times out (~40s), which the
  `none` preamble tries to prevent.
- In-cluster deploy: `ui/k8s/kubeui.yaml` adds Role `kubeui-agent-studio` (agents/agentruns
  get/list/create/delete, secrets get/create in `sympozium-system`) and `STUDIO_OLLAMA_URL` pointing at
  the `host-ollama` Service.

### Warm Pool (pre-deployed standby)

The backend keeps one `target-cluster` pre-built and labeled `pool.local/state=WARM`
(reconcile goroutine in `ui/backend/handlers/pool.go`). Deploy **claims** a warm standby
(relabel `CLAIMED`, refresh kubeconfig, streamed SSE) in well under a second instead of
building (~34s). Delete tears down and leaves the target stopped (no standby rebuild) until the next
Deploy; see "Delete from the UI ≠ idle delete" below. Invariant: at most one `target-cluster` at a time. Endpoint:
`GET /api/v1/cluster/pool-status` → `{state: none|building|warm|claimed, clusterReady,
lastError}`. **On by default** (since 2026-09-30): `run-ui.sh` defaults `POOL_ENABLED=true`, so the
backend auto-builds/rebuilds a standby in the background; export `POOL_ENABLED=false`
to turn it off. A pre-existing unlabeled `target-cluster` is left alone
(`reconcileDecision`: unlabeled -> none); the pool builds only once none exists. **Fixed 2026-09-18**: `POOL_STANDBY_MANIFEST` default switched from
`target-cluster-parallel.yaml` (`:latest`, which after the September upgrade still
carried the pre-upgrade k3s v1.31.4 binary) to `target-cluster-warm.yaml`, matching the
on-demand deploy path's default image; `buildStandby` now seeds the warm CA/token
secrets first, same order as the deploy path. `targetNodesReady` (used by both the pool
and the on-demand deploy path) now counts nodes by name rather than by raw count, so the
`:warm` image's ghost bake-VM node can't falsely satisfy "2 nodes Ready" — same bug as
the phase-timings.sh/time-to-ready.sh ghost-node finding above, confirmed live in this
code path too. Re-measured claim time, 3 runs: 1.059s / 0.467s / 0.465s — median
**467ms** (a June figure of 194ms had gone unverified; see
`book/chapters/09-warmth-is-mandatory.md`). Demo-only (fixed CA/token, single cluster).

### On-demand mode (wake on access, delete when idle)

`run-ui.sh` defaults `POOL_MODE=ondemand` (since 2026-10-13); export `POOL_MODE=standby`
for the always-built standby above. In on-demand mode no `target-cluster` exists while
nobody uses it, the first access builds one, and the pool controller deletes it after
`POOL_IDLE_TTL` (default `1h`) without use. **Measured cold wake, first `kubectl` to
answer: 15.3 / 15.3 / 15.7s** (both nodes Ready ~20.5s). Idle delete takes ~14s.

- **Front door** (`ui/backend/handlers/activator.go`): the backend listens on
  `172.18.0.1:16443` (`TARGET_FRONTDOOR_ADDR`), exposed as `172.18.255.223:6443` by a
  selectorless Service + EndpointSlice (`ui/k8s/target-frontdoor.yaml`, applied by
  `run-ui.sh`). API up: raw TCP splice to `.215`. API down: it terminates TLS with a cert
  minted from `warm-ca/server-ca.key`, requires a client cert from the warm client CA,
  starts the build, holds the request, then answers `503` + `Retry-After`, which
  client-go retries by itself. The cluster stays on `.215`; its own nodes and the CAPI
  controllers use that address constantly, so traffic there is not a usage signal.
- **"Use"** = traffic through `.223`, Deploy, or chat to `target-cluster-agent`. The
  published `target-cluster-kubeconfig` and the `sympozium-system/target-cluster-kubeconfig`
  Secret point at `.223` with `tls-server-name: 172.18.255.215` (`publishTargetKubeconfig`
  in `cluster_deploy.go`); the backend's own `/tmp/target-cluster-kubeconfig` stays
  direct so its polling does not count. Every backend read of the target (target-status, mesh topology, cross-cluster
  probes) must go through `backendTargetKubeconfig()`, which never returns the `.223` copy: before
  2026-10-28 they fell back to it once the idle delete removed `/tmp`, and woke the cluster right back up. **`kubectl` straight at `.215` neither wakes the
  cluster nor keeps it alive**, and `make verify` rewrites the repo-root file to `.215`.
- **Delete from the UI ≠ idle delete.** A UI Delete (`POST /cluster/delete` or
  `DELETE /cluster/target-delete`) marks the target **stopped**: the ConfigMap
  `default/kubeui-target-state` (so it survives a backend restart), surfaced as `stopped` in
  `pool-status`. While stopped nothing brings it back: the front door answers
  `503 "deleted from the UI; Deploy it again"` with **no** `Retry-After` (kubectl fails at once
  instead of retrying), chat to `target-cluster-agent` does not wake it, and the standby pool
  does not rebuild (in either `POOL_MODE`). Only **Deploy** clears it. An idle delete does not
  set it, so the next access still wakes the cluster (verified 2026-10-21: refused in 0.2s
  while stopped, the flag kept across a restart, Deploy 11s, idle delete then wake 12.3s).
  To clear it by hand: `kubectl delete cm kubeui-target-state`.
- **Idle timer is settable from the UI** (Cluster Manager → "Auto-delete after idle": 15 min-4 h presets,
  custom 1-1440 min, or Never): `PUT /api/v1/cluster/pool-settings {"idleTTLSeconds": N}` (0 = never). It
  overrides `POOL_IDLE_TTL`, persists in ConfigMap `default/kubeui-pool-settings` (delete it to fall back to
  the env value), and does not reset the idle clock, so a TTL below the current idle time deletes on the next
  tick. The header badge shows live state (Up / Waking / Deleting / Asleep / Stopped) from `pool-status` on every page.
- **A teardown needs the CAPK controller.** If it is down (e.g. `ImagePullBackOff` on
  `capk-manager:*-kubeui2` after a host restart moved the registry IP: fix with `make registry-fix`; the backend now does this itself, see below), the
  Cluster sits in `Deleting` forever while its VMs and Nodes stay up. `pool-status` reports `deleting` +
  `deletingSeconds` (UI: "Deleting (stuck)" after 3 min) and the pool controller waits rather than
  rebuild-looping (before 2026-10-23 it re-ran a 120s delete + apply every tick, which also blocked idle deletes).
- **Registry self-heal** (`handlers/registry_heal.go`, 2026-10-28): every 30s, and right before each
  target-cluster apply, the backend looks for pods stuck in `ImagePullBackOff`/`ErrImagePull` on an image
  from `REGISTRY_ALIAS`. If it finds any, it re-runs `scripts/fix-registry-hosts.sh` and deletes the stuck
  ReplicaSet-owned pods (virt-launcher pods are left to kubelet). At most once per 2 min. It needs `docker`,
  so it works only when the backend runs on the host (`run-ui.sh`), not in-cluster. Failed `kubectl` calls
  now put their last stderr line in `pool-status.lastError`, which survives retries until a build succeeds.
- Only clusters labeled `pool.local/state` are reaped; an unlabeled one is left alone.
  The idle clock is in memory and restarts with the backend.
- The kubeconfig survives a delete in this mode (it is what the next access wakes with).
  That works only on the warm path, whose fixed CAs keep an old client cert valid.
- **Needs the backend running**: with `run-ui.sh` stopped, `.223` does not answer and
  nothing is deleted. An access during a teardown waits for it and misses 20s.
  Non-client-go clients get one `503` on a cold wake and must retry.

## Infrastructure Conventions

### CAPI / KubeVirt

- CAPI provider: `CAPK` (Cluster API Provider KubeVirt)
- Control plane: `KThreesControlPlane` (k3s)
- Target cluster network: pods `10.42.0.0/16`, services `10.43.0.0/16`
- VMs use bridge networking; each VM gets a unique pod IP

### Istio Ambient Mode

- No sidecar proxies — uses ztunnel (L4 mTLS) + istio-cni-node DaemonSet
- Cross-cluster traffic via `ServiceEntry` resources mapping hostnames to MetalLB IPs
- mTLS terminates at cluster edge; cross-MetalLB traffic is plain HTTP

### Container Registry

- Local registry: `172.18.0.2:5000` (insecure)
- Golden image: `172.18.0.2:5000/ubuntu-noble-k3s:latest`

## Streaming Pattern

All long-running operations (deploy, delete, Istio install) use **Server-Sent Events (SSE)**:

**Backend:** writes `data: <json>\n\n` lines; sends `data: [DONE]\n\n` when complete.

**Frontend (`api.ts`):** `AsyncGenerator` functions read the SSE stream and `yield` parsed `DeployLogEntry` objects. The UI consumes these with `for await...of`.

**Log entry types:** `step | info | success | error | warn | done`

## Kubernetes Deployment

The UI is deployed to the `kubeui` namespace on cluster2 (`ui/k8s/kubeui.yaml`):

- `ServiceAccount`: `kubeui-backend` with `ClusterRole` granting read access to nodes, pods, namespaces, events, VMs, DataVolumes, CAPI resources
- Backend deployment + frontend served as static files or separate container
- Frontend `LoadBalancer` at `172.18.255.211`

## Common Pitfalls

- **Kubernetes/Istio/k3s upgraded 2026-09-16**: cluster1 + cluster2 Kind node image
  1.35.0 -> **1.37.0** (`kind` CLI also bumped 0.31.0 -> 0.33.0 to get that image as
  its default), Istio 1.30.3 -> **1.31.0**, target-cluster k3s v1.31.4+k3s1 ->
  **v1.37.0+k3s1**, `ui/backend`'s `client-go`/`k8s.io/api`/`apimachinery` 0.36.2 ->
  **0.37.0**. Both Kind clusters were fully deleted and recreated (no in-place Kind
  upgrade path exists) — everything downstream was rebuilt from scratch: KubeVirt
  v1.9.0 + CDI v1.66.0 and the `cluster1`/`cluster2` Kind clusters themselves
  (**these are NOT created by any script in this repo** — they're manual
  prerequisites per the README, easy to forget when reproducing this), MetalLB,
  CAPI/CAPK/cluster-api-k3s providers, the `:warm` golden
  image, target-cluster, all of `07-istio-advanced` (prereqs through act5), and
  Sympozium 0.10.75. Full re-verification: `make istio-adv-verify` 22/22,
  `make verify` clean, live chat completions through all three Sympozium agents.
  **No Istio release supports Kubernetes 1.37 yet** (checked 1.31.0's own announcement
  — tested range is still 1.32-1.36) so this combination is running deliberately
  unsupported; it happened to pass every check here, but re-verify before trusting
  that a future patch bump keeps it that way. **2026-09-30:** Istio 1.31.0 → 1.31.1
  and Sympozium 0.10.75 → 0.10.87 in place (Kubernetes stays 1.37.0: no
  `kindest/node` or k3s build of 1.37.1 exists yet). Upgrade notes are in the
  `install-sympozium.sh` header. Findings from the rebuild:
  1. **`bake-common.sh`'s documented `K3S_VERSION` override never controlled the
     bake.** The version that actually reaches the VM is a second, independent
     hardcoded literal inside the embedded `/usr/local/bin/bake.sh` cloud-init
     content (that block is written to the VM verbatim; the outer bash variable
     never reaches it). Both literals are now `v1.37.0+k3s1` and commented to stay
     in sync by hand.
  2. **The registry survives cluster deletion** (it's a separate container, not
     inside either Kind cluster) but that means its `ubuntu-noble-k3s:latest`/
     `:warm`/`:preinit` tags keep whatever was baked into them — after this bump
     they still had the **old k3s v1.31.4 binary** until explicitly rebaked.
     `ensure-warm-image`/`pre-pull-*` only check tag *presence*, not version, so
     they would have silently reused the stale image. Rebaked `:warm` for the
     default path; **`:latest`/`:preinit` (the `target-cluster-lite/full/parallel`
     legacy paths) were NOT rebaked** and still carry the old k3s binary — rebake
     with `make bake-image build-containerdisk-preinit pre-pull-preinit` (and the
     plain non-preinit equivalent for `:latest`) before using those paths.
  3. **The k3s bootstrap/control-plane CAPI providers (still v0.3.0, unchanged)
     ship a dead `kube-rbac-proxy` image** (`gcr.io/kubebuilder/kube-rbac-proxy:v0.16.0`,
     `ImagePullBackOff: not found`). Both provider Deployments sit at 1/2 ready
     forever, `02-capi-init/init-management-cluster.sh`'s own readiness waits
     silently time out into their `|| true` fallback (so `make capi-init` reports
     success anyway), and the first `target-cluster` deploy fails opaquely on
     `failed calling webhook ...kthreescontrolplane: connection refused` (the
     mutating webhook that image would have served never started). Fixed by
     patching both Deployments' `kube-rbac-proxy` container to
     `quay.io/brancz/kube-rbac-proxy:v0.16.0` (confirmed pullable, and what the
     equivalent Deployments ran successfully before this rebuild) — now done
     automatically by `init-management-cluster.sh` right after `clusterctl init`.
  4. **`scripts/configure-kubevirt-perf.sh`'s auto-run from `init-management-cluster.sh`
     can be skipped entirely if `init-management-cluster.sh` itself is killed before
     reaching that step.** During the 2026-09-16 rebuild this was first misdiagnosed as
     a race with KubeVirt's own operator still initializing — the evidence doesn't
     support that: the setup script's own readiness waits for the k3s providers
     (finding 3, stuck on the dead proxy image) can each run up to 600 seconds, and the
     agent invocation running the script that day was under a 590-second time limit,
     which killed it mid-wait, before it ever reached the `configure-kubevirt-perf.sh`
     call at the end — and because the output was piped through `tail`, the run still
     reported success (the exit code belonged to `tail`, not the killed script). Corrected
     2026-09-18; see `book/chapters/17-the-day-we-upgraded-everything.md`. Regardless of
     cause, verify `supportContainerResources` actually landed
     (`kubectl get kubevirt kubevirt -n kubevirt -o jsonpath='{.spec.configuration.supportContainerResources}'`)
     after any fresh `make capi-init`; re-run `make kubevirt-perf` by hand if empty.
  5. Fresh `AgentRun`s created concurrently by `fix-web-proxy-image.sh` can race
     into a terminal `Failed` phase (`"server Deployment not found"`) — same
     "controller does not retry a terminal Failed run" gap noted elsewhere in this
     file. `kubectl delete agentrun <name>-web-endpoint` and let the controller
     regenerate it.
  6. **The `ubuntu-noble-dv` base-image DataVolume above IS created by a script —
     `scripts/import-base-images.sh` — contradicting an earlier version of this
     paragraph.** It also creates a second, minimal base image, `ubuntu-minimal-noble-dv`
     (source for `make bake-image-minimal-preinit`), which was **not** re-imported on the
     rebuilt cluster2 and is still missing as of 2026-09-18. The script itself is sound
     (idempotent, gated on DV `Succeeded`) but isn't wired into the Makefile, the README,
     or any other doc on the normal setup path — it's mentioned only in
     `docs/sub-60s-cluster-strategy.md`, a post-mortem about a different problem. Run it
     by hand after any Kind rebuild: `./scripts/import-base-images.sh` (~3 min, ~900 MB).
- The backend uses `go run .` in development — no pre-compilation needed
- The `CLAUDE_DIR` env var is passed to the backend so it can find repo scripts (e.g., for `kubectl apply`)
- `target-cluster-kubeconfig` is a plain file in the repo root — used by `make istio` and verification scripts
- If Sympozium serving Services aren't reachable, run `make sympozium-lb` to (re)patch them to LoadBalancer
- `target-cluster-agent`'s tools reach the target cluster via the `sympozium-system/target-cluster-kubeconfig` Secret (mounted by the `target-k8s-ops` SkillPack). The target CA changes on every redeploy, so a stale Secret makes the agent's `kubectl` fail TLS (`x509: unknown authority`) **silently** — llama3.2 then confabulates plausible namespace output. `06-sympozium/refresh-target-kubeconfig.sh` re-syncs it and is auto-invoked by `04-verify/verify-cluster.sh` (`make verify`), the UI deploy (`cluster_deploy.go`), and the warm-pool claim (`pool.go`). Detect staleness by comparing the CA sha of the Secret vs `target-cluster-kubeconfig`; verify reach **deterministically** (never trust the model) with a pod in `sympozium-system` mounting the Secret and running `KUBECONFIG=/etc/target-kube/kubeconfig kubectl get ns`.
- **FIXED UPSTREAM in 0.10.47.** The web-proxy now runs correctly with
  `readOnlyRootFilesystem: true` (verified: both serving pods `1/1 Running`, 0 restarts,
  under exactly the condition that used to crash them). `fix-web-proxy-rootfs.sh` is
  retirable. Original 0.10.38 description follows.
- Sympozium's `web-proxy` image crashes forever under `readOnlyRootFilesystem: true` (exit 2, zero log output, every ~30s) — the CRD has no securityContext override, so `install-sympozium.sh`/`demo-sympozium.sh` patch each `<instance>-web-endpoint-server` Deployment via `06-sympozium/fix-web-proxy-rootfs.sh` after applying. If a `SympoziumInstance` you add manually shows `0/1` endpoints and endless restarts, run that script against its Deployment.
- The `sympozium-node-probe` DaemonSet (hostNetwork) checks `127.0.0.1:11434` to detect a local Ollama and populate `sympozium.ai/inference-*` node annotations (drives the Sympozium dashboard's Gateway/hardware view) — same host-vs-in-cluster reachability gap as the agent traffic path (see AI Integration section). Fix = an iptables OUTPUT DNAT rule (`127.0.0.1:11434` → `172.18.0.1:11434`) in the Kind node's netns, applied two ways: `06-sympozium/fix-node-probe-loopback.sh` (`make sympozium-fix-node-probe`, instant one-shot via `docker exec`) and `06-sympozium/node-probe-loopback-ds.yaml` (in the kustomize bundle; privileged hostPID DaemonSet that re-asserts the rule every 60s via `nsenter`, so it survives node-container/host restarts — the one-shot alone was lost on reboot and silently blanked the Gateway panel again).
- The `sympozium-llmfit-daemon` (hardware view / model-fit in the Sympozium dashboard) detects NVIDIA GPUs by shelling out to `nvidia-smi`, which doesn't exist in its container (and couldn't run: no NVML lib, no `/dev/nvidia*` in the pod) — so the NVIDIA entry gets `vram=null` and the AMD iGPU (read from sysfs `mem_info_vram_total`, ~0.5Gi carve-out) is reported as the primary GPU instead. `install-sympozium.sh` runs `06-sympozium/fix-llmfit-nvidia-smi.sh` (`make sympozium-fix-llmfit-gpu`): it captures real answers from the host's `nvidia-smi`, writes a replay shim into the Kind node at `/opt/llmfit-shim/`, and mounts it into the daemon at `/usr/local/sbin` (NOT `/usr/local/bin` — that holds the `llmfit` binary). Shim values are static; re-run after node recreation or GPU/driver changes.
- The Sympozium dashboard (172.18.255.212:8080) shows **no agents/runs/schedules/ensembles** until you switch its namespace picker (header dropdown) to `sympozium-system` — the frontend appends `?namespace=<localStorage sympozium_namespace>` to every API list call and defaults to `default`, where nothing lives. The choice persists in localStorage per browser; there is no server-side default-namespace knob (verified against the v0.10.38 apiserver binary). Console shortcut: `localStorage.setItem('sympozium_namespace','sympozium-system'); location.reload()`.
- **The `web-endpoint` SkillPack hard-codes `web-proxy:latest`, a MUTABLE tag.** The
  control plane is pinned but that tag is not, so it drifts to a newer web-proxy which
  then crash-loops with **exit code 2 and zero log output**, ~every 30s, forever — never
  binding :8080, with liveness/readiness reporting connection refused and nothing in
  events or logs naming the cause. Observed at ~5,680 restarts before diagnosis. Fix:
  `06-sympozium/fix-web-proxy-image.sh` (pins the sidecar to the installed chart
  version, purges the node's cached `:latest` since `pullPolicy: IfNotPresent` would
  reuse it, and deletes the serving AgentRuns so the controller regenerates the
  Deployments). Re-run `./sympozium-lb-setup.sh` afterwards — regenerated Services come
  back as ClusterIP and lose their MetalLB IPs.
- **`172.18.0.2:5000` is a registry ALIAS, and only containerd can resolve it.**
  docker gives `172.18.0.2` to whichever container joined the kind network first —
  here that is `cluster2-control-plane`, not the registry (which sits at `172.18.0.4`
  and publishes to the host on `localhost:5000`). Image pulls work because
  `scripts/fix-registry-hosts.sh` writes `/etc/containerd/certs.d/<alias>/hosts.toml`
  on each node, but **that mapping is containerd-only** — any plain HTTP client
  dialing the alias gets connection refused. This silently broke the UI's Registry
  tab (`{"error":"failed to connect to registry"}`, status `disconnected`) from both
  the host and in-cluster. `ui/backend/handlers/registry.go` now splits the two
  concepts: `REGISTRY_URL` is where it dials, `REGISTRY_ALIAS` is what it displays
  (the alias is what image references use, so it is what a user needs to see).
  `run-ui.sh` prefers `localhost:5000` (published port, stable across IP drift) and
  falls back to the container's live kind-network IP. `ui/k8s/kubeui.yaml` sets both
  explicitly — its `REGISTRY_URL` holds a real IP that **drifts**, so re-check it if
  the tab shows "disconnected" after a docker or host restart.
- **Upgrading the Sympozium chart:** apply the `sympozium-crds` chart first (Helm never
  upgrades CRDs in `crds/`), then `helm upgrade --server-side=true --force-conflicts`.
  Note `--server-side=true` **with a value** — Helm 4 made the flag take an argument, so
  a bare `--server-side --force-conflicts` fails with `invalid/unknown release
  server-side apply method: --force-conflicts`. `--force-conflicts` is required because
  the controller mutates its own built-in SkillPacks (`spec.sidecar.mountWorkspace`).
- **The "helm install silently drops built-in SkillPacks" pitfall is an admission race,
  not a drop.** Revision 1 of this release recorded: `failed calling webhook
  "vskillpack.sympozium.ai": dial tcp ...: connection refused` — the chart applies its
  SkillPacks before its own validating webhook is serving. On the 0.10.47 upgrade, with
  the webhook already running, all 11 SkillPacks landed with nothing missing.
- `make pre-pull` dramatically speeds up VM provisioning by pre-loading the container disk on Kind nodes
- `06-sympozium/labs/` — hands-on labs for each Sympozium capability (serving API, AgentRun, schedules, policies, MCP tools, ensembles, model fit); see `labs/README.md`. **Load-bearing finding from these labs:** `SympoziumInstance` has no controller reconciling it on this installed version (0.10.38) — only the separate `Agent` CRD is. `cluster2-agent`/`target-cluster-agent` work because they have both objects sharing a name; any new agent needs an `Agent` CR (not just a `SympoziumInstance`) or `AgentRun`/`SympoziumSchedule` reference to it fails admission. This affects how "Architecture Constraints" rule #4/#7 in `Sovereign_Cloud_Agentic_Strategy.md` (which assume `SympoziumInstance.spec.policyRef` binds policy) actually get satisfied in practice — `policyRef` must live on the `Agent` object to take effect. **Both agents are now committed as `Agent` CRs** (in `06-sympozium/{cluster2-agent,target-cluster-agent}.yaml`, alongside the kept `SympoziumInstance` which kubeui's dropdown lists), carrying model, `policyRef`, the environment briefing (`spec.memory.systemPrompt`), and `skills: [web-endpoint]`. **Declarative serving:** `web-endpoint` SkillPack has `sidecar.requiresServer: true`, so listing it in the Agent's `spec.skills` makes the AgentRun controller create the `mode: server` run + `<name>-web-endpoint-server` Deployment — no SympoziumInstance needed (on the migrated cluster a legacy Instance-owned serving run of the same name exists; the controller respects it, no duplicate). So `make sympozium-install` on a clean cluster now stands up briefed, serving agents unaided.
- **SUPERSEDED (was true on 0.10.38; the cluster now runs 0.10.47).** On 0.10.47 the
  apiserver DOES copy an Agent's `spec.skills` onto runs it creates, so the fix is to
  declare tool SkillPacks on the `Agent` CR — which `06-sympozium/{cluster2-agent,
  target-cluster-agent}.yaml` now do (`k8s-ops` / `target-k8s-ops` alongside
  `web-endpoint`). **The upgrade briefly made this worse before it made it better:**
  with only `web-endpoint` declared, chat runs got a non-empty `spec.skills` containing
  just a serving sidecar, which a `task`-mode run ignores — and non-empty meant the
  `skills-webhook`'s "inject only when `spec.skills` is empty" guard never fired, so
  pods came up with no tool sidecar at all. The `skills-webhook` is now redundant and
  can be retired; it is still deployed and harmlessly no-ops. Verified after the fix: a
  `POST /api/v1/runs` chat run returned the real node name `cluster2-control-plane`.
  Original 0.10.38 description follows.
- **Chat/dashboard AgentRuns get no skill sidecar, so tool calls silently go nowhere** ("It seems there might be an issue with the skill sidecar..." is the model giving up, not a real sidecar crash). Root cause: `POST /api/v1/runs` (what the dashboard chat and kubeui's `/api/ai/chat` proxy both create runs through) never sets `spec.skills` — nothing in 0.10.38 propagates an agent's tools into runs spawned on its behalf. A run without `spec.skills` gets only the `agent` + `ipc-bridge` containers, no `k8s-ops` sidecar to execute `kubectl`/`virtctl`. Fixed by `06-sympozium/skills-webhook/`: a mutating admission webhook (`MutatingWebhookConfiguration agentrun-skills-injector`, `failurePolicy: Ignore`) that patches `spec.skills` onto CREATEd AgentRuns when `spec.mode == "task"` and `spec.skills` is empty, choosing the SkillPack **per agent** via `INJECT_SKILL_MAP` (default `cluster2-agent=k8s-ops,target-cluster-agent=target-k8s-ops`). `cluster2-agent` gets `k8s-ops` (in-cluster SA → cluster2 API); `target-cluster-agent` gets `target-k8s-ops` (mounts the `target-cluster-kubeconfig` Secret → reaches *inside* the target k3s cluster at `172.18.255.215:6443`). Deploy: `06-sympozium/skills-webhook/build-and-deploy.sh` (builds the Go binary + image, `kind load docker-image` into cluster2, applies `deploy.yaml`; TLS via a self-signed cert-manager `Issuer`+`Certificate`, CA auto-injected via `cert-manager.io/inject-ca-from`). Verified: a `curl POST /api/v1/runs` with no `skills` field came back with real `kubectl get nodes` output instead of the sidecar-error text. Separately, weaker local models (llama3.2) can still emit a malformed tool call as raw text even with the sidecar present — that's the existing 7B tool-calling limitation, not this bug.
- **STALE as of a from-scratch rebuild against the currently-published chart**: `sympoziuminstances.sympozium.ai` is no longer shipped as a CRD at all (verified absent on chart versions 0.10.38 through 0.10.47 pulled fresh from `https://deploy.sympozium.ai/charts`) — applying one now fails admission outright (`no matches for kind "SympoziumInstance"`). The `SympoziumInstance` documents in `cluster2-agent.yaml`/`target-cluster-agent.yaml` referenced above have been removed; only the `Agent` CRs remain. kubeui's agent dropdown (`ui/backend/handlers/ai.go` `HandleListAgents`) used to query the (now-nonexistent) CRD and fall back to just `SYMPOZIUM_DEFAULT_AGENT`; fixed 2026-12-15 to list serving `Agent` CRs. `install-sympozium.sh` pinned `--version 0.10.38` at the time; that pin has since moved to 0.10.47 and then 0.10.57 (see the dated entry below) as each was verified against this file. Chart upgrades should be re-verified against this file before trusting it blind — do not assume `latest` is safe just because a past jump was.
- **Upgraded 0.10.47 -> 0.10.57 (2026-09-09, latest published at the time).** CRDs and
  `Agent`/`AgentRun.spec.skills`/`policyRef` schemas are unchanged (purely additive:
  `agentruntimes`, `agentrunturns`, `cellntools(submissions)`, `harnesssessions`,
  `workspacesessions` CRDs; `celln` stays `enabled: false` by default). Three things broke
  on the way, all now handled by `install-sympozium.sh`'s comment block and
  `06-sympozium/values.yaml`:
  1. A NEW chart-templated `sympozium-agent` ServiceAccount collided with the one the
     controller had already created out-of-band (no Helm ownership annotations) — `helm
     upgrade` refused to adopt it until labeled/annotated by hand. Confirmed harmless to
     adopt in place (no deletion, no UID change, no interruption to the 3 pods actively
     using it) and confirmed **all subjects across the chart's RoleBindings, and this
     repo's own additive `agent-kubevirt-rbac.yaml`/`agent-istio-rbac.yaml`, still target
     the literal name `sympozium-agent`** — the rbac.yaml comment about per-run
     `sympozium-run-*` accounts describes a template/annotation-copy pattern (for external
     cloud workload identity federation) that is not wired into normal AgentRun pod
     creation; verified via the actual `spec.serviceAccountName` on live pods before and
     after, and via the deterministic Istio/KubeVirt RBAC checks below.
     **SUPERSEDED by the 0.10.75 entry below: this stopped being true somewhere in
     0.10.58-0.10.75. Don't trust "all skill sidecars run as `sympozium-agent`" without
     re-checking `spec.serviceAccountName` on a live run pod.**
  2. `helm upgrade --wait` polls every `MCPServer`'s custom status, including `postgres`
     (an intentionally `Suspended`, never-configured example) — `--wait` times out on it
     regardless of chart version. Not a regression; drop `--wait` and verify manually.
  3. **0.10.57 defaults `nats.auth.enabled: true`** and wires `NATS_USERNAME`/`PASSWORD`
     into the controller and llmfit-daemonset — but the built-in `web-endpoint` SkillPack's
     sidecar env (`EVENT_BUS_URL` only) was never updated to match. Every served agent's
     web-proxy dialed NATS unauthenticated, was rejected (`nats` pod log: `authentication
     error`), and crash-looped with **exit 2, zero log output** — the same failure
     signature as the `:latest` tag-skew landmine and the old `readOnlyRootFilesystem` bug,
     a third distinct root cause behind the identical symptom. Fixed by setting
     `nats.auth.enabled: false` in `06-sympozium/values.yaml` (NATS is ClusterIP-only,
     never exposed via MetalLB — same demo-simplicity trade-off as the fixed CAs
     elsewhere). Re-evaluate if a future chart version wires the SkillPack correctly.
  As a byproduct, this also silently fixed `target-cluster-agent`'s **separate,
  unrelated, 11-day-old** crash loop (created 2026-08-29 under 0.10.47, before
  `nats.auth` existed at all — so a different cause, most likely the same
  `readOnlyRootFilesystem` class of bug already fixed upstream for the other two agents
  but never picked up because that pod was never recreated) — `fix-web-proxy-image.sh`'s
  mandatory post-upgrade re-pin regenerates all three serving AgentRuns, which recreated
  it too. Verified end-to-end: real `POST /v1/chat/completions` -> real model response
  through `cluster2-agent`, plus `kubectl get gateways.gateway.networking.k8s.io -A
  --as=system:serviceaccount:sympozium-system:sympozium-agent` and the KubeVirt
  equivalent both still resolve.

- **Upgraded 0.10.57 -> 0.10.75 (2026-09-16, latest published at the time).** `Agent`/
  `AgentRun.spec.skills`/`policyRef` schemas unchanged again. CRD/RBAC diff is purely
  additive (`cellnexecutionpolicies`, `cellnruntimeprofiles`, `clustercellntools`,
  `modelconnections` CRDs for the new Celln-fleet + model-gateway features, both
  `enabled: false` by default and untouched by `06-sympozium/values.yaml`) plus a real
  upstream bug fix (generated NATS `control-password`/`bridge-password` could start with
  a digit, which `nats.conf` parses as a number/duration and refuses — passwords are now
  letter-led). `helm upgrade --server-side=true --force-conflicts` (no `--wait`, per the
  0.10.57 entry above) went through clean with **zero SA-adoption conflict** — that part
  of the 0.10.57 upgrade doesn't recur once the SA carries Helm's ownership annotations.
  One real breaking change, found only by testing (not visible in the template/CRD diff —
  it's a controller runtime behavior change): **AgentRun task pods now run as a per-run
  ServiceAccount** (`sympozium-run-<agentrun-name>`, controller-created, owned by the
  `AgentRun`, deleted with it) **bound to a matching per-run `Role`+`RoleBinding` pair**
  (`sympozium-skill-<skillpack>-<agentrun-name>`, namespaced `Role` — not a `ClusterRole`,
  so aggregation-by-label isn't an option) — not the shared `sympozium-agent` SA every
  skill sidecar used to run as. Confirmed via `kubectl get sa
  sympozium-run-<real-run-name> -n sympozium-system -o yaml` (fresh SA,
  `ownerReferences` -> the `AgentRun`) and cross-checked against every `RoleBinding` in
  the namespace: runs created before this upgrade still show `sympozium-agent` as the
  subject, every run created after show `sympozium-run-<name>`. This silently broke
  `agent-istio-rbac.yaml` and `agent-kubevirt-rbac.yaml` (both bound only the literal
  `sympozium-agent` subject): `mesh-sre-agent`'s live tool calls degraded to `qwen2.5:7b`
  confabulating a "permission issue" writeup, while the old verification command —
  `kubectl get gateways.gateway.networking.k8s.io -A
  --as=system:serviceaccount:sympozium-system:sympozium-agent` — kept reporting success,
  because it was checking an identity the running pods no longer used. Caught only by
  driving a real `/v1/chat/completions` call end-to-end and getting a wrong answer, per
  the "verify deterministically, never trust the model" rule in the `mesh-sre-agent`
  section above — the deterministic-looking check was itself checking the wrong subject.
  Fixed by rebinding both `ClusterRoleBinding`s to the `system:serviceaccounts:
  sympozium-system` Group instead of the one SA name, so every current and future
  per-run SA inherits the grant with no per-run maintenance. Verified with
  `--as=system:serviceaccount:sympozium-system:sympozium-run-<real-run-name>` (the actual
  identity a live pod carries — get this from a live pod's `spec.serviceAccountName`, not
  assumed) and a live `mesh-sre-agent` chat completion whose reported gateway
  (`istio-eastwest`, `172.18.255.221`, `Programmed: True`) matched real cluster state.
  Also cleared two pre-existing, upgrade-unrelated `CrashLoopBackOff`s on
  `mesh-sre-agent-web-endpoint-server` and `target-cluster-agent-web-endpoint-server`
  (600+ restarts each, exit 2, zero log output — present before this upgrade started, same
  symptom class as the `:latest` tag-skew and `nats.auth` landmines but not diagnosed
  further since the mandatory post-upgrade `fix-web-proxy-image.sh` re-pin regenerates the
  serving `AgentRun`s regardless, same as it did for the 0.10.47 -> 0.10.57 jump).
  **Re-run the per-run-SA check after any future chart bump** — this identity model is new
  enough in this chart's history that it could change shape again, and the failure mode
  (a stale `--as=sympozium-agent` check reporting healthy while real traffic breaks) won't
  announce itself.

- **Fourth cause of the web-proxy "exit 2, zero log output" crash loop (found 2026-10-23, chart 0.10.87):
  NetworkPolicy.** Serving pods are labeled `sympozium.ai/component=agent-server`, but the chart's NATS
  egress rule (`sympozium-web-proxy-allow-ingress`) selects `component=web-proxy`, and the Egress policies
  that do select them (`sympozium-allow-otel`, `sympozium-allow-ollama`) omit port 4222. The web-proxy then
  blocks forever in JetStream `ensureStream` before binding :8080 and the liveness probe kills it; all
  three agents had ~2,900 restarts over 23 days and chat failed with "no route to host". Fixed by
  `06-sympozium/agent-server-allow-eventbus.yaml` (in the kustomize bundle). How it was found, for the
  next time this symptom appears: `kill -QUIT` the web-proxy PID from the Kind node (Go prints every
  goroutine's stack to the container log), and NATS `/connz` on :8222 to see whether the pod connects at all.
- **Chat works, but the 7B models' tool calls are a coin flip.** Measured 2026-10-23 with identical
  questions: `cluster2-agent` and `target-cluster-agent` (both `qwen2.5:7b`) each made a real tool call
  in 1 of 3 runs; the rest printed the kubectl command as text, or invented output. `llama3.2` (the old
  `target-cluster-agent` model) emitted malformed tool-call JSON as its answer. Check `toolCalls` in the
  AgentRun's `status.tokenUsage`, never the reply text.
- **`helm install sympozium` silently drops some of the chart's built-in `SkillPack` resources** (kind: SkillPack, labeled `sympozium.ai/builtin: "true"` — observed: `web-endpoint`, `k8s-ops`, `code-review`, `incident-response`, `llmfit`, `memory`, `sre-observability`, `subagents`) even on a clean install with `--wait` reporting success and `helm get manifest` showing them as part of the release. Other kinds in the same chart (`SympoziumPolicy`, etc.) were not observed to be affected. Symptom: an `Agent` with `skills: [{skillPackRef: web-endpoint}]` gets an `AgentRun` stuck `Failed` with `"no sidecar with requiresServer=true found"` — no `<name>-web-endpoint-server` Deployment ever appears, so `sympozium-lb-setup.sh` has nothing to expose and the AI tab has no serving endpoint to call. Fixed by `06-sympozium/fix-missing-builtin-skillpacks.sh` (auto-run by `install-sympozium.sh` as step `2a/5`): diffs `helm get manifest`'s builtin-labeled SkillPacks against what's actually in-cluster and re-applies whatever is missing; idempotent. After it runs, delete any AgentRuns stuck `Failed` from before the SkillPack existed (`kubectl delete agentrun <name>-web-endpoint -n sympozium-system`) so the controller recreates them — it does not retry a terminal `Failed` run on its own.
