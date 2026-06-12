#!/usr/bin/env bash
#
# Build and run the MultiBoot boot-manager test: rtl/icap_reboot.v against a
# behavioural ICAP_SPARTAN6 (icap_models.v) that parses the real packet
# stream. Runs the scenario table below for both the recovery and the update
# build and checks each decision.
#
#   bash build_icap_test.sh
#
set -e
cd "$(dirname "$0")"
REPO="$(cd .. && pwd)"
fail=0
for rec in 1 0; do
    verilator --cc --exe --build -O2 --top-module icap_tb -GIS_REC=$rec \
        -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-fatal \
        --Mdir obj_dir_icap -o icap_test \
        icap_tb.sv icap_models.v "$REPO/rtl/icap_reboot.v" icap_test.cpp > obj_dir_icap.log 2>&1 \
        || { cat obj_dir_icap.log; exit 1; }
    run() {   # name, expected-substring, args...
        local name="$1" want="$2"; shift 2
        local out; out="$(./obj_dir_icap/icap_test "$@")"
        if [[ "$out" == *"$want"* && "$out" == *"perr=0"* ]]; then echo "ok   [$name] $out"
        else echo "FAIL [$name] want '$want': $out"; fail=1; fi
    }
    if [ $rec = 1 ]; then
        echo "--- recovery build ---"
        run "cold boot, slot has a bitstream: jump"  "iprog=1 g1=0000 g2=0340 g3=0000 g4=0300 g5w=0001 mode=2100" +g5=0 +bootsts=0001
        run "waits for a slow probe, then jumps"     "iprog=1 g1=0000 g2=0340 g3=0000 g4=0300 g5w=0001 mode=2100 reads(g5=1 bootsts=1) perr=0 busy=0 early=0" +g5=0 +bootsts=0001 probe_delay=30000
        run "slot erased (no sync word): stay"       "iprog=0" +g5=0 +bootsts=0001 slot=0
        run "attempt already made (G5=1): stay"      "iprog=0" +g5=1 +bootsts=0001
        run "REBOOT RECOVERY sentinel: stay"         "iprog=0" +g5=FF +bootsts=0001
        run "fallback after watchdog: stay"          "iprog=0" +g5=0 +bootsts=300B
        run "fallback after CRC error: stay"         "iprog=0" +g5=0 +bootsts=3023
        run "any strike count: stay"                 "iprog=0" +g5=0 +bootsts=1001
        run "reads both registers"                   "reads(g5=1 bootsts=1)" +g5=0 +bootsts=0001
        run "read latency 1: still reads G5=1, stay" "iprog=0" +g5=1 +bootsts=0001 +rd_lat=1
        run "read latency 3: still reads G5=1, stay" "iprog=0" +g5=1 +bootsts=0001 +rd_lat=3
        run "read latency 4: BOOTSTS fail seen, stay" "iprog=0" +g5=0 +bootsts=300B +rd_lat=4
        run "read latency 1..4: jump when healthy"   "iprog=1 g1=0000 g2=0340 g3=0000 g4=0300 g5w=0001 mode=2100" +g5=0 +bootsts=0001 +rd_lat=4
        run "reads never complete: stay (fail safe)" "iprog=0" +g5=0 +bootsts=0001 +rd_lat=40
        run "stay, then REBOOT UPDATE (G5=1)"        "iprog=1 g1=0000 g2=0340 g3=0000 g4=0300 g5w=0001 mode=2100" +g5=1 +bootsts=300B reboot=1
        run "stay, then REBOOT RECOVERY"             "iprog=1 g1=0000 g2=0300 g3=0000 g4=0300 g5w=00FF mode=2100" +g5=1 +bootsts=0001 reboot=0
    else
        echo "--- update build ---"
        run "update power-up: clear GENERAL5, no jump" "iprog=0" +g5=2 +bootsts=0001
        run "update clears GENERAL5"              "g5now=0000" +g5=1 +bootsts=0001
        run "update waits for a slow probe"       "early=0 g5now=0000" +g5=1 +bootsts=0001 probe_delay=30000
        run "update power-up never reads"         "reads(g5=0 bootsts=0)" +g5=2 +bootsts=0001
        run "update: REBOOT RECOVERY"              "iprog=1 g1=0000 g2=0300 g3=0000 g4=0300 g5w=00FF mode=2100" +g5=2 reboot=0
    fi
done
exit $fail
