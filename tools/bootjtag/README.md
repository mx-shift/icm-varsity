# bootjtag — the MultiBoot boot manager over JTAG

`bootjtag` reads and drives the Spartan-6 boot manager through **J1**, on the
bench: no PCjr needed. It talks to the configuration logic (CFG_IN / CFG_OUT,
JPROGRAM) and to the design's USER1 diagnostics register (`rtl/jtag_dbg.v`).
See `docs/multiboot.md` for the boot manager itself.

## Hook-up

J1 (6-pin):

| J1 | signal | FPGA pin |
|---|---|---|
| 1 | +3V3 (VREF for the cable) | — |
| 2 | TDI | P110 |
| 3 | TCK | P109 |
| 4 | TMS | P107 |
| 5 | TDO | P106 |
| 6 | GND | — |

The default adapter is a DLP-2232M module (`dlp-2232m.cfg` has the module
pins). Any adapter OpenOCD drives works with `--config FILE` (repeatable).
Needs `openocd` on the PATH.

## Commands

```
bootjtag.py status                 configuration registers + USER1 diagnostics
bootjtag.py status --hex dbg=...   decode a sim dump (DUMP_DBG=1 sim/obj_dir_icap/icap_test)
bootjtag.py jprogram               reconfigure from flash 0x000000, like power-on
bootjtag.py iprog ADDR [--g5 N] [--mode M] [--op OP] [--fallback-op OP]
                                   IPROG to flash ADDR (hex) with GENERAL5 = N
bootjtag.py imgid BUILD_DIR        which image is running (BUILD_DIR holds
                                   recovery.bit and update.bit)
```

**status** reads `STAT`, `BOOTSTS` and `GENERAL1-5`, then the USER1 register:
the boot manager's state and decision, the ICAP values it read and the read
cycle they came on, the slot probe's bytes per attempt, and the flash status /
JEDEC ID after a failed first attempt. `GENERAL1-4` show whether the boot
manager issued an IPROG since power-on: the bitstreams don't write them and
they read 0 after POR (`GENERAL2` 0x0300). After an IPROG, `GENERAL4` =
`0x0300` and `GENERAL2[7:0]:GENERAL1` hold the target address (`GENERAL2`'s
opcode byte does not always read back as written). `BOOTSTS` is not updated
after a successful IPROG (UG380).

**jprogram** and **iprog** run boot scenarios. `iprog` sends the UG380 Table
7-1 sequence: `GENERAL1/2` = the target with the SPI read opcode (0x03),
`GENERAL3/4` = fallback 0x000000, `GENERAL5` = N, optionally `MODE_REG`, then
`CMD` = IPROG. Both then stay off the configuration port for 6 s and wait for
DONE, so `status` can run right after:

```
bootjtag.py iprog 0 --g5 1       recovery with an attempt "in flight" (must stay)
bootjtag.py iprog 0 --g5 0xFF    as after REBOOT RECOVERY (must stay)
bootjtag.py iprog 0              recovery with GENERAL5 = 0 (jumps when the
                                 update slot is valid)
```

**imgid** reads every configuration frame back and compares it with the
frames of both `.bit` files; the count of non-constant frames that match only
one image names it. Readback disturbs block RAM (the microcode ROM):
power-cycle the board afterwards.

## Configuration-port rules

- Every access ends with a DESYNC (`30A1 000D`). Without it the config logic
  stays synced, the next access's sync word is taken as packet data, and
  reads return the `0x2000` NOOP. `STAT` needs a 2-word read (`0x2902`).
- Don't touch the port while the device configures or the boot manager runs:
  a CFG_IN access during configuration makes JTAG the configuration source
  (DONE Low, INIT_B High, waiting for a JTAG bitstream), and one that landed
  among the boot manager's ICAP packets corrupted a register write.

## Self-test

```sh
python3 tools/bootjtag/test_bootjtag.py
```

runs the commands against a recording fake link (no hardware).
