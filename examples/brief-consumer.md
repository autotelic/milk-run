---
# Example milk-run agent that consumes a batch brief.
# Copy to .github/workflows/ next to your existing milk-run workflow, then:
#   gh aw compile .github/workflows/milk-run-doc-gaps.md
on:
  schedule:
    - cron: "0 9 * * *" # an hour after the harvest, so the batch has ended
  workflow_dispatch:
engine: copilot
permissions:
  contents: read
  pull-requests: read
  issues: read
  models: read
  copilot-requests: write
imports:
  - uses: autotelic/milk-run/.github/workflows/shared/milk-run.md@v0.1.0
    with:
      agentName: doc-gaps
---

# Doc-gap milk run (batch-fed)

The batch harvest already ranked the candidates. Do **not** re-triage the whole
repo; pick from the brief.

## Task

1. Find the newest **open issue labeled `milk-run-brief`** whose title contains
   `[milk-run/doc-gaps]` (use the `issues` toolset).
2. Pick the **highest-scoring** row whose file is not already covered by an open
   `[milk-run/doc-gaps]` PR (the wrapper's skip-if-match covers the PR side).
3. Make **only** the change that row describes. If the row says
   `CHANGE: none`, or the file has drifted since the brief, call **noop**.
4. Do not touch any other file. Do not "improve" nearby code.
5. Open the draft PR through the milk-run safe-outputs, and mention the brief
   issue number in the PR body.

If the newest brief issue is older than 24 hours, call **noop** — it is stale.
