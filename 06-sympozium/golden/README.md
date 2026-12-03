# Golden set

The regression test for the agent layer, and the only way a model gets chosen.

    make sympozium-golden                      # current AGENT_MODEL, 5 rounds
    make sympozium-golden-matrix               # every candidate in model.env

**Pass rule.** A run passes only if the AgentRun's `status.tokenUsage.toolCalls`
is at least 1 *and* the answer contains ground truth that `run.sh` fetched with
`kubectl` at the same moment. Reply text is never trusted on its own.

**Choosing a model** (rule fixed before measuring):

1. highest pass rate in `results/<batch>.tsv`;
2. tie: the one with `gpuPct` = 100 in `results/<batch>.fit.tsv` (fully on the 6 GB GPU);
3. tie: lowest mean latency.

Then `bash 06-sympozium/set-agent-model.sh <winner>`, re-apply, `make sympozium-verify`,
and commit the two result files with the change. Record the table in `CLAUDE.md`
under "Chat works, but ..." - the 2026-10-24 run was never written down.

**Adding a case.** One line in `cases.tsv`. The truth command must be
deterministic and non-empty on a healthy cluster; prefer names over counts.
`target-cluster-agent` has no case yet because a run wakes the on-demand cluster.

**Not measured here:** latency under concurrency (the GPU serves one request at
a time), and anything that mutates the cluster.
