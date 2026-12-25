#!/usr/bin/env bash
# SPDX-License-Identifier: AGPL-3.0-or-later
# Writes livekit/, crates/, stand/ and Cargo.toml from the sources of versions.env and patches/.
# CI runs it to prove that the tree holds nothing else.
set -euo pipefail
cd "$(dirname "$0")/.."

fail() {
    echo "error: $*" >&2
    exit 1
}

# shellcheck source=versions.env
. ./versions.env
for name in LIVEKIT_VERSION RUMA_VERSION; do
    [[ "${!name}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$name is '${!name}'"
done
# Cargo.lock picks the patch release
[[ "$MATRIX_SDK_VERSION" =~ ^[0-9]+\.[0-9]+$ ]] || fail "MATRIX_SDK_VERSION is '$MATRIX_SDK_VERSION'"
[[ "$LIVEKIT_SHA256" =~ ^[0-9a-f]{64}$ ]] || fail "LIVEKIT_SHA256 is '$LIVEKIT_SHA256'"
[[ "$MATRIX_RTC_COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "MATRIX_RTC_COMMIT is '$MATRIX_RTC_COMMIT'"

# The crates that Canens uses. The others are bindings for browsers and phones.
rtc_crates=(matrix-rtc-call matrix-rtc-call-sdk matrix-rtc-core matrix-rtc-livekit
    matrix-rtc-matrix-sdk matrix-rtc-transport)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$work/livekit.crate" \
    "https://static.crates.io/crates/livekit/livekit-$LIVEKIT_VERSION.crate"
echo "$LIVEKIT_SHA256  $work/livekit.crate" | sha256sum --check --quiet
tar -xzf "$work/livekit.crate" -C "$work"
mv "$work/livekit-$LIVEKIT_VERSION" "$work/livekit"
# Cargo.toml.orig and Cargo.lock belong to the workspace of upstream
rm -f "$work/livekit/Cargo.toml.orig" "$work/livekit/Cargo.lock"
cp licenses/livekit-LICENSE "$work/livekit/LICENSE"
cp licenses/livekit-NOTICE "$work/livekit/NOTICE"

# git checks the commit against its hash
git init -q "$work/rtc"
git -C "$work/rtc" fetch -q --depth 1 https://github.com/element-hq/matrix-rust-rtc "$MATRIX_RTC_COMMIT"
git -C "$work/rtc" -c advice.detachedHead=false checkout -q "$MATRIX_RTC_COMMIT"

if grep -rq TfStereo "$work/livekit/src"; then
    fail "livekit $LIVEKIT_VERSION sets the stereo feature itself, patches/livekit-stereo.patch can go"
fi

# apply <directory> <patch>: patches that upstream already holds are skipped
apply() {
    if patch -d "$1" -p1 --dry-run --force --silent <"$2" >/dev/null; then
        patch -d "$1" -p1 --force --silent --no-backup-if-mismatch <"$2"
    elif patch -d "$1" -p1 --dry-run --force --silent --reverse <"$2" >/dev/null; then
        echo "$2 is part of upstream" >&2
    else
        fail "$2 does not apply"
    fi
}
for patch in patches/livekit-*.patch; do apply "$work/livekit" "$patch"; done
for patch in patches/matrix-rtc-*.patch; do apply "$work/rtc" "$patch"; done

# pin <file> <pattern> <replacement>: replaces the one line that matches
pin() {
    local found
    found=$(grep -cE "$2" "$1" || true)
    [[ "$found" == 1 ]] || fail "$found lines of ${1#"$work/"} match '$2'"
    sed -i -E "s#$2#$3#" "$1"
}
signaling=$(awk '$0 == "[dependencies.livekit-signaling]" { on = 1; next } /^\[/ { on = 0 }
    on && $1 == "version" { gsub(/"/, "", $3); print $3 }' "$work/livekit/Cargo.toml")
[[ "$signaling" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "livekit wants livekit-signaling '$signaling'"
manifest="$work/rtc/Cargo.toml"
pin "$manifest" '^livekit = \{ version = "[^"]*"' 'livekit = { path = "livekit"'
for crate in matrix-sdk matrix-sdk-base matrix-sdk-ui; do
    pin "$manifest" "^$crate = .*" "$crate = \"$MATRIX_SDK_VERSION\""
done
pin "$work/rtc/crates/matrix-rtc-livekit/Cargo.toml" \
    '^livekit-signaling = \{ version = "[^"]*"' "livekit-signaling = { version = \"$signaling\""
# One copy of ruma: the version that matrix-sdk uses
pin "$work/rtc/crates/matrix-rtc-matrix-sdk/Cargo.toml" \
    '^ruma = \{ (git = "[^"]*", rev|version) = "[^"]*"' "ruma = { version = \"$RUMA_VERSION\""

rm -rf livekit crates stand
mv "$work/livekit" livekit
mkdir crates stand
# The homeserver and the LiveKit server that the end-to-end test of Canens calls through
for part in docker-compose.yml livekit synapse; do mv "$work/rtc/demo/backend/$part" stand/; done
for crate in "${rtc_crates[@]}"; do mv "$work/rtc/crates/$crate" crates/; done
{
    echo '# Written by scripts/vendor.sh from the manifest of matrix-rust-rtc; edits here are lost.'
    awk '/^members = \[/ {
            print "members = [\"crates/*\", \"probe\"]\nexclude = [\"livekit\"]"; skip = 1
        }
        !skip { print }
        skip && /^\]/ { skip = 0 }' "$manifest"
} >Cargo.toml
