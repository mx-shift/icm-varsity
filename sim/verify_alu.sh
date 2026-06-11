#!/bin/bash
# Verify the ALU (CARRY4) against the 8088 single-step suite: every opcode that
# exercises the adder / carry / arithmetic flags.
#
#   ./verify_alu.sh V1_DIR [N]
#
# V1_DIR is the suite's 8088/v1 directory (SingleStepTests/8088 on GitHub);
# N tests per opcode (default 1000).
V1=$(cd "${1:?usage: $0 V1_DIR [N]}" && pwd)
N=${2:-1000}
cd "$(dirname "$0")"
OPS="00 01 02 03 04 05 10 11 12 13 14 15 18 19 1A 1B 1C 1D 28 29 2A 2B 2C 2D 38 39 3A 3B 3C 3D 40 41 47 48 49 4F 80 81 83 F6 F7"
fail_total=0
for op in $OPS; do
  out=$(./obj_dir_tester/cosim_tester "$V1/$op.json.gz" "$N" 2>/dev/null | grep -E "run,")
  p=$(echo "$out" | sed -nE 's/.* ([0-9]+) passed.*/\1/p')
  f=$(echo "$out" | sed -nE 's/.* ([0-9]+) failed.*/\1/p')
  s=$(echo "$out" | sed -nE 's/.* ([0-9]+) skipped.*/\1/p')
  flag=""; [ "${f:-0}" -gt 0 ] && { flag=" <== FAIL"; fail_total=$((fail_total+f)); }
  printf "op %-3s : passed=%-5s failed=%-4s skipped=%-4s%s\n" "$op" "$p" "$f" "$s" "$flag"
done
echo "TOTAL FAILURES: $fail_total"
echo DONE
