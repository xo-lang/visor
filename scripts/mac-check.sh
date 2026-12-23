#!/bin/sh
# Runs scripts/test.sh, with live VMs, for a commit of this project on this Mac.
#   scripts/mac-check.sh [--post] [--dir DIR] [COMMIT]     (default: main on GitHub)
# --post reports the result on the commit as the status "mac" (needs gh). Only commits on a
# branch of the project itself are taken, never those of a pull request from a fork: the
# tests run with this account's rights. Safe to run from a timer: with --post, a commit that
# has a result is not tested again, and a second copy ends at once.
set -eu
repo=xo-lang/visor
post=0
dir="${TMPDIR:-/tmp}/visor-mac-check"
want=
while [ $# -gt 0 ]; do
  case "$1" in
    --post) post=1 ;;
    --dir) shift; dir=$1 ;;
    -*) echo "mac-check.sh: unknown flag $1" >&2; exit 2 ;;
    *) want=$1 ;;
  esac
  shift
done

mkdir -p "$dir"
exec 9> "$dir/lock"
lockf -s -t 0 9 || { echo "mac-check.sh: already running"; exit 0; }

src="$dir/src"
[ -d "$src/.git" ] || git clone -q "https://github.com/$repo.git" "$src"
cd "$src"
git fetch -q --prune origin '+refs/heads/*:refs/remotes/origin/*'
sha=$(git rev-parse --verify -q "${want:-origin/main}^{commit}") || { echo "mac-check.sh: no commit $want in $repo" >&2; exit 2; }
[ -n "$(git branch -r --contains "$sha")" ] || { echo "mac-check.sh: $sha is on no branch of $repo" >&2; exit 2; }

report() { # state, text
  [ $post = 1 ] || return 0
  gh api -X POST "repos/$repo/statuses/$sha" -f state="$1" -f context=mac -f description="$2" >/dev/null
}

if [ $post = 1 ]; then
  have=$(gh api "repos/$repo/commits/$sha/statuses" --jq '[.[] | select(.context == "mac")][0].state // ""')
  case "$have" in success | failure) echo "$sha: already $have"; exit 0 ;; esac
fi

git checkout -q --force --detach "$sha"
git clean -qfdx
report pending "Tests with live VMs are running"
start=$(date +%s)
if ./scripts/test.sh > "$dir/$sha.log" 2>&1; then state=success; else state=failure; fi
took=$(($(date +%s) - start))
report $state "scripts/test.sh with live VMs: $state after $took s"
echo "$sha: $state after $took s (log: $dir/$sha.log)"
[ $state = success ]
