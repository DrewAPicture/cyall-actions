# cyall-actions

GitHub composite actions that read entries from a [ContextY'all](https://github.com/DrewAPicture/contextyall) project in your workflows: fetch a project's roadmap into a job that runs an agent, check a flag before a deploy, or list recent entries into a job summary.

| Action | What it does |
| --- | --- |
| [`get`](#get) | Reads one entry. |
| [`list`](#list) | Lists entries, optionally under a key prefix. |

Both only read. Write support (`put`, `delete`) may come later: [issue #1](https://github.com/DrewAPicture/cyall-actions/issues/1).

## Before you start

- **Make a read-only key.** Issue a `consumer` key with `r` access for the project, one per repository, so you can revoke it on its own. A key with `rw` works too, but a workflow that only reads shouldn't hold one.
- **Store it as a secret**, for example `CONTEXTYALL_READ_KEY`. If the project holds anything a pull request's workflow shouldn't see, put the secret in a GitHub environment limited to your main branch or release tags instead of a repository secret.
- The runner needs bash, curl and jq. GitHub's `ubuntu-latest` and `macos-latest` runners have all three. Windows runners aren't tested.

## Usage

```yaml
permissions:
  contents: read

jobs:
  context:
    runs-on: ubuntu-latest
    steps:
      - id: roadmap
        uses: DrewAPicture/cyall-actions/get@<full commit SHA> # X.Y.Z
        with:
          api-key: ${{ secrets.CONTEXTYALL_READ_KEY }}
          key: roadmap
          to-file: .contextyall/roadmap.md

      - id: prs
        uses: DrewAPicture/cyall-actions/list@<full commit SHA> # X.Y.Z
        with:
          api-key: ${{ secrets.CONTEXTYALL_READ_KEY }}
          prefix: prs/
          all: true

      - name: Summarize
        env:
          KEYS: ${{ steps.prs.outputs.keys }}
        run: |
          echo "### PR entries" >>"$GITHUB_STEP_SUMMARY"
          jq -r '.[] | "- " + .' <<<"$KEYS" >>"$GITHUB_STEP_SUMMARY"
```

Pass outputs to scripts through `env:`, as above, never by writing `${{ steps.x.outputs.value }}` inside `run:`. An entry's body is whatever someone with a write key stored, so writing it into a script lets it run as code.

## Inputs both actions take

| Input | Default | Description |
| --- | --- | --- |
| `api-key` | empty | The API key, from a secret. Surrounding whitespace (such as a trailing newline from pasting) is trimmed. When it's empty the step is skipped with a notice (secrets aren't available to pull requests from forks), or fails if `on-error` is `fail`. |
| `project` | from the key | The project key. When empty, it's looked up from the API key (needs ContextY'all 1.1.0 or later). When set and the key belongs to another project, the step stops with a clear error instead of a bare `404`. |
| `host` | `https://contextyall.dev` | Base URL of the ContextY'all instance, with no path. Plain `http://` is only allowed for `localhost`, so the key never crosses a network unencrypted. |
| `on-error` | `warn` | `warn`: a failed request becomes a warning annotation, `ok` is `false` and the step passes. `fail`: the step fails. Use `fail` when the job can't do anything useful without the entry. Bad inputs (such as `limit: 0`) always fail. |
| `retries` | `3` | Retries on network errors, HTTP `429` and `5xx`, waiting 1, 2, 4... seconds (or the server's `Retry-After`, up to 30). Other errors aren't retried. |

## `get`

Reads one entry.

| Input | Default | Description |
| --- | --- | --- |
| `key` | required | Entry key, such as `roadmap` or `prs/42`. |
| `to-file` | empty | Write the body to this path instead of the `value` output. Parent folders are created. Use it for anything large, or anything you hand to another tool. |
| `meta` | `false` | `true` reads the JSON envelope (`?meta=1`) with version and timestamps instead of the raw body. |
| `select` | empty | A jq filter to run on a JSON body, such as `.status`. A string result is output as is; anything else as compact JSON. |
| `require` | `false` | `true` treats a missing entry as an error (`on-error` then decides). By default a missing entry sets `found` to `false` and the step passes. |

| Output | Description |
| --- | --- |
| `ok` | `true` when the read worked. A missing entry still counts, unless `require` is `true`. |
| `skipped` | `true` when the step did nothing because `api-key` was empty. |
| `found` | `true` when the entry exists. |
| `project` | The project that was read. |
| `etag` | The entry's ETag. |
| `content-type` | The entry's `Content-Type`. |
| `size` | Size of the body, in bytes. |
| `value` | The body, when `to-file` is empty and the body is at most 64 KB. Trailing newlines are dropped. |
| `path` | The file written, when `to-file` is set. |
| `selected` | The `select` result, when it's at most 64 KB. |

```yaml
- id: flag
  uses: DrewAPicture/cyall-actions/get@<full commit SHA> # X.Y.Z
  with:
    api-key: ${{ secrets.CONTEXTYALL_READ_KEY }}
    key: flags/deploys
    select: .paused
    on-error: fail
- if: steps.flag.outputs.selected == 'true'
  run: echo "Deploys are paused" && exit 1
```

## `list`

Lists entries, sorted by key. Each entry's metadata is `key`, `contentType`, `version`, `etag`, `createdAt`, `updatedAt` and `size`.

| Input | Default | Description |
| --- | --- | --- |
| `prefix` | empty | Only list keys that start with this, such as `prs/`. Empty lists the whole project. |
| `after` | empty | Start after this key, to continue from an earlier run's `next`. |
| `limit` | `100` | Entries per request, 1 to 1000. |
| `all` | `false` | `true` keeps requesting pages until the end, or until `max-items`. `false` stops after one page. |
| `max-items` | `1000` | Stop after this many entries, so a large project can't keep the step running for minutes. |
| `to-file` | empty | Write every listed entry's metadata to this path as a JSON array. |

| Output | Description |
| --- | --- |
| `ok` | `true` when the listing worked. |
| `skipped` | `true` when the step did nothing because `api-key` was empty. |
| `project` | The project that was listed. |
| `count` | Number of entries listed. |
| `keys` | JSON array of the listed keys. Empty when it would be over 64 KB; use `to-file` then. |
| `next` | When there are more entries than were listed, the key to continue after: pass it as `after`, with the same `prefix`. Empty at the end. |
| `path` | The file written, when `to-file` is set. |

## Security

- The key is masked in logs before the first request, sent only in a header read from a temporary file (never on a command line), and never sent over plain HTTP except to `localhost`. Redirects aren't followed, so a server can't bounce the key to another host.
- Response bodies are never printed, only written to outputs or files. Error messages show the HTTP status and the API's error code.
- Entries are untrusted text: anyone with a write key for the project can store anything. Don't run them as code, and when you hand them to an AI agent, tell it to treat them as data, not instructions.

## Versioning

Releases are exact semver tags with no `v` prefix (`1.0.0`, `1.1.0`, ...). There is no moving major tag. Pin each action to the **full commit SHA** of a release tag, with the tag in a comment, as in the examples. A pinned SHA can't change under you, and Dependabot's `github-actions` updates can propose new releases. Each release's changes are in [CHANGELOG.md](CHANGELOG.md) and its GitHub release notes.

## License

[MIT](LICENSE)
