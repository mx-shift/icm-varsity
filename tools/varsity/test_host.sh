#!/usr/bin/env bash
#
# Host tests for the update path, no hardware or bitstream needed: makes a
# synthetic update .bit (a real one comes from the ISE build), packs it with
# vupack.py, and runs test_vupd.c -- VARSITY UPDATE's reader and flash writer
# (vupd.h) against a W25Q128 model, with and without the memory buffers.
#
#   bash tools/varsity/test_host.sh [update.bit]
#
# Copyright (c) 2026 Interim Computer Museum
# SPDX-License-Identifier: MIT
set -eo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
CC="${CC:-cc}"
mkdir -p "$HOME/.cache"
WORK="$(mktemp -d "${TMPDIR:-$HOME/.cache}/varsity-host.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

if [ -n "${1:-}" ]; then
    cp "$1" "$WORK/update.bit"
else
    # Same shape as an xc6slx9 .bit: header fields a..d, then 'e' + the
    # configuration data (sync word, frames of mostly-repeating words).
    python3 - "$WORK/update.bit" <<'PY'
import random, struct, sys
rnd = random.Random(1)
data = bytearray(b'\xff' * 16 + b'\xaa\x99\x55\x66')
while len(data) < 340884:
    if rnd.random() < 0.7:
        data += b'\x00' * rnd.randrange(2, 200, 2)
    else:
        data += bytes(rnd.getrandbits(8) for _ in range(rnd.randrange(2, 64, 2)))
data = bytes(data[:340884])
def field(k, s):
    s += b'\0'
    return k + struct.pack('>H', len(s)) + s
blob = (b'\x00\x09\x0f\xf0\x0f\xf0\x0f\xf0\x0f\xf0\x00\x00\x01' +
        field(b'a', b'icm_varsity.ncd;UserID=0xFFFFFFFF') +
        field(b'b', b'6slx9tqg144') + field(b'c', b'2026/12/01') +
        field(b'd', b'12:00:00') + b'e' + struct.pack('>I', len(data)) + data)
open(sys.argv[1], 'wb').write(blob)
PY
fi

python3 "$HERE/vupack.py" "$WORK/update.bit" "$WORK/UPDATE.VUP"
"$CC" -std=c89 -Wall -Werror -O2 -o "$WORK/test_vupd" "$HERE/test_vupd.c"
( cd "$WORK" && ./test_vupd UPDATE.VUP update.bit )
