# Live Demo Pages Implementation Plan

> **For agentic workers:** execute inline with superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Dashboard pages that show the two terminal-run demos live to an audience.

**Architecture:** The scripts append JSON events to `.demo-events/<demo>.jsonl`. A read-only SSE endpoint replays and follows that file. Two React pages fold the events into view state.

**Tech Stack:** bash 5, Go stdlib, React 19 + Tailwind v4. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-30-live-demo-pages-design.md`

## Global Constraints

- Demo names: `mesh-switch`, `gpu-sre`. Nothing else is served (404).
- Event writing must never change a script's output, exit code or timing in a way the presenter notices.
- The dashboard cannot start, stop or approve anything.
- FAIL, rejected and interrupted are always shown.
- Do not commit; the user has not asked for commits. The tree holds unrelated edits.
- Do not restart the user's running `make ui`.

## Review Focus

- Script killed with SIGKILL: the page says interrupted, not "running" forever. (Task 2)
- Second run while the page is open: the page resets, with no mixing of runs. (Task 2)
- Agent answer with quotes, newlines or Unicode: arrives intact. (Task 1)
- Half-written line when the backend reads: not delivered until complete. (Task 2)
- Events directory not writable: the demo still runs. (Task 1)

## Task 1: Event library

**Files:** create `scripts/lib/demo-events.sh`, `scripts/lib/demo-events_test.sh`; modify `.gitignore` (`.demo-events/`).

**Produces:** `demo_events_start <demo>`; `emit <type> [key=string | key:=rawjson]...`; `demo_events_end <PASS|FAIL|interrupted>` (first call wins). `emit` is a no-op before `demo_events_start`. Directory: `$DEMO_EVENTS_DIR`, default `<repo>/.demo-events`. Every event has `type` and `t` (epoch ms); `start` also has `pid`. A new run replaces the file (new inode).

- [ ] Test: quotes, backslash, newline, tab, ESC and Unicode round-trip through `jq`; raw values stay numbers; the second `start` leaves one run; the second `end` is ignored; an unwritable directory gives exit 0 and no output.
- [ ] Run it and see it fail; implement; run it and see it pass.

## Task 2: Backend stream and failover guard

**Files:** create `ui/backend/handlers/demo_events.go`, `demo_events_test.go`; modify `ui/backend/main.go`, `istio_actions.go`.

**Produces:** `GET /api/v1/demos/{demo}/events` (SSE). Sends `{"type":"idle"}` when there is no file, the file's lines, and `{"type":"end","result":"interrupted"}` when the pid is gone with no `end`. `demoRunning(demo string) bool`. A pid counts as alive only if `/proc/<pid>/cmdline` contains `demo-<demo>.sh`.

- [ ] Tests: replay; follow; partial line held back; replaced file replayed; dead pid gives interrupted once; unknown demo 404; POST 405; failover returns 409 while `mesh-switch` runs.
- [ ] Fail, implement, pass.

## Task 3: Instrument the scripts

**Files:** modify `07-istio-advanced/demo-mesh-switch.sh`, `06-sympozium/demo-gpu-sre.sh`.

**Produces (beyond the common events):**
- `step {n,title,caption}`, `waiting {prompt}`, `resumed`, `check {level,text}`
- mesh: `request {from}`, `replicas {cluster,ready}`, `draining {cluster}`, `switched {to,seconds,lost,unknown,confirmed}`
- GPU: `model {name,tps,util}`, `pods {pods:[{name,ready,status}]}`, `attempt {n,of}`, `gpu {util,mem,watt,phase,elapsed}`, `answer {text,tools,tokensIn,tokensOut,seconds}`, `verdict {accepted}`, `decision {rolledBack}`

- [ ] `?` replies are counted as unknown, not lost.
- [ ] `end` is emitted in the EXIT trap, after the mesh restore.
- [ ] `bash -n` passes, and `check` creates no events file.

## Task 4: Pages

**Files:** create `ui/frontend/src/lib/demoEvents.ts` (types, `foldDemo`), `src/hooks/useDemoEvents.ts`, `src/components/demo/DemoStage.tsx`, `src/components/visual/istio/ServiceSwitchDemo.tsx`, `src/components/ai/OnCallDemo.tsx`; modify `VisualSidebar.tsx`, `VisualDashboard.tsx`, `AIChat.tsx`, `lib/api.ts` (show the 409 message).

- [ ] `useDemoEvents(demo)` resets on `start` and reconnects when the backend returns.
- [ ] `DemoStage` renders the step bar, caption, waiting banner, result banner, and the command to type when idle.
- [ ] `tsc -b` is clean and eslint reports nothing new.

## Task 5: Live verification and docs

- [ ] Preview the build beside the user's server, without a second pool controller.
- [ ] Full run of each script with the page open; screenshots at key moments; one mid-run reload.
- [ ] Ctrl-C (SIGINT) mid-switch: the page says interrupted, and both clusters are restored.
- [ ] Add a "Live demo pages" section to `CLAUDE.md`.
