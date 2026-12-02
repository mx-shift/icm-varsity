#!/usr/bin/env bash
#
# Build the ICM Varsity 8088 single-step test runner (host-side).
#
# Builds the Verilator harness (icm_cpu_sim.v, sim_models.v, tb_top.sv) with
# the test-suite driver main.cpp, which runs Daniel Balsom's 8088
# single-step suite (SingleStepTests/8088 on GitHub) against the verilated RTL:
#
#   ./obj_dir_tester/cosim_tester <8088/v1/OP.json.gz> <max_tests> [verbose] [trace]
#
# Then ./verify_alu.sh V1_DIR sweeps the arithmetic opcodes. Output:
#   sim/obj_dir_tester/cosim_tester (+ sim/microcode.mem)
#
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"

python3 "$REPO/microcode/ucode_assembler.py" assemble \
    "$REPO/microcode/icm_varsity_microcode.txt" \
    --mem microcode.mem

# Build-stamp the CPUID version leaves from git.
GIT_VERSION=$(cd "$REPO" && git describe --tags --match 'fpga-v*' --dirty --always 2>/dev/null || echo unknown)
python3 "$REPO/scripts/gen_cpuid_data.py" "$GIT_VERSION" "$REPO/rtl/eu_cpuid_data.vh"

verilator --cc --exe --build -O3 \
    -I"$REPO/rtl" \
    --top-module tb_top \
    --x-assign fast --x-initial fast \
    -CFLAGS '-O3 -std=c++17 -march=native' \
    -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
    --Mdir obj_dir_tester \
    -o cosim_tester \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    main.cpp

echo "built: $(pwd)/obj_dir_tester/cosim_tester"
echo "run e.g.: ./obj_dir_tester/cosim_tester <8088/v1>/00.json.gz 1000"
