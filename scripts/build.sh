#!/usr/bin/env bash
#######################################################################
# ICM Varsity  --  one-shot bitstream build
#
# Assembles the microcode, then drives ISE 14.7 (xtclsh) to recreate the
# project and produce build/icm_varsity.bit. Run on the CentOS 6 build
# VM (ISE only runs there); see README.
#
#   bash scripts/build.sh
#
# Env overrides:
#   ISE_SETTINGS  path to ISE settings64.sh (default below)
#   PYTHON        python interpreter for the assembler (default: python)
#######################################################################
set -eo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO"

ISE_SETTINGS="${ISE_SETTINGS:-/opt/Xilinx/14.7/ISE_DS/settings64.sh}"
PYTHON="${PYTHON:-python}"

# --- 1. ISE environment (puts xtclsh/coregen/xst/map/par/bitgen on PATH) ---
if [ ! -f "$ISE_SETTINGS" ]; then
    echo "ERROR: ISE settings not found at $ISE_SETTINGS" >&2
    echo "       set ISE_SETTINGS=/path/to/settings64.sh" >&2
    exit 1
fi
# settings64.sh references unset vars; source it before 'set -u' territory.
# shellcheck disable=SC1090
source "$ISE_SETTINGS" >/dev/null

command -v xtclsh >/dev/null 2>&1 || { echo "ERROR: xtclsh not on PATH after sourcing ISE settings" >&2; exit 1; }

# --- 2. Clean working tree ---
BUILD="$REPO/build"
rm -rf "$BUILD"
mkdir -p "$BUILD/ipcore"

# --- 3. Assemble microcode fresh, next to the EU4Kx32 .xco so CoreGen's
#        relative coe_file= resolves. ---
echo "==> Assembling microcode ($("$PYTHON" --version 2>&1)) ..."
"$PYTHON" microcode/ucode_assembler.py assemble \
    microcode/icm_varsity_microcode.txt \
    --coe "$BUILD/ipcore/icm_varsity_microcode.coe"

# --- 3a. Build-stamp the CPUID version leaves (rtl/eu_cpuid_data.vh, git-ignored,
#         included by eu.v) from git describe. ---
# (cwd is $REPO here; avoid `git -C`, unsupported by the VM's git 1.7.1)
GIT_VERSION=$(git describe --tags --dirty --always 2>/dev/null || echo unknown)
"$PYTHON" scripts/gen_cpuid_data.py "$GIT_VERSION" rtl/eu_cpuid_data.vh
echo "==> CPUID version stamp: $GIT_VERSION"

# --- 4. Stage the IP definitions beside the generated .coe ---
cp ipcore/EU4Kx32.xco ipcore/spartan6_pll.xco "$BUILD/ipcore/"

# --- 4b. Regenerate the CORE Generator IP from the .xco files. Adding a .xco
#         as a project source does NOT auto-run coregen in the batch flow, so
#         do it explicitly. coregen needs a project (.cgp) for the target part. ---
cat > "$BUILD/ipcore/coregen.cgp" <<'CGP'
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
echo "==> Regenerating CORE Generator IP ..."
( cd "$BUILD/ipcore" \
    && coregen -b EU4Kx32.xco      -p coregen.cgp \
    && coregen -b spartan6_pll.xco -p coregen.cgp )

# --- 5. Run the ISE flow from inside the build dir ---
echo "==> Running ISE flow ..."
( cd "$BUILD" && xtclsh "$REPO/scripts/build.tcl" )

# --- 6. Collect the bitstream ---
BIT="$BUILD/icm_varsity.bit"
if [ -f "$BIT" ]; then
    echo "==> SUCCESS"
    ls -l "$BIT"
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$BIT"; fi
else
    echo "ERROR: bitstream not produced ($BIT)" >&2
    echo "       see $BUILD/icm_varsity.{syr,bld,par,bgn} for flow logs" >&2
    exit 1
fi
