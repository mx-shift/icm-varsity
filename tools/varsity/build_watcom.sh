#!/usr/bin/env bash
#
# Build VARSITY.EXE with OpenWatcom 2.0 (cross-compiles on Linux; no DOS
# emulator needed). This is how CI builds the released VARSITY.EXE.
#
#   WATCOM=/path/to/openwatcom bash tools/varsity/build_watcom.sh [OUT.EXE]
#
# WATCOM is the OpenWatcom install (the directory with binl64/ and h/), e.g.
# the ow-snapshot.tar.xz from github.com/open-watcom/open-watcom-v2 releases.
# Small model, 8086 instructions only (the PCjr's 8088). build_dos.sh builds
# the same source with Turbo C++ 3.0 instead.
#
# Copyright (c) 2026 Interim Computer Museum
# SPDX-License-Identifier: MIT
set -eo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(realpath -m "${1:-$HERE/VARSITY.EXE}")"

if [ -z "${WATCOM:-}" ] || [ ! -d "$WATCOM/h" ]; then
    echo "ERROR: set WATCOM to your OpenWatcom directory (the one with h/ and binl64/)" >&2
    exit 2
fi
case "$(uname -m)" in
    aarch64|arm64) BIN="$WATCOM/arml64" ;;
    *)             BIN="$WATCOM/binl64" ;;
esac
export PATH="$BIN:$PATH" INCLUDE="$WATCOM/h"

mkdir -p "${TMPDIR:-$HOME/.cache}"
WORK="$(mktemp -d "${TMPDIR:-$HOME/.cache}/varsity-owc.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE/varsity.c" "$HERE"/*.h "$WORK/"
( cd "$WORK" && wcl -q -bt=dos -ms -0 -os -s -wx -fe=VARSITY.EXE varsity.c )
cp "$WORK/VARSITY.EXE" "$OUT"
echo "==> OK: $OUT"
ls -l "$OUT"
