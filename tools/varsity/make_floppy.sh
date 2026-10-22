#!/usr/bin/env bash
#
# Make a bootable 360 KB 5.25" floppy image with VARSITY.EXE on it, for
# testing the accelerator in a PCjr.
#
# DOS itself can't be redistributed, so this starts from your own bootable
# 360 KB DOS disk image (tested with IBM PC-DOS 3.30 disk 1). It keeps the boot
# sector and system files (which must stay the first files on the disk), drops
# the rest of the utilities to make room, adds a few tools useful for testing,
# then VARSITY.EXE.
#
#   tools/varsity/make_floppy.sh DOS_DISK1.img [DOS_DISK2.img] [OUT.img]
#
# DOS_DISK2 (optional) supplies DEBUG/CHKDSK/MORE when they aren't on disk 1.
# OUT defaults to build/varsity_360k.img. Needs mtools. Builds VARSITY.EXE
# first if it is missing (build_dos.sh).
#
# FLOPPY_ADD="path ..." adds more files (8.3 names), e.g. an update image
# made by vupack.py and a benchmark:
#
#   FLOPPY_ADD="build/UPDATE.VUP ~/dos/SPEED600.EXE" tools/varsity/make_floppy.sh ...
#
# Copyright (c) 2026 Interim Computer Museum
# SPDX-License-Identifier: MIT
set -eo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
DISK1="${1:?usage: $0 DOS_DISK1.img [DOS_DISK2.img] [OUT.img]}"
DISK2="${2:-}"
OUT="${3:-$REPO/build/varsity_360k.img}"

# Files kept from the DOS disks (if present). The system files are never
# touched -- they must stay where SYS put them for the disk to boot.
SYSTEM="IBMBIO.COM IBMDOS.COM IO.SYS MSDOS.SYS COMMAND.COM"
KEEP="$SYSTEM FORMAT.COM SYS.COM MODE.COM"
FROM2="DEBUG.COM CHKDSK.COM MORE.COM"

command -v mcopy >/dev/null || { echo "ERROR: mtools not installed" >&2; exit 2; }
[ "$(stat -c %s "$DISK1")" = 368640 ] || { echo "ERROR: $DISK1 is not a 360 KB image" >&2; exit 2; }
[ -f "$HERE/VARSITY.EXE" ] || bash "$HERE/build_dos.sh"

mkdir -p "$(dirname "$OUT")"
cp "$DISK1" "$OUT"
chmod u+w "$OUT"
export MTOOLS_SKIP_CHECK=1

# Delete everything on disk 1 except the files we keep.
mdir -i "$OUT" -b -a :: | sed 's#^::/##' | while read -r f; do
    case " $KEEP " in *" ${f^^} "*) ;; *) mdel -i "$OUT" "::$f" 2>/dev/null || mdeltree -i "$OUT" "::$f" ;; esac
done
if [ -n "$DISK2" ]; then
    for f in $FROM2; do
        if mdir -i "$DISK2" "::$f" >/dev/null 2>&1; then
            mcopy -i "$DISK2" "::$f" "$HERE/.$f.tmp" && mcopy -o -i "$OUT" "$HERE/.$f.tmp" "::$f"
            rm -f "$HERE/.$f.tmp"
        fi
    done
fi
mcopy -o -i "$OUT" "$HERE/VARSITY.EXE" ::VARSITY.EXE
mcopy -o -i "$OUT" "$HERE/README.md" ::VARSITY.TXT
for f in ${FLOPPY_ADD:-}; do
    n="$(basename "$f" | tr '[:lower:]' '[:upper:]')"
    mcopy -o -i "$OUT" "$f" "::$n" || { echo "ERROR: $f does not fit on the floppy" >&2; exit 1; }
done

# Check it still boots the way it did: same boot sector, system files first.
cmp -n 512 "$DISK1" "$OUT" >/dev/null || { echo "ERROR: boot sector changed" >&2; exit 1; }
FIRST="$(mdir -i "$OUT" -b -a :: | head -2 | sed 's#^::/##' | tr '\n' ' ')"
case "$FIRST" in
    "IBMBIO.COM IBMDOS.COM "*|"IO.SYS MSDOS.SYS "*) ;;
    *) echo "ERROR: system files are not first ($FIRST)" >&2; exit 1 ;;
esac
mdir -i "$OUT" -a ::
echo "==> $OUT"
