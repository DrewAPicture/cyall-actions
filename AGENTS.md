# AGENTS.md

Agent-facing context for `cyall-actions`: GitHub composite actions that read entries from a [ContextY'all](https://github.com/DrewAPicture/contextyall) project in CI.

## What's here

- `get/action.yml`, `list/action.yml`: the composite actions. Each is one `run:` step that calls `lib/ctx.sh` with its inputs passed as `CTX_*` environment variables.
- `lib/ctx.sh`: all the logic (requests, retries, masking, error messages, outputs). Composite actions can load a file next to them through `$GITHUB_ACTION_PATH`, so a caller's pinned SHA always runs the matching script.
- `test/run.sh` + `test/mock-server.mjs`: script tests against a mock API. Run `test/run.sh` locally (needs bash, curl, jq, Node).
- `.github/workflows/test.yml`: the script tests on Linux and macOS, plus an integration job that boots a pinned ContextY'all release against a throwaway MySQL and runs the actions with `uses: ./get`.
- `.github/workflows/lint.yml`: actionlint (with shellcheck over every `run:` block) and shellcheck over the scripts.
- `README.md`: the public docs for callers. Keep it in step with the actions' inputs and outputs.

## Rules

- **This repo is public.** Keep it generic: no project keys, API keys, account details or notes about any particular project's data, in code, docs, commits, PRs or issues. `https://contextyall.dev` as the default host is fine.
- **Every PR goes through the review loop** (`.claude/skills/review-loop/SKILL.md`) until a round comes back clean, then gets squash-merged. Asking for the review loop is also approval to merge.
- **Never write `${{ ... }}` inside a `run:` block**, not even in a comment or an error message: GitHub substitutes it before the shell runs. Pass inputs in through `env:` and read them as shell variables.
- **Never print a response body or the API key.** Entry bodies are untrusted text; they go to step outputs or files only.
- **Pin third-party actions by full commit SHA** with the version in a comment.
- **Interface changes are breaking for callers.** Renaming or removing an input or output, or changing a default's behaviour, needs a major version bump.
- Never rebase or force-push. Update a branch from `main` with `git merge --no-ff origin/main`.

## Releasing

Releases are exact semver tags with no `v` prefix (`1.0.0`), each with a GitHub release. There are no moving major tags. Callers pin the full commit SHA of a release tag. Creating a tag or release needs Drew's OK.
