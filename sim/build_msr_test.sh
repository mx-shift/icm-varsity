#!/usr/bin/env bash
#
# Build the RDMSR/WRMSR test driver (msr_test.cpp) for the ICM Varsity: it
# enables the extension prefix, then checks feature-register reads and writes
# through RDMSR/WRMSR and both 0xFFFF0 write modes.
#
#   ./obj_dir_msr/msr_test
#
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"

python3 "$REPO/microcode/ucode_assembler.py" assemble \
    "$REPO/microcode/icm_varsity_microcode.txt" --mem microcode.mem

# Build-stamp the CPUID version leaves from git.
GIT_VERSION=$(cd "$REPO" && git describe --tags --match 'fpga-v*' --dirty --always 2>/dev/null || echo unknown)
python3 "$REPO/scripts/gen_cpuid_data.py" "$GIT_VERSION" "$REPO/rtl/eu_cpuid_data.vh"

verilator --cc --exe --build -O3 --top-module tb_top \
    -I"$REPO/rtl" \
    --x-assign fast --x-initial fast \
    -CFLAGS '-O3 -std=c++17 -march=native' \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
    --Mdir obj_dir_msr -o msr_test \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    msr_test.cpp

echo "built: $(pwd)/obj_dir_msr/msr_test"
echo "run: ./obj_dir_msr/msr_test"
