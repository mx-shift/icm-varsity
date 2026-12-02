#!/usr/bin/env bash
#
# Build and run the VARSITY ext_begin()/ext_end() sequence test (ext_test.cpp):
# the prefix probe, the 0xFFFF0 OR-mode enable, RDMSR and the WRMSR restore,
# from several starting feature bytes.
#
#   bash build_ext_test.sh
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
    --Mdir obj_dir_ext -o ext_test \
    tb_top.sv icm_cpu_sim.v sim_models.v \
    "$REPO/rtl/eu.v" "$REPO/rtl/biu_min.v" "$REPO/rtl/spi_flash.v" \
    ext_test.cpp

fail=0
for init in 00 01 02 03 04 05 06 07; do
    ./obj_dir_ext/ext_test $init || fail=1
done
exit $fail
