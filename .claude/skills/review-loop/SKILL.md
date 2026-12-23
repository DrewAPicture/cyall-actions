---
name: review-loop
description: Run a cyall-actions PR through the review loop (this repo only). Each round uses the code-review skill, then fixes critical and important findings, and rounds repeat until one comes back clean. Then merge. Use when asked to "run it through the review loop" or to review, fix and merge a PR in this repo.
---

# The review loop

Every PR in this repo goes through this loop (see `AGENTS.md`). If Drew says "run it through the review loop", that also approves the merge at the end. Nothing else needs asking, except the items under "Stop and ask Drew".

## Steps

1. **Start from a working PR.** Before pushing, run `actionlint` (with shellcheck) and `shellcheck lib/ctx.sh test/run.sh`, the same checks `lint.yml` runs in CI, and `test/run.sh`, which runs `lib/ctx.sh` against the mock API. When a change touches what the actions send or expect from the server, check it against the real API too: `test.yml`'s integration job does this in CI, or run a local ContextY'all and point `CTX_HOST` at it. Say which checks couldn't run instead of skipping silently.
2. **Each round runs in a subagent.** Give it the PR number, the branch, what the PR does and these rules. It runs the `code-review` skill at level `high` on the diff against `main`.
3. **The same subagent fixes every critical or important finding.** It checks that each one is real, fixes it, adds a test to `test/run.sh` (or `test.yml`) when the bug could come back, re-runs the checks from step 1, then commits and pushes to the PR branch. It reports the findings and the fixes, lists the nits and optional findings without fixing them, and gives the pushed SHA, or says nothing changed.
4. **Start a new round on the new head.** The loop ends when a round on the final commit finds nothing critical or important. A round that pushed fixes never counts as the clean round.
5. **Security-sensitive PRs also get one `security-review` pass.** That means anything touching how the API key is passed, used or could be printed, how inputs reach the shell, how entry bodies are handled or written out, which hosts a key may be sent to, or a job's `permissions:`. Real findings from it get fixed the same way.
6. **Stop after 8 rounds.** If round 8 still finds important issues, stop and ask Drew, with the open findings.
7. **Bring the final head up to date.** If `main` has moved, merge it into the branch first and re-run the step 1 checks. Never rebase or force-push. If that merge had conflicts, or changed any file the PR touches, run another review round on the merged head before merging.
8. **Wait for green CI on the final head**, then squash-merge the PR into `main`. If GitHub refuses the merge (for example, a required review), stop and ask Drew. Never bypass branch protection without Drew's explicit OK. Then tell Drew the number of rounds, the important fixes in plain words, and any nits left open.

## Stop and ask Drew

- **A security finding whose fix is a judgement call.** Fix it yourself only when the fix is clearly right.
- **A breaking interface change**: renaming or removing an input or output, or changing what a default does. Callers pin by SHA, so it won't break them silently, but it needs a major version.
- **Tags and releases.** Creating, moving or deleting a tag or GitHub release needs Drew's explicit OK.
- **Anything specific to one project or account** (project keys, API keys, private URLs). This repo is public; keep that out and ask if a fix seems to need it.

## Reporting

- **Progress:** keep the thread checklist current with the round count and the important fixes so far.
