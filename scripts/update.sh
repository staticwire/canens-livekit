#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Moves one component to its newest version and prints the title of the pull request, or nothing
# when the tree already holds that version.
# Usage: update.sh <livekit|matrix-rtc|matrix-sdk|probe|crates|clang>
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
    echo "error: $*" >&2
    exit 1
}

fetch() {
    curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$@"
}

# Entry of the newest release of a crate in the index of crates.io, without prereleases
newest() {
    fetch "https://index.crates.io/${1:0:2}/${1:2:2}/$1" | jq -sc '
        [.[] | select(.yanked | not) | select(.vers | test("^[0-9]+\\.[0-9]+\\.[0-9]+$"))]
        | max_by(.vers | split(".") | map(tonumber))'
}

# set_version <name> <value>
set_version() {
    grep -q "^$1=" versions.env || fail "versions.env has no $1"
    sed -i "s|^$1=.*|$1=$2|" versions.env
}

# Crates get a week, as in dependabot.yml, unless the new version needs a younger one
lock() {
    CARGO_REGISTRY_GLOBAL_MIN_PUBLISH_AGE="7 days" cargo update --quiet "$@" || cargo update --quiet "$@"
}

component=${1:-}
# shellcheck source=versions.env
. ./versions.env

case $component in
livekit)
    entry=$(newest livekit)
    version=$(jq -r .vers <<<"$entry")
    [[ "$version" != "$LIVEKIT_VERSION" ]] || exit 0
    set_version LIVEKIT_VERSION "$version"
    set_version LIVEKIT_SHA256 "$(jq -r .cksum <<<"$entry")"
    title="build: update LiveKit to $version"
    ;;
matrix-rtc)
    commit=$(git ls-remote https://github.com/element-hq/matrix-rust-rtc refs/heads/main | cut -f1)
    [[ "$commit" != "$MATRIX_RTC_COMMIT" ]] || exit 0
    set_version MATRIX_RTC_COMMIT "$commit"
    title="build: update matrix-rust-rtc to ${commit:0:7}"
    ;;
matrix-sdk)
    entry=$(newest matrix-sdk)
    version=$(jq -r '.vers | split(".")[:2] | join(".")' <<<"$entry")
    [[ "$version" != "$MATRIX_SDK_VERSION" ]] || exit 0
    set_version MATRIX_SDK_VERSION "$version"
    set_version RUMA_VERSION "$(jq -r '[.deps[] | select(.name == "ruma" and .kind == "normal")][0].req | ltrimstr("^")' <<<"$entry")"
    title="build: update matrix-sdk to $version"
    ;;
# The crates that probe/ names itself; the manifests of upstream name the rest
probe)
    names=$(sed -nE '/^\[dev-dependencies\]/,$ s/^([a-z0-9-]+) = .*[0-9]".*/\1/p' probe/Cargo.toml)
    [[ -n "$names" ]] || fail "probe/Cargo.toml names no crates"
    for name in $names; do
        # "1" for 1.2.3 and "0.2" for 0.2.3, as Cargo counts compatible versions
        version=$(newest "$name" | jq -r '.vers | split(".") | if .[0] == "0" then .[:2] else .[:1] end | join(".")')
        [[ "$version" =~ ^[0-9]+(\.[0-9]+)?$ ]] || fail "unexpected version of $name: '$version'"
        sed -i -E "s/^($name = (\{ version = )?)\"[^\"]*\"/\1\"$version\"/" probe/Cargo.toml
    done
    git diff --quiet -- probe/Cargo.toml && exit 0
    lock --workspace
    echo "build: update the crates of the probe"
    exit 0
    ;;
# Every crate of Cargo.lock, the indirect ones too
crates)
    if ! errors=$(CARGO_REGISTRY_GLOBAL_MIN_PUBLISH_AGE="7 days" cargo update --quiet 2>&1); then
        grep -q "minimum age" <<<"$errors" || fail "$errors"
        echo "The libraries need a crate that came out less than 7 days ago" >&2
        exit 0
    fi
    git diff --quiet -- Cargo.lock || echo "build: update the locked crates"
    exit 0
    ;;
clang)
    release=$(fetch https://api.github.com/repos/llvm/llvm-project/releases/latest | jq -r .tag_name)
    [[ "$release" =~ ^llvmorg-([0-9]+)\. ]] || fail "unexpected release of LLVM: '$release'"
    version=${BASH_REMATCH[1]}
    current=$(sed -n 's/^version=//p' scripts/install-clang.sh)
    [[ "$version" != "$current" ]] || exit 0
    # The packages can come out later than the release
    if ! fetch -o /dev/null "https://apt.llvm.org/noble/dists/llvm-toolchain-noble-$version/Release"; then
        echo "apt.llvm.org has no clang $version yet" >&2
        exit 0
    fi
    sed -i "s/^version=.*/version=$version/" scripts/install-clang.sh
    echo "build: update clang to $version"
    exit 0
    ;;
*) fail "usage: update.sh <livekit|matrix-rtc|matrix-sdk|probe|crates|clang>" ;;
esac

scripts/vendor.sh
# Commits of matrix-rust-rtc that touch none of the vendored files change nothing here
if [[ -z "$(git status --porcelain -- livekit crates stand Cargo.toml)" ]]; then
    git checkout -q -- versions.env
    exit 0
fi
lock --workspace
echo "$title"
