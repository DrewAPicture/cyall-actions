---
name: release
description: Cut a cyall-actions release. Adds the version's CHANGELOG section on a release branch off main and opens the release PR into main; merging it tags the merge commit and creates the GitHub release. Use when asked to cut, start or ship a release.
argument-hint: "[patch|minor|major]"
---

# Cut a release

A release is a PR from `release/x.y.z` into `main` that only adds the version's section to `CHANGELOG.md`, with the release notes in its body. The actions have no version file: callers pin a release's commit SHA, and the tag names it. Squash-merging the PR is what ships it. `.github/workflows/release.yml` then:

1. checks that the PR came from a branch in this repository, that the branch names an `x.y.z` version (or `x.y.z-rc.N`), and that the top section of `CHANGELOG.md` at the merge commit says the same,
2. runs `test/run.sh` in a separate job without write access, then tags the merge commit `x.y.z` (no `v`), and
3. creates the GitHub release `vx.y.z` with the notes between the markers in the PR body. A prerelease version (`1.1.0-rc.1`) is published as a prerelease and never becomes the latest release.

There's nothing to build or deploy. See the release-flow pattern in DrewAPicture/app-patterns (`patterns/release-flow.md`), "No build, no deploy" variant.

The latest `x.y.z` tag is the current release. Always compute the new version from it. Before the first release there are no tags; the first release is `1.0.0` unless Drew picks another.

Only merge the release PR when Drew means to ship. "Cut a release" means open the PR and stop. "Ship it", "cut a release and merge it" and the like mean merge it too. Release PRs don't go through the review loop: they change nothing but `CHANGELOG.md`.

## Steps

1. **Fetch** `main` and the tags, and find the current release:

   ```bash
   git fetch origin main --tags
   last="$(git tag -l '[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | grep -v -- - | head -1)"
   ```

2. **List what's new since `$last`.** Every change lands on `main` as a squash-merged PR, so each commit subject ends in `(#N)`:

   ```bash
   git log --oneline "$last..origin/main"
   ```

   With no tags yet, list all of `main`: `git log --oneline origin/main`. If nothing is new, say so and stop.

3. **Pick the bump.** Use the argument if it's `patch`, `minor` or `major`. Otherwise ask Drew, recommending one from the list: `patch` for fixes only, `minor` for new inputs, outputs, actions or behaviour, `major` for any breaking change to an input, output or default (see AGENTS.md). Compute the new version from `$last` by semver.

4. **Branch off `main` and add the CHANGELOG section** under the intro, above any older sections:

   ```markdown
   ## [<new-version>] - <YYYY-MM-DD>

   - <one line per user-facing change, in plain words>
   ```

   ```bash
   git checkout -b "release/<new-version>" origin/main
   git add CHANGELOG.md
   git commit -m "Release <new-version>"
   git push -u origin "release/<new-version>"
   ```

   No attribution trailers in the commit.

5. **Write the release notes.** The GitHub release shows exactly what's between the markers in the PR body. GitHub's generated notes are a fine starting point (`gh api -X POST repos/DrewAPicture/cyall-actions/releases/generate-notes -f tag_name=<new-version> -f target_commitish=release/<new-version> -f previous_tag_name=$last --jq .body`; leave out `previous_tag_name` for the first release), but check them against step 2's list. The shape:

   ```markdown
   ## What's Changed
   * <PR title> by @<author> in https://github.com/DrewAPicture/cyall-actions/pull/<N>

   **Full Changelog**: https://github.com/DrewAPicture/cyall-actions/compare/<last>...<new-version> (first release: https://github.com/DrewAPicture/cyall-actions/commits/<new-version>)

   ## Upgrade notes
   * <anything callers need to change>
   ```

   Add "Upgrade notes" for a renamed or removed input or output, a changed default, or a new minimum ContextY'all version. Leave the section out when there's nothing.

   The repo is public. Keep project keys, account details and anything about anyone's setup out of the notes.

6. **Open the PR into `main`** with `gh api` (it works in cloud sessions, where `gh pr create` doesn't). Title it `v<new-version> Release`. Its body is a line on what merging does, then the notes between the markers, each marker on its own line:

   ```markdown
   Adds the `<new-version>` CHANGELOG section. Merging this tags `<new-version>` and creates release `v<new-version>` with the notes below.

   <!-- release-notes:start -->
   <notes from step 5>
   <!-- release-notes:end -->
   ```

   ```bash
   gh api repos/DrewAPicture/cyall-actions/pulls \
     -f title="v<new-version> Release" -f head="release/<new-version>" -f base=main \
     -F body=@body.md --jq .html_url
   ```

   Then assign it to `DrewAPicture` (`gh api -X POST repos/DrewAPicture/cyall-actions/issues/<N>/assignees -f "assignees[]=DrewAPicture"`). Report the link. Stop here unless Drew asked to ship.

7. **Before merging, check `main` hasn't moved** since you branched (`git fetch origin main && git log --oneline release/<new-version>..origin/main`). A squash merge would ship those commits too, so if there are any, merge `origin/main` into the release branch (`git merge --no-ff origin/main`), add them to the CHANGELOG section and the notes, and push.

8. **Squash-merge it** (`gh api -X PUT repos/DrewAPicture/cyall-actions/pulls/<N>/merge -f merge_method=squash`). Never bypass branch protection; if GitHub refuses, ask Drew.

9. **Check that it shipped.** Find the run with `gh api "repos/DrewAPicture/cyall-actions/actions/runs?per_page=5" --jq '.workflow_runs[] | [.name, .event, .head_branch, .status, .conclusion, .html_url] | @tsv'`. Every closed PR starts a "Release" run that's skipped; the one to look at has the release branch as its `head_branch` and should succeed. Report the release link (`https://github.com/DrewAPicture/cyall-actions/releases/tag/<new-version>`) and the tag's commit SHA, which is what callers pin:

   ```bash
   gh api repos/DrewAPicture/cyall-actions/commits/<new-version> --jq .sha
   ```

## If something goes wrong

- **Failed before tagging** (a CHANGELOG mismatch, a failing test): nothing was published. Fix it with a follow-up PR into `main`; if the release PR's version was wrong, ask Drew how to proceed. Then push the tag by hand (`git tag <new-version> <commit on main> && git push origin <new-version>`) only if Drew asks; a tag push runs the same workflow, and the release gets GitHub's generated notes.
- **Failed after tagging** (creating the release): re-run the whole run (`gh api -X POST repos/DrewAPicture/cyall-actions/actions/runs/<run_id>/rerun`). The tag step accepts an existing tag on the same commit, and the release step skips a release that already exists.
- Don't create tags or releases from a cloud session except as above; the proxy refuses releases.
