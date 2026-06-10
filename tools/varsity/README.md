# VARSITY — ICM Varsity control utility

`VARSITY.EXE` is the DOS control utility for the accelerator, built as a set
of subcommands.

## Hardware interface

Every subcommand ultimately writes the accelerator's 8-bit feature register
(`feature_reg`), which the bus-interface unit latches from a **byte memory
write to physical address `0xFFFF0`** (`rtl/biu_min.v`):

| bit | mask | meaning |
|-----|------|---------|
| 0 | `0x01` | **fast clock** — removes the 8088-timing clock stretch (full FPGA speed) |
| 1 | `0x02` | **fast SRAM** — posted-write fast SRAM controller |
| 2–7 | — | reserved |

`0xFFFF0` is the CPU reset vector (`F000:FFF0`) in ROM space: the BIU snoops the
write cycle and latches the byte; on a stock PC/PCjr the write lands harmlessly
on ROM and does nothing.

The register is **write-only** — no hardware read-back — so the tool sets bits
but cannot report the current state, and a subcommand writes the *whole*
register. Once independent features exist, a read-back path would let each
subcommand read-modify-write without clobbering the others.

## Usage

```
VARSITY                 show help
VARSITY FAST [ON]       fast clock + fast SRAM      (writes 0x03)
VARSITY FAST OFF        compatible 8088-timed mode  (writes 0x00)
VARSITY FAST CLK        fast clock only             (writes 0x01)
VARSITY FAST SRAM       fast SRAM only              (writes 0x02)
VARSITY SET NN          write raw feature byte NN (hex; accepts 0xNN / =NN)
VARSITY ? | HELP        help
```

Put `VARSITY FAST ON` in `AUTOEXEC.BAT`, or run it by hand.

## Adding a feature

1. Define the bit(s) in `varsity.c` (`FEAT_*`).
2. Add a `cmd_<name>()` handler and one line in `main()`'s dispatch.
3. Add the subcommand to `usage()` and this README.

## Building

Turbo C++ 3.0, small model, in a DOS environment with Turbo C on the path:

```
tcc -ms varsity.c        (or run BUILD.BAT)
```

On a modern host, `build_dos.sh` runs the same compile under DOSBox-X and
copies `VARSITY.EXE` back: `TC_DIR=/path/to/TC bash tools/varsity/build_dos.sh`,
with `TC_DIR` the Turbo C++ 3.0 directory holding `BIN/TCC.EXE`.
`VARSITY.EXE`/`*.OBJ` are git-ignored; rebuild from source.
