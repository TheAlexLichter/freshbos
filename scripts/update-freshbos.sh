#!/usr/bin/env bash
# Brings the latest Freshbos changes into your copy of the repository (for example the one the
# "Deploy to Cloudflare" button made) as one commit on the current branch. Push it, and Workers
# Builds deploys the update. The weekly "Update Freshbos" GitHub Action runs this for you and opens
# a pull request; run it by hand with `npm run update:freshbos`.
#
# Works whether or not your copy shares git history with the upstream repository:
#  - shared history (a fork or a clone): a normal merge;
#  - no shared history (the deploy button's copy): the upstream changes since the version you
#    started from are three-way merged, and the upstream commit is recorded in
#    .github/freshbos-upstream so the next update knows where it left off.
#
# Your own changes are kept. Exit codes: 0 updated or already up to date, 2 conflicts to resolve
# (the conflicting files have conflict markers; fix them, `git add` them, or `git rm` the ones the
# update deletes, then `git commit --no-verify`; `git reset --merge` backs the update out), 1 error.
set -euo pipefail

SELF=$(cat "${BASH_SOURCE[0]:-}" 2>/dev/null || true)

UPSTREAM_URL="${FRESHBOS_UPSTREAM_URL:-https://github.com/wesbos/freshbos.git}"
# Update to the latest release (the newest vX.Y.Z tag). FRESHBOS_UPSTREAM_BRANCH=main follows every
# commit instead; with no releases yet, main is used.
if [ -n "${FRESHBOS_UPSTREAM_BRANCH:-}" ]; then
  UPSTREAM_BRANCH="$FRESHBOS_UPSTREAM_BRANCH"
else
  LATEST_TAG=$(git ls-remote --tags --refs "$UPSTREAM_URL" 'v*' 2>/dev/null | sed 's#.*refs/tags/##' | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)
  UPSTREAM_BRANCH="${LATEST_TAG:-main}"
fi
STATE_FILE=".github/freshbos-upstream"

conflict_help() {
  echo "The update conflicts with your changes in:" >&2
  echo "$CONFLICTS" >&2
  echo "Fix them and \`git add\` them (\`git rm\` the ones the update deletes, after carrying your changes over)," >&2
  echo "then \`git commit --no-verify\`. To back the update out instead: \`git reset --merge\`." >&2
}

cd "$(git rev-parse --show-toplevel)"

if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  echo "Commit or stash your changes first." >&2
  exit 1
fi

git fetch --quiet "$UPSTREAM_URL" "$UPSTREAM_BRANCH"
UPSTREAM=$(git rev-parse FETCH_HEAD^{commit})

# Run the updater that comes with the update, so fixes to it already apply to this update. Updaters
# from before this hand-off are never run, so it can't step back to them. Not in GitHub Actions:
# there it has a token that can push, and upstream code shouldn't run with it before you review the
# pull request. Set FRESHBOS_UPDATER_REEXEC=1 to always use this copy.
if [ -z "${FRESHBOS_UPDATER_REEXEC:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] && NEWER=$(git show "$UPSTREAM:scripts/update-freshbos.sh" 2>/dev/null) \
  && [ "$NEWER" != "$SELF" ] && grep -q FRESHBOS_UPDATER_REEXEC <<< "$NEWER"; then
  FRESHBOS_UPDATER_REEXEC=1 FRESHBOS_UPSTREAM_BRANCH="$UPSTREAM_BRANCH" exec bash -c "$NEWER" update-freshbos "$@"
fi
SHORT=$(git rev-parse --short "$UPSTREAM")
case "$UPSTREAM_BRANCH" in v*) SHORT="$UPSTREAM_BRANCH" ;; esac

if git merge-base --is-ancestor "$UPSTREAM" HEAD 2>/dev/null; then
  echo "Already up to date with Freshbos $SHORT."
  exit 0
fi

BASE=""
if [ -f "$STATE_FILE" ]; then
  BASE=$(tr -d '[:space:]' < "$STATE_FILE")
elif ! git merge-base HEAD "$UPSTREAM" > /dev/null 2>&1; then
  # No shared history and no record yet: start from the last upstream commit made before this
  # repository's first commit, the version the copy was made from.
  FIRST=$(git rev-list --max-parents=0 HEAD | tail -n 1)
  BASE=$(git rev-list -1 --before="$(git show -s --format=%cI "$FIRST")" "$UPSTREAM")
  if [ -z "$BASE" ]; then
    echo "Could not work out which Freshbos version this copy started from." >&2
    echo "Write that upstream commit to $STATE_FILE and run this again." >&2
    exit 1
  fi
fi

if [ -z "$BASE" ]; then
  # Shared history: a plain merge.
  if git merge --no-edit --no-verify -m "Update Freshbos to $SHORT" "$UPSTREAM"; then
    echo "Updated to Freshbos $SHORT."
    exit 0
  fi
  CONFLICTS=$(git diff --name-only --diff-filter=U)
  if [ -z "$CONFLICTS" ]; then
    git reset --quiet --merge
    echo "Could not apply the update; nothing was changed." >&2
    exit 1
  fi
  conflict_help
  exit 2
fi

if [ "$BASE" = "$UPSTREAM" ]; then
  echo "Already up to date with Freshbos $SHORT."
  exit 0
fi

echo "Applying Freshbos changes $(git rev-parse --short "$BASE")..$SHORT"
# A merge rather than a patch: a patch can't apply at all when you changed a file the update
# deletes or renames, while a merge applies everything else and reports that file as a conflict.
CHANGES=$(git -c user.name=Freshbos -c user.email=freshbos@localhost commit-tree "$UPSTREAM^{tree}" -p "$BASE" -m "Update Freshbos to $SHORT")
STATUS=0
git cherry-pick --no-commit "$CHANGES" > /dev/null || STATUS=$?
CONFLICTS=$(git diff --name-only --diff-filter=U)
if [ "$STATUS" -ne 0 ] && [ -z "$CONFLICTS" ]; then
  git reset --quiet --merge
  echo "Could not apply the update; nothing was changed." >&2
  exit 1
fi
mkdir -p "$(dirname "$STATE_FILE")"
echo "$UPSTREAM" > "$STATE_FILE"
git add "$STATE_FILE"

if [ -n "$CONFLICTS" ]; then
  conflict_help
  exit 2
fi

# Your own hooks (formatters, linters) shouldn't rewrite or block the upstream changes.
git commit --quiet --no-verify -m "Update Freshbos to $SHORT"
echo "Updated to Freshbos $SHORT."
