#!/usr/bin/env bash
#######################################################################
# ICM Varsity  --  dual-image MultiBoot bitstream build
#
# Assembles the microcode, then drives ISE 14.7 (xtclsh) to build BOTH the
# recovery and update bitstreams and merge them into a single MultiBoot SPI
# PROM image: recovery at flash 0x000000, update at 0x400000. Two flashable
# outputs:
#   build/icm_varsity.mcs  -- Intel hex, for iMPACT / JTAG flashing
#   build/icm_varsity.bin  -- raw 16 MB image (0xFF-padded), for flashrom
# Run on the CentOS 6 build VM (ISE only runs there); see README and
# docs/multiboot.md.
#
#   bash scripts/build.sh                 # both images + the merged .mcs/.bin
#   ICM_IMAGE=recovery bash scripts/build.sh   # just one image (quick check)
#
# Env overrides:
#   ISE_SETTINGS  path to ISE settings64.sh (default below)
#   PYTHON        python interpreter for the assembler (default: python)
#   ICM_IMAGE     recovery | update — build only that one (skip the .mcs merge)
#   ICM_VERSION   CPUID version string (default: git describe of the build tree,
#                 fpga-v* tags only, "fpga-" dropped: fpga-v2 -> v2)
#######################################################################
set -eo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

ISE_SETTINGS="${ISE_SETTINGS:-/opt/Xilinx/14.7/ISE_DS/settings64.sh}"
PYTHON="${PYTHON:-python}"

# --- 1. ISE environment (puts xtclsh/coregen/xst/map/par/bitgen/promgen on PATH) ---
if [ ! -f "$ISE_SETTINGS" ]; then
    echo "ERROR: ISE settings not found at $ISE_SETTINGS" >&2
    echo "       set ISE_SETTINGS=/path/to/settings64.sh" >&2
    exit 1
fi
# shellcheck disable=SC1090
source "$ISE_SETTINGS" >/dev/null
command -v xtclsh >/dev/null 2>&1 || { echo "ERROR: xtclsh not on PATH after sourcing ISE settings" >&2; exit 1; }

OUT="$REPO/build"
rm -rf "$OUT"
mkdir -p "$OUT"

# --- 2. Shared prep: assemble microcode once, build-stamp the CPUID version.
#        The .coe is copied into each image's build dir (CoreGen resolves it
#        relative to the .xco). eu_cpuid_data.vh is the same for both images. ---
echo "==> Assembling microcode ($("$PYTHON" --version 2>&1)) ..."
"$PYTHON" microcode/ucode_assembler.py assemble \
    microcode/icm_varsity_microcode.txt --coe "$OUT/icm_varsity_microcode.coe"

# (cwd is $REPO; avoid `git -C`, unsupported by the VM's git 1.7.1)
GIT_VERSION="${ICM_VERSION:-$(git describe --tags --match 'fpga-v*' --dirty --always 2>/dev/null || echo unknown)}"
GIT_VERSION="${GIT_VERSION#fpga-}"      # tag fpga-vN reports as vN
"$PYTHON" scripts/gen_cpuid_data.py "$GIT_VERSION" rtl/eu_cpuid_data.vh
echo "==> CPUID version stamp: $GIT_VERSION"

# --- build one image: $1 = name (recovery|update), $2 = Verilog macros ---
build_image() {
    local name="$1" macros="$2"
    local B="$REPO/build/$name"
    echo "==> Building '$name' image (macros: '${macros:-none}') ..."
    rm -rf "$B"; mkdir -p "$B/ipcore"

    cp "$OUT/icm_varsity_microcode.coe" "$B/ipcore/"
    cp ipcore/EU4Kx32.xco ipcore/spartan6_pll.xco "$B/ipcore/"
    cat > "$B/ipcore/coregen.cgp" <<'CGP'
SET busformat = BusFormatAngleBracketNotRipped
SET designentry = Verilog
SET device = xc6slx9
SET devicefamily = spartan6
SET flowvendor = Other
SET package = tqg144
SET speedgrade = -3
SET verilogsim = true
SET vhdlsim = false
CGP
    ( cd "$B/ipcore" \
        && coregen -b EU4Kx32.xco      -p coregen.cgp \
        && coregen -b spartan6_pll.xco -p coregen.cgp )

    ( cd "$B" && ICM_REPO="$REPO" ICM_VERILOG_MACROS="$macros" xtclsh "$REPO/scripts/build.tcl" )

    local bit="$B/icm_varsity.bit"
    [ -f "$bit" ] || { echo "ERROR: '$name' bitstream not produced ($bit)" >&2
                       echo "       see $B/icm_varsity.{syr,bld,par,bgn}" >&2; exit 1; }
    cp "$bit" "$OUT/$name.bit"
    echo "==> '$name' OK: $OUT/$name.bit"
}

# --- 3. Build the requested image(s) ---
if [ -n "${ICM_IMAGE:-}" ]; then
    case "$ICM_IMAGE" in
        recovery) build_image recovery "" ;;
        update)   build_image update   "UPDATE_IMAGE" ;;
        *) echo "ERROR: ICM_IMAGE must be 'recovery' or 'update'" >&2; exit 2 ;;
    esac
    echo "==> SUCCESS (single image: $ICM_IMAGE)"
    exit 0
fi

build_image recovery ""
build_image update   "UPDATE_IMAGE"

# --- 4. Merge into a MultiBoot SPI PROM image (W25Q128JV = 16 MB = 16384 KB).
#        recovery @ 0x000000, update @ 0x400000. -spi disables the parallel-PROM
#        bit swap (SPI flashes are programmed as-is). ---
echo "==> Merging MultiBoot SPI PROM image ..."
MCS="$OUT/icm_varsity.mcs"
promgen -w -spi -p mcs -s 16384 -o "$MCS" \
        -u 0      "$OUT/recovery.bit" \
        -u 400000 "$OUT/update.bit"

[ -f "$MCS" ] || { echo "ERROR: .mcs not produced ($MCS)" >&2; exit 1; }

# --- 5. Raw flash image for flashrom (and any in-system SPI writer).
#        flashrom requires a binary EXACTLY the size of the device, so we pad
#        the .mcs out to the full 16 MB with 0xFF (the erased state -- lets
#        flashrom skip unchanged sectors). promgen's own -p bin truncates to the
#        last data byte, so convert the .mcs with objcopy instead: its ihex
#        reader handles the extended-address records and --pad-to/--gap-fill give
#        a clean, full-size, no-massaging-needed image. (.mcs stays for iMPACT.)
BIN="$OUT/icm_varsity.bin"
FLASH_BYTES=16777216        # W25Q128JV = 128 Mbit = 16 MB
if command -v objcopy >/dev/null 2>&1; then
    objcopy -I ihex -O binary --pad-to "$FLASH_BYTES" --gap-fill 0xFF "$MCS" "$BIN"
    actual=$(stat -c %s "$BIN" 2>/dev/null || echo 0)
    if [ "$actual" != "$FLASH_BYTES" ]; then
        echo "ERROR: $BIN is $actual bytes, expected $FLASH_BYTES" >&2; exit 1
    fi
else
    echo "WARNING: objcopy not found -- skipping flashrom .bin (only .mcs produced)" >&2
    BIN=""
fi

echo "==> SUCCESS"
ls -l "$OUT/recovery.bit" "$OUT/update.bit" "$MCS" ${BIN:+"$BIN"}
if command -v sha256sum >/dev/null 2>&1; then sha256sum "$MCS" ${BIN:+"$BIN"}; fi
