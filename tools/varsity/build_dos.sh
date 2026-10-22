#!/usr/bin/env bash
#
# Build VARSITY.EXE on a modern host: run Turbo C++ 3.0 under DOSBox-X.
#
#   TC_DIR=/path/to/TC bash tools/varsity/build_dos.sh
#
# Needs DOSBox-X (the dosbox-x binary, or the com.dosbox_x.DOSBox-X flatpak)
# and Turbo C++ 3.0: TC_DIR is its directory, the one holding BIN/TCC.EXE,
# INCLUDE and LIB. DOSBOX overrides the command that starts DOSBox-X. With no
# display, DOSBox-X runs on SDL's dummy video driver.
#
set -eo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="varsity.c"
EXE="VARSITY.EXE"

if [ -z "${TC_DIR:-}" ] || [ ! -f "$TC_DIR/BIN/TCC.EXE" ]; then
    echo "ERROR: set TC_DIR to your Turbo C++ 3.0 directory (the one with BIN/TCC.EXE)" >&2
    exit 2
fi
if [ -n "${DOSBOX:-}" ]; then
    read -r -a DOSBOX_CMD <<< "$DOSBOX"
elif command -v dosbox-x >/dev/null 2>&1; then
    DOSBOX_CMD=(dosbox-x)
elif command -v flatpak >/dev/null 2>&1 && flatpak info com.dosbox_x.DOSBox-X >/dev/null 2>&1; then
    DOSBOX_CMD=(flatpak run com.dosbox_x.DOSBox-X)
else
    echo "ERROR: DOSBox-X not found (install dosbox-x, or set DOSBOX)" >&2
    exit 2
fi
if [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    export SDL_VIDEODRIVER=dummy
    [ "${DOSBOX_CMD[0]}" = flatpak ] && DOSBOX_CMD=(flatpak run --env=SDL_VIDEODRIVER=dummy "${DOSBOX_CMD[@]:2}")
fi

# Work under $HOME: a flatpak'd DOSBox-X has its own /tmp.
mkdir -p "$HOME/.cache"
WORK="$(mktemp -d "$HOME/.cache/varsity-build.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
cp "$HERE/$SRC" "$WORK/$SRC"
cp "$HERE"/*.h "$WORK/"
cat > "$WORK/build.conf" <<CONF
[sdl]
output=surface
[dosbox]
machine=svga_s3
[autoexec]
mount c $WORK
mount e $TC_DIR
c:
set PATH=E:\\BIN
set INCLUDE=E:\\INCLUDE
set LIB=E:\\LIB
tcc -ms -IE:\\INCLUDE -LE:\\LIB $SRC > tcc.log
exit
CONF

echo "==> Building $EXE under DOSBox-X ..."
"${DOSBOX_CMD[@]}" -conf "$WORK/build.conf" -fastlaunch > "$WORK/dosbox.log" 2>&1 || true

if [ -f "$WORK/$EXE" ]; then
    cp "$WORK/$EXE" "$HERE/$EXE"
    echo "==> OK: $HERE/$EXE"
    ls -l "$HERE/$EXE"
    grep -i "warning" "$WORK/tcc.log" 2>/dev/null | tr -d '\r' || true
else
    echo "ERROR: $EXE not produced. Compile log:" >&2
    cat "$WORK/tcc.log" 2>/dev/null >&2
    exit 1
fi
