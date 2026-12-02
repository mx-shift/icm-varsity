#!/usr/bin/env bash
#
# Build the standalone CPUID (0F A2) test driver for the ICM Varsity.
# Runs a tiny program that enables the extension prefix and executes CPUID for
# a given leaf, then prints AX:BX:CX:DX.
#
#   ./obj_dir_cpuid/cpuid_test <leaf>     # leaf 0 = vendor "SeeICM" + max-leaf
#   VERILATOR_DEFINES=+define+UPDATE_IMAGE builds the update-image variant
#
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"

python3 "$REPO/microcode/ucode_assembler.py" assemble \
    "$REPO/microcode/icm_varsity_microcode.txt" --mem microcode.mem

# Build-stamp the CPUID version leaves from git.
GIT_VERSION=$(cd "$REPO" && git describe --tags --match 'fpga-v*' --dirty --always 2>/dev/null || echo unknown)
python3 "$REPO/scripts/gen_cpuid_data.py" "$GIT_VERSION" "$REPO/rtl/eu_cpuid_data.vh"

verilator --cc --exe --build -O3 --top-module tb_top ${VERILATOR_DEFINES:-} \
    -I"$REPO/rtl" \
    --x-assign fast --x-initial fast \
    -CFLAGS '-O3 -std=c++17 -march=native' \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
    --Mdir obj_dir_cpuid -o cpuid_test \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    cpuid_test.cpp

echo "built: $(pwd)/obj_dir_cpuid/cpuid_test"
echo "run e.g.: ./obj_dir_cpuid/cpuid_test 0"
