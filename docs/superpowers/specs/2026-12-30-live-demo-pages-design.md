# Live demo pages: design

Status: approved and built (2026-12-30)

## Intent

Mahipal presents two demos live, running each script from a terminal. The
audience watches the dashboard, which must make each step understandable
without reading terminal output.

- `07-istio-advanced/demo-mesh-switch.sh`: a service moves between clusters
- `06-sympozium/demo-gpu-sre.sh`: an AI agent diagnoses a stuck release on the local GPU

## Goals

- The page follows the terminal live, including while a line is still being printed.
- Readable on a projector: large type, one current step, plain-English captions.
- The scripts behave as they do now with the dashboard closed or the backend stopped.
- Reloading the page mid-demo shows the whole run so far.

## Non-goals

- Starting, stopping, or approving from the dashboard. The presenter does this in the terminal.
- Run history. Only the latest run of each demo is kept.
- The in-cluster dashboard. The scripts and the backend must share a host (`make ui`).

A failed or rejected result must never be softened or hidden.

## Approaches

1. **Scripts write events to a file, backend streams it (chosen).** Works with the
   backend down, survives a page reload, and adds no endpoint that accepts writes.
   Costs a few event calls in each script.
2. Scripts POST events to the backend. Loses events if the backend is down, and adds
   an unauthenticated write endpoint.
3. Backend parses the terminal text. No script changes, but any wording change breaks
   the page, and marks and GPU readings are printed without newlines.

The user decided: run from the command line, show clearly in the UI. The choice of
file over POST is the builder's.

## Design

**Events.** A shared `scripts/lib/demo-events.sh` appends one JSON object per line to
`.demo-events/<demo>.jsonl` (gitignored). `run` truncates the file first; `check` does
not write to it. A failed write is ignored so it can never break a demo.

| Event | Demo | Carries |
|---|---|---|
| `start` | both | script pid, time |
| `step` | both | number, title, caption |
| `waiting` / `resumed` | both | the presenter prompt |
| `check` | both | ok / warn / fail, text |
| `request` | mesh | answering cluster: 1, 2, x (failed) or ? (unknown) |
| `replicas` | mesh | ready copies per cluster |
| `switched` | mesh | target cluster, seconds, requests lost |
| `pods` | GPU | name, status, ready |
| `gpu` | GPU | utilisation, memory, power, agent phase |
| `answer` | GPU | attempt, agent's text, tool calls, tokens, duration |
| `verdict` | GPU | attempt, accepted or rejected |
| `decision` | GPU | rolled back or left unchanged |
| `end` | both | PASS, FAIL or interrupted |

**Backend.** `GET /api/v1/demos/{mesh-switch|gpu-sre}/events` (SSE) replays the file,
then follows it, and resets when a new run truncates it. Demo names are a fixed list.
If the script's pid is gone without an `end` event, the stream reports `interrupted`.

**Pages.** Visual > Service Switch, and AI > On-call Demo. Both show a step bar, a
one-sentence caption, and "Waiting for presenter" during a pause. Before the first run
they show the command to type.

- Service Switch: two cluster panels with ready copies; the client's requests as a
  coloured stream; the active cluster highlighted; large switch time and requests lost.
- On-call Demo: Healthy > Bad release > Agent investigates > Human decides; pods with
  the failure marked; live GPU chart; the agent's workload, cause and fix; the evidence
  checks; accepted or rejected; the human's decision.

**Overlap.** Multicluster's "Run failover" scales the same deployments, so the backend
refuses it while the mesh demo is running.

**Script correction.** The mesh script counts a reply from an unidentified pod (`?`) as
a lost request. It will be counted separately, so "requests lost" means failures only.

## Testing

- Go: replay, follow, truncation, dead pid, unknown demo name, failover refused.
- Shell: valid JSON for quotes, newlines and Unicode; unwritable directory is harmless.
- Live: one full run of each demo with the page open, a mid-run reload, and Ctrl-C with
  the mesh restored afterwards.
