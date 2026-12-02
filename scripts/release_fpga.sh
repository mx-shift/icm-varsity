#!/usr/bin/env bash
#
# Publish a gateware release: attach the ISE build's outputs to the GitHub
# release for an fpga-v* tag and take it out of draft.
#
#   bash scripts/release_fpga.sh fpga-vN [BUILD_DIR]
#
# Run on a machine with `gh` (logged in) after building the tag on the ISE VM
# (scripts/build.sh) and copying its build/ directory back. BUILD_DIR
# (default: build) must hold icm_varsity.mcs, icm_varsity.bin, recovery.bit
# and update.bit, plus build.log for the version check: the CPUID version
# stamped into the bitstreams must be exactly the tag's vN (fpga-vN reports
# as vN), i.e. a clean build of the tag.
# ALLOW_VERSION_MISMATCH=1 skips that check.
#
# Makes UPDATE.VUP (vupack.py, cross-checked against the merged image) and
# SHA256SUMS. The release workflow (.github/workflows/release-fpga.yml)
# creates the draft when the tag is pushed; if it hasn't yet, this creates it.
#
# Copyright (c) 2026 Interim Computer Museum
# SPDX-License-Identifier: MIT
set -eo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TAG="${1:?usage: $0 fpga-vN [BUILD_DIR]}"
B="$(cd "${2:-$REPO/build}" && pwd)"

case "$TAG" in fpga-v*) ;; *) echo "ERROR: $TAG is not an fpga-v* tag" >&2; exit 2 ;; esac
command -v gh >/dev/null || { echo "ERROR: gh (GitHub CLI) not installed" >&2; exit 2; }
cd "$REPO"
git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || { echo "ERROR: no tag $TAG here" >&2; exit 2; }
git ls-remote --exit-code --tags origin "refs/tags/$TAG" >/dev/null \
    || { echo "ERROR: tag $TAG is not pushed (git push origin $TAG)" >&2; exit 2; }

FILES="icm_varsity.mcs icm_varsity.bin recovery.bit update.bit"
for f in $FILES; do
    [ -f "$B/$f" ] || { echo "ERROR: $B/$f missing" >&2; exit 2; }
done

STAMP="$(sed -n 's/^==> CPUID version stamp: //p' "$B/build.log" 2>/dev/null | tr -d '\r' | head -1)"
WANT="${TAG#fpga-}"
if [ "$STAMP" != "$WANT" ]; then
    if [ "${ALLOW_VERSION_MISMATCH:-}" = 1 ]; then
        echo "WARNING: bitstreams are stamped '${STAMP:-?}', not '$WANT' (ALLOW_VERSION_MISMATCH=1)" >&2
    else
        echo "ERROR: bitstreams are stamped '${STAMP:-?}' (build.log), not '$WANT':" >&2
        echo "       build the tag itself, clean, on the ISE VM (or ALLOW_VERSION_MISMATCH=1)" >&2
        exit 1
    fi
fi

mkdir -p "$HOME/.cache"
WORK="$(mktemp -d "$HOME/.cache/varsity-release.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
for f in $FILES; do cp "$B/$f" "$WORK/"; done
[ -f "$B/build.log" ] && cp "$B/build.log" "$WORK/"
python3 tools/varsity/vupack.py "$WORK/update.bit" "$WORK/UPDATE.VUP" \
    --check-mcs-bin "$WORK/icm_varsity.bin"
(cd "$WORK" && sha256sum -- * > SHA256SUMS)

NOTES="ICM Varsity gateware \`$TAG\` (CPUID version \`${STAMP:-?}\`).

- \`icm_varsity.mcs\` / \`icm_varsity.bin\`: the whole SPI flash (recovery @ 0x000000, update @ 0x400000), for iMPACT/JTAG or flashrom
- \`UPDATE.VUP\`: the update image for \`VARSITY UPDATE\` from DOS (needs a \`tool-v*\` VARSITY.EXE)
- \`recovery.bit\` / \`update.bit\`: the individual images
- \`icm_varsity_microcode.coe\` / \`.mem\`: the assembled microcode"

if ! gh release view "$TAG" >/dev/null 2>&1; then
    gh release create "$TAG" --verify-tag --draft --title "Gateware ${TAG#fpga-}" --notes "$NOTES"
fi
gh release upload "$TAG" --clobber "$WORK"/*
gh release edit "$TAG" --draft=false --notes "$NOTES"
gh release view "$TAG" --json url,assets --jq '.url, (.assets[].name)'
