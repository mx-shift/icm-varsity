#!/usr/bin/env bash
#
# VARSITY's machine-code SPI block loops (flash_tx_block / flash_rx_cmp in
# tools/varsity/varsity.c) on the core against the flash model (spiloop_test.cpp).
#
#   bash build_spiloop_test.sh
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
    --Mdir obj_dir_spiloop -o spiloop_test \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    spiloop_test.cpp

./obj_dir_spiloop/spiloop_test +slot_sync=1
