#!/usr/bin/env bash
#
# Build and run every self-checking Verilator test (what CI runs):
#
#   bash sim/run_tests.sh
#
# MultiBoot boot manager, update-slot probe, VARSITY's SPI block loops and its
# prefix enable/restore sequence, RDMSR/WRMSR, the SPI flash path, and CPUID
# (vendor + version leaves). Exits non-zero if any of them fails.
#
# The 8088 single-step sweep (build_tester.sh + verify_alu.sh) needs the
# external test suite and is not run here.
#
# Copyright (c) 2026 Interim Computer Museum
# SPDX-License-Identifier: MIT
set -o pipefail
cd "$(dirname "$0")"

failed=()
step() {
    local name="$1"; shift
    echo "::group::$name"
    if "$@"; then echo "::endgroup::"; echo "PASS  $name"
    else echo "::endgroup::"; echo "FAIL  $name"; failed+=("$name"); fi
}

cpuid_vendor() {
    bash build_cpuid_test.sh && ./obj_dir_cpuid/cpuid_test 0 | tee cpuid.log && grep -q '"SeeICM"' cpuid.log
}

step "icap boot manager"  bash build_icap_test.sh
step "update-slot probe"  bash build_probe_test.sh
step "SPI block loops"    bash build_spiloop_test.sh
step "prefix enable/restore" bash build_ext_test.sh
step "RDMSR/WRMSR"        bash -c 'bash build_msr_test.sh && ./obj_dir_msr/msr_test'
step "SPI flash path"     bash -c 'bash build_flash_test.sh && ./obj_dir_flash/flash_test'
step "CPUID vendor"       cpuid_vendor

if [ ${#failed[@]} -ne 0 ]; then
    echo "FAILED: ${failed[*]}"
    exit 1
fi
echo "all simulation tests passed"
