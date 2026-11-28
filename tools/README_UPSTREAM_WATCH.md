# Upstream watch

Weekly triage of upstream commits this fork hasn't picked up yet. It is a
**report only** — it never merges, pushes, or edits code. You read the report
and port anything worth porting by hand. Merges stay a human decision.

A second workflow, [Upstream sync](#upstream-sync), prepares a merge branch
and a pull request. It does not merge that pull request, and it does not
replace this report.

## Pieces

| File | Role |
|---|---|
| `.github/workflows/upstream-watch.yml` | Runs weekly (Mon 08:00 UTC) or on demand; fetches upstream, runs the triage, writes the report to a rolling issue on **this** fork. |
| `.github/workflows/upstream-sync.yml` | Runs weekly (Mon 08:30 UTC) or on demand. Prepares `upstream-sync` (fork `master` plus a merge of upstream `master`) and opens or updates a pull request. On conflict it does not push; it updates one issue instead. |
| `tools/upstream_sync.sh` | The sync logic. The workflow is a thin wrapper around it. |
| `tools/upstream_triage.py` | The triage logic. Sorts the behind-list into *worth reviewing* vs *probably skip*. Prints Markdown; zero dependencies. The sync pull request reuses this report as a reading aid. |
| `.github/upstream-wontport.txt` | Commits you've consciously decided never to port, so they stop re-appearing. |

## Reading the report

The rolling issue titled **"Upstream sync watch"** has two tables:

- **Worth reviewing** — commits that touch files this fork still ships. Each
  commit links to its upstream diff; the last column lists the fork files it
  touches. These are your porting candidates.
- **Probably skip** — commits demoted with a reason (see below).

## How it decides

A commit lands in *probably skip* when:

| Reason | Meaning |
|---|---|
| `already applied (cherry-picked)` | A matching patch is already in the fork. Detected by `git patch-id` (and subject), so a cherry-pick's new SHA doesn't read as "missing". Drops off automatically once you port it. |
| `on the fork's won't-port list` | Listed in `.github/upstream-wontport.txt`. |
| `touches only files not in this fork` | Every file it changes was removed from this fork (e.g. dropped portals). |
| `changelog-only footprint in this fork` | Its only surviving file here is `CHANGELOG.md`; the real change lives in files this fork removed. |

Everything else is *worth reviewing*. The classification is derived from git at
runtime (touched paths checked against `HEAD`) — there are no hardcoded fork
paths, so the tool is fork-agnostic.

## The won't-port list

When you review a *worth reviewing* commit and decide it will never apply to
this fork, add its SHA to `.github/upstream-wontport.txt` so it stops nagging:

```
cffacfdde   # Danish demo portals - this fork removed them on purpose
```

One SHA per line (short or full); text after `#` is a note. Only for commits
you've reviewed and rejected on purpose — commits you *port* drop off on their
own once cherry-picked, so they never need an entry.

## Running it locally

```sh
git remote add upstream https://github.com/MadsLorentzen/ai-job-search.git
git fetch upstream master
python3 tools/upstream_triage.py --remote upstream --branch master
```

Flags: `--remote` (default `upstream`), `--branch` (default `master`),
`--wontport` (default `.github/upstream-wontport.txt`).

## Notes

- The workflow authenticates with the built-in `GITHUB_TOKEN`, scoped to this
  repo (`contents: read`, `issues: write`). It cannot write outside the fork —
  which is why the digest lands here and not upstream.
- A guard (`if github.repository != 'MadsLorentzen/ai-job-search'`) stops the
  upstream template from ever triaging itself.

## Upstream sync

`.github/workflows/upstream-sync.yml` is the merge-preparation companion to
the watch above. It still does not merge into `master`. You do.

Each run:

1. Fetches `master` from [ai-job-search-dev/ai-job-search](https://github.com/ai-job-search-dev/ai-job-search) (the current name of the template; `MadsLorentzen/ai-job-search` redirects there).
2. If that tip is already in this fork's `master`, or the open `upstream-sync` branch already contains both `master` and upstream `master`, it stops. No issue edit, no pull-request edit.
3. Otherwise it merges upstream `master` into a fresh copy of this fork's `master` (`--no-ff`, a merge commit, not a rebase).
4. When the merge is clean it force-with-lease pushes **only** `upstream-sync`, then opens or updates the pull request `upstream-sync` → `master`. The body includes `tools/upstream_triage.py` output so you can see what is worth reading. "Probably skip" rows are still in the merge; the table does not drop commits.
5. When the merge conflicts it aborts, pushes nothing, and opens or updates a single issue titled **Upstream sync: merge conflicts** listing the conflicting files and the upstream commits that touch them. A previous clean `upstream-sync` branch is left as it was.

The push refspec is hardcoded to `upstream-sync`. The script has no path that pushes `master`. Checkout sets `persist-credentials: false`, so the job token is not left in `.git/config`. The push command supplies `GH_TOKEN` on that command alone and does not store it.

### CI on that pull request

A pull request opened with the built-in `GITHUB_TOKEN` does not fire `pull_request` workflows, so the PR checks panel stays empty. This workflow does not use a personal access token. After a clean push it runs:

```sh
gh workflow run ci.yml --ref upstream-sync
```

`workflow_dispatch` is one of the events `GITHUB_TOKEN` is allowed to start, and `ci.yml` already declares `workflow_dispatch`. The run shows on the Actions tab for `upstream-sync`. The dependency-review job is limited to `pull_request`, so that one job does not run there. If you want the checks attached to the pull request itself, open or update it with a PAT that has permission to trigger workflows; this repo does not require that secret.

### What you turn on once

Scheduled workflows on a fork stay disabled until you enable Actions. Then, under **Settings → Actions → General**, enable **Allow GitHub Actions to create and approve pull requests**, or `gh pr create` from `GITHUB_TOKEN` fails. The workflow's own `permissions:` block is `contents: write`, `pull-requests: write`, `issues: write`, and `actions: write` (the last one is only for the `ci.yml` dispatch). No repository secret is required.
