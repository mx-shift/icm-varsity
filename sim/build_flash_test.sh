#!/usr/bin/env bash
#
# Build the standalone DOWNLOAD MICROCODE SPI-flash test driver for
# the ICM Varsity. Runs a program that frames a JEDEC-ID read over the WRMSR/
# RDMSR flash path (indices 2/3 -> spi_flash.v) against the behavioral
# spi_flash_model in sim_models.v, and checks the returned ID bytes.
#
#   ./obj_dir_flash/flash_test
#
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"

python3 "$REPO/microcode/ucode_assembler.py" assemble \
    "$REPO/microcode/icm_varsity_microcode.txt" --mem microcode.mem

# Build-stamp the CPUID version leaves from git (eu.v `include`s the .vh).
GIT_VERSION=$(cd "$REPO" && git describe --tags --match 'fpga-v*' --dirty --always 2>/dev/null || echo unknown)
python3 "$REPO/scripts/gen_cpuid_data.py" "$GIT_VERSION" "$REPO/rtl/eu_cpuid_data.vh"

verilator --cc --exe --build -O3 --top-module tb_top \
    -I"$REPO/rtl" \
    --x-assign fast --x-initial fast \
    -CFLAGS '-O3 -std=c++17 -march=native' \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
    --Mdir obj_dir_flash -o flash_test \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    flash_test.cpp

echo "built: $(pwd)/obj_dir_flash/flash_test"
echo "run: ./obj_dir_flash/flash_test"
