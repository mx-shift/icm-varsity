#!/usr/bin/env bash
# Build and run the update-slot probe test (rtl/slot_probe.v + rtl/spi_flash.v
# against the behavioural W25Q128 in sim_models.v).
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"
verilator --cc --exe --build -O2 --top-module probe_tb -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
    --Mdir obj_dir_probe -o probe_test probe_tb.sv sim_models.v \
    "$REPO/rtl/slot_probe.v" "$REPO/rtl/spi_flash.v" probe_test.cpp > obj_dir_probe.log 2>&1 \
    || { cat obj_dir_probe.log; exit 1; }
fail=0
run() { local name="$1" want="$2"; shift 2; local out; out="$(./obj_dir_probe/probe_test "$@")"
        if [[ "$out" == *"$want"* ]]; then echo "ok   [$name] $out"; else echo "FAIL [$name] want '$want': $out"; fail=1; fi; }
run "erased slot: no sync, 3 attempts" "done=1 ok=0 cs_n=1 tries=3"
run "bitstream in slot (sync @0x10)"  "done=1 ok=1 cs_n=1 tries=1" +slot_sync=1
run "first read fails, retry finds it" "done=1 ok=1 cs_n=1 tries=2" +slot_sync=1 +read_fail=1
run "diagnostics after a failed read" "diag sr=00/FF/FF id=EF4018 idle=1" +slot_sync=1 +read_fail=1
run "no diagnostics when attempt 1 works" "diag sr=00/00/00 id=000000 idle=1" +slot_sync=1
run "two reads fail, third finds it"  "done=1 ok=1 cs_n=1 tries=3" +slot_sync=1 +read_fail=2
run "all three reads fail: no sync"   "done=1 ok=0 cs_n=1 tries=3" +slot_sync=1 +read_fail=3
run "sync at the very start"          "done=1 ok=1 cs_n=1" +slot_sync=1 +slot_sync_at=0
run "sync at the last probed bytes"   "done=1 ok=1 cs_n=1" +slot_sync=1 +slot_sync_at=3C
run "sync just past the window"       "done=1 ok=0 cs_n=1" +slot_sync=1 +slot_sync_at=3D
exit $fail
