#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Proposes the changes of the working tree in a pull request that merges itself after CI. The API
# makes the commit, so GitHub signs it and no token reaches git. The branch always holds one commit
# on top of main; a branch that already holds the same change is left alone, with its CI run.
# Usage: GH_TOKEN=... REPO=owner/name propose.sh <branch> <title>
set -euo pipefail

branch=${1:?usage: propose.sh <branch> <title>}
title=${2:?usage: propose.sh <branch> <title>}
repo=${REPO:?REPO must be owner/name}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

main=$(git rev-parse HEAD)
git add -A
if git diff --cached --quiet; then
    echo "Nothing to propose"
    exit 0
fi
# Lines of --raw: ":<old mode> <new mode> <old id> <new id> <status>", then the path
while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
    read -r _ mode _ id status <<<"$meta"
    if [[ "$status" == D ]]; then
        jq -nc --arg path "$path" '{path: $path, mode: "100644", type: "blob", sha: null}'
    elif [[ "$mode" == 160000 ]]; then
        jq -nc --arg path "$path" --arg sha "$id" '{path: $path, mode: "160000", type: "commit", sha: $sha}'
    else
        git show ":$path" >"$work/content"
        jq -nc --arg path "$path" --arg mode "$mode" --rawfile content "$work/content" \
            '{path: $path, mode: $mode, type: "blob", content: $content}'
    fi
done < <(git diff --cached --raw --no-renames --no-abbrev -z) >"$work/entries"

base_tree=$(gh api "repos/$repo/git/commits/$main" --jq .tree.sha)
tree=$(jq -s --arg base "$base_tree" '{base_tree: $base, tree: .}' "$work/entries" |
    gh api "repos/$repo/git/trees" --input - --jq .sha)
if [[ "$tree" != "$(git write-tree)" ]]; then
    echo "::error::The tree of the API differs from the working tree"
    exit 1
fi

if old=$(gh api "repos/$repo/git/ref/heads/$branch" --jq .object.sha 2>/dev/null); then
    if [[ "$(gh api "repos/$repo/git/commits/$old" --jq '.tree.sha + " " + .parents[0].sha')" == "$tree $main" ]]; then
        echo "$branch already proposes this change"
        exit 0
    fi
else
    old=""
fi
commit=$(jq -n --arg message "$title" --arg tree "$tree" --arg parent "$main" \
    '{message: $message, tree: $tree, parents: [$parent]}' |
    gh api "repos/$repo/git/commits" --input - --jq .sha)
if [[ -n "$old" ]]; then
    gh api -X PATCH "repos/$repo/git/refs/heads/$branch" -f sha="$commit" -F force=true --silent
else
    gh api "repos/$repo/git/refs" -f ref="refs/heads/$branch" -f sha="$commit" --silent
fi

number=$(gh api "repos/$repo/pulls?state=open&head=${repo%%/*}:$branch" --jq '.[0].number // empty')
if [[ -z "$number" ]]; then
    number=$(gh api "repos/$repo/pulls" -f title="$title" -f head="$branch" -f base=main \
        -f body="Proposed by the Update workflow. It merges itself once CI passes." --jq .number)
else
    gh api -X PATCH "repos/$repo/pulls/$number" -f title="$title" --silent
fi
echo "Pull request #$number"
gh pr merge "$number" --repo "$repo" --auto --squash
