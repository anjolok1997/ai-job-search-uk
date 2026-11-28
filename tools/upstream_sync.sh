#!/usr/bin/env bash
# Prepare a merge of upstream master onto the bot branch upstream-sync.
#
# Report-only companion: .github/workflows/upstream-watch.yml.
# This script never pushes master, never merges a pull request, and never
# pushes a conflicted tree. With --push it updates only refs/heads/upstream-sync
# (force-with-lease when the branch already exists) and opens or updates one
# pull request, or one conflict issue when the merge does not apply.
#
# Without --push it prints the decision and leaves remotes untouched, so it
# can be read through locally. A clean merge is still performed in a detached
# worktree; that commit is discarded with the worktree when --push is absent.
set -euo pipefail

UPSTREAM_URL="https://github.com/ai-job-search-dev/ai-job-search.git"
UPSTREAM_BRANCH="master"
SYNC_BRANCH="upstream-sync"
FORK_BRANCH="master"
CONFLICT_TITLE="Upstream sync: merge conflicts"
PUSH=0

usage() {
  echo "usage: tools/upstream_sync.sh [--push]" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --push) PUSH=1 ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
  shift
done

ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"

if ! git remote get-url upstream >/dev/null 2>&1; then
  git remote add upstream "$UPSTREAM_URL"
fi
git fetch --quiet upstream "$UPSTREAM_BRANCH"
git fetch --quiet origin "$FORK_BRANCH"

if git ls-remote --exit-code --heads origin "$SYNC_BRANCH" >/dev/null 2>&1; then
  git fetch --quiet origin "$SYNC_BRANCH"
  HAVE_SYNC=1
else
  HAVE_SYNC=0
fi

FORK_REF="origin/$FORK_BRANCH"
UPSTREAM_REF="upstream/$UPSTREAM_BRANCH"
SYNC_REF="origin/$SYNC_BRANCH"

behind=$(git rev-list --count "$FORK_REF..$UPSTREAM_REF")

gh_repo() {
  if [ -n "${GH_REPO:-}" ]; then
    return 0
  fi
  if [ -n "${GITHUB_REPOSITORY:-}" ]; then
    export GH_REPO="$GITHUB_REPOSITORY"
    return 0
  fi
  echo "GH_REPO or GITHUB_REPOSITORY is required for --push" >&2
  exit 1
}

close_conflict_issue() {
  gh_repo
  local num
  num=$(gh issue list --state open --search "in:title \"$CONFLICT_TITLE\"" \
    --json number,title --jq ".[] | select(.title==\"$CONFLICT_TITLE\") | .number" | head -n1)
  if [ -n "$num" ]; then
    gh issue close "$num" --comment "Upstream sync is clean again. This conflict note is no longer current."
    echo "Closed conflict issue #$num"
  fi
}

if [ "$behind" -eq 0 ]; then
  echo "No new upstream commits ($UPSTREAM_REF is in $FORK_REF). Nothing to do."
  if [ "$PUSH" -eq 1 ]; then
    close_conflict_issue
  fi
  exit 0
fi

if [ "$HAVE_SYNC" -eq 1 ] \
  && git merge-base --is-ancestor "$UPSTREAM_REF" "$SYNC_REF" \
  && git merge-base --is-ancestor "$FORK_REF" "$SYNC_REF"; then
  echo "$SYNC_BRANCH already contains $FORK_REF and $UPSTREAM_REF. Nothing to do."
  if [ "$PUSH" -eq 1 ]; then
    close_conflict_issue
  fi
  exit 0
fi

if ! git config user.name >/dev/null; then
  echo "git user.name is unset; set it before merging" >&2
  exit 1
fi
if ! git config user.email >/dev/null; then
  echo "git user.email is unset; set it before merging" >&2
  exit 1
fi

