#!/usr/bin/env bash
# Opens an issue with the given title, or comments on the open one with that title, so a failure
# of a scheduled workflow reaches the maintainer instead of only the run list.
# Usage: GH_TOKEN=... REPO=owner/name report-issue.sh <title> <body>
set -euo pipefail

title=${1:?usage: report-issue.sh <title> <body>}
body=${2:?usage: report-issue.sh <title> <body>}
repo=${REPO:?REPO must be owner/name}

number=$(gh api "repos/$repo/issues?state=open&per_page=100" |
  jq -r --arg t "$title" '[.[] | select(.pull_request | not) | select(.user.login == "github-actions[bot]" and .title == $t)][0].number // empty')
if [[ -n "$number" ]]; then
  gh api "repos/$repo/issues/$number/comments" -f body="$body" >/dev/null
  echo "Commented on #$number"
else
  number=$(gh api "repos/$repo/issues" -f title="$title" -f body="$body" --jq .number)
  echo "Opened #$number"
fi