work=$(mktemp -d)
cleanup() {
  git worktree remove --force "$work" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

git worktree add --detach "$work" "$FORK_REF" >/dev/null

set +e
git -C "$work" merge --no-ff -m "Merge upstream/master into fork master" "$UPSTREAM_REF" >/dev/null
merge_rc=$?
set -e

if [ "$merge_rc" -ne 0 ]; then
  conflict_files=$(git -C "$work" diff --name-only --diff-filter=U)
  base=$(git merge-base "$FORK_REF" "$UPSTREAM_REF")
  body=$(mktemp)
  {
    echo "Upstream \`master\` does not merge cleanly into this fork's \`master\`."
    echo
    echo "Nothing was pushed. \`$SYNC_BRANCH\` was left as it was, including any earlier clean merge."
    echo
    echo "Upstream commits not in \`$FORK_BRANCH\`: **$behind**."
    echo
    echo "### Conflicting files"
    echo
    if [ -n "$conflict_files" ]; then
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        echo "- \`$f\`"
      done <<< "$conflict_files"
    else
      echo "_The merge failed before listing unmerged paths. See the workflow log._"
    fi
    echo
    echo "### Upstream commits that touch those files"
    echo
    if [ -n "$conflict_files" ]; then
      # shellcheck disable=SC2086
      git log --no-merges --format='- `%h` %s' "$base..$UPSTREAM_REF" -- $conflict_files
    fi
    echo
    echo "_Resolve on a branch of your own, or wait until a later upstream commit merges cleanly. This job will not push a conflicted tree._"
  } > "$body"
  echo "Merge conflicts. Not pushing."
  cat "$body"
  if [ "$PUSH" -eq 1 ]; then
    gh_repo
    existing=$(gh issue list --state open --search "in:title \"$CONFLICT_TITLE\"" \
      --json number,title --jq ".[] | select(.title==\"$CONFLICT_TITLE\") | .number" | head -n1)
    if [ -n "$existing" ]; then
      gh issue edit "$existing" --body-file "$body"
      echo "Updated issue #$existing"
    else
      gh issue create --title "$CONFLICT_TITLE" --body-file "$body"
      echo "Created conflict issue"
    fi
  fi
  git -C "$work" merge --abort || true
  exit 0
fi

merge_sha=$(git -C "$work" rev-parse HEAD)
echo "Merge is clean ($(git -C "$work" rev-parse --short "$merge_sha"))."
if [ "$PUSH" -ne 1 ]; then
  echo "Dry run: not pushing, not opening a pull request."
  exit 0
fi

gh_repo

# Checkout leaves persist-credentials false, so origin has no job token.
# Put the token on this push only. Do not `git remote set-url` or
# `gh auth setup-git`: both would leave credentials for later steps.
# The refspec is hardcoded to upstream-sync.
push_sync_ref() {
  local sha="$1"
  local lease="${2:-}"
  local remote="origin"
  if [ -n "${GH_TOKEN:-}" ]; then
    remote="https://x-access-token:${GH_TOKEN}@github.com/${GH_REPO}.git"
  fi
  if [ -n "$lease" ]; then
    GIT_TERMINAL_PROMPT=0 git -C "$work" push \
      --force-with-lease="refs/heads/${SYNC_BRANCH}:${lease}" \
      "$remote" "${sha}:refs/heads/${SYNC_BRANCH}"
  else
    GIT_TERMINAL_PROMPT=0 git -C "$work" push \
      "$remote" "${sha}:refs/heads/${SYNC_BRANCH}"
  fi
}

if [ "$HAVE_SYNC" -eq 1 ]; then
  push_sync_ref "$merge_sha" "$(git rev-parse "$SYNC_REF")"
else
  push_sync_ref "$merge_sha"
fi

# Triage must see fork master, not the merge commit (otherwise upstream looks
# already merged and the report is empty). Run it in the worktree after
# moving that worktree off the merge commit; the push above used merge_sha.
git -C "$work" checkout --detach --quiet "$FORK_REF"
triage=$(mktemp)
(
  cd "$work"
  python3 tools/upstream_triage.py --remote upstream --branch "$UPSTREAM_BRANCH"
) | sed 's/Nothing was merged - review and port by hand./Included in this merge. "Probably skip" is a hint, not a filter./' > "$triage"

report=$(mktemp)
{
  echo "Merges \`upstream/master\` into this fork's \`master\` on \`$SYNC_BRANCH\` (a merge commit, not a rebase). **This pull request is not merged automatically.**"
  echo
  echo "Upstream commits not in \`$FORK_BRANCH\` when this run started: **$behind**."
  echo
  echo "CI: this pull request is opened with the built-in \`GITHUB_TOKEN\`, which does not fire \`pull_request\` workflows, so the checks panel stays empty. The sync job dispatches \`ci.yml\` on \`$SYNC_BRANCH\` via \`workflow_dispatch\` (an event that token is allowed to start). That run is on the Actions tab for the branch. \`dependency-review\` runs only on \`pull_request\`, so it is not part of the dispatch."
  echo
  echo "The triage below is a reading aid. Rows marked probably-skip are still in the merge; the merge does not drop them."
  echo
  cat "$triage"
} > "$report"

title="Merge upstream/master into the UK fork"
existing_pr=$(gh pr list --head "$SYNC_BRANCH" --base "$FORK_BRANCH" --state open \
  --json number --jq '.[0].number // empty')
if [ -n "$existing_pr" ]; then
  gh pr edit "$existing_pr" --body-file "$report"
  echo "Updated PR #$existing_pr"
  pr_number=$existing_pr
else
  url=$(gh pr create --head "$SYNC_BRANCH" --base "$FORK_BRANCH" --title "$title" --body-file "$report")
  echo "Created $url"
  pr_number=$(gh pr view "$url" --json number --jq .number)
fi

close_conflict_issue

if ! gh workflow run ci.yml --ref "$SYNC_BRANCH"; then
  echo "Warning: could not dispatch ci.yml on $SYNC_BRANCH. The pull request is still open."
  gh pr comment "$pr_number" --body "Could not dispatch \`ci.yml\` on \`$SYNC_BRANCH\` from this run. The pull request is open; \`pull_request\` CI does not start from \`GITHUB_TOKEN\`."
fi
