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
| 2 | `0x04` | **extension prefix** — `0F` is a 2-byte opcode prefix (CPUID / RDMSR / WRMSR) instead of `POP CS` |
| 3–6 | — | reserved |
| 7 | `0x80` | write mode of the `0xFFFF0` path: 0 = load the byte, 1 = OR bits 6–0 in |

`0xFFFF0` is the CPU reset vector (`F000:FFF0`) in ROM space: the BIU snoops the
write cycle and latches the byte; on a stock PC/PCjr the write lands harmlessly
on ROM and does nothing.

The `0xFFFF0` snoop path is **write-only**: it can't report the current state.
A byte with bit 7 clear replaces the whole register; with bit 7 set, bits 6–0
are ORed in (so `0x84` turns the extension prefix on and leaves the fast bits
alone). The accelerator also exposes the register through **RDMSR/WRMSR**
(`0F 32` / `0F 30`, under the extension prefix), giving a read-back. RDMSR/WRMSR
use the x86 MSR ABI adapted to 16-bit: `CX` = MSR index, `DX:AX` = value; index
`0` is the feature register. An index with no MSR behind it reads as 0 and
ignores writes.

## Usage

```
VARSITY                 show help
VARSITY FAST [ON]       fast clock + fast SRAM
VARSITY FAST OFF        compatible 8088-timed mode
VARSITY FAST CLK        fast clock only
VARSITY FAST SRAM       fast SRAM only
VARSITY EXT ON|OFF      leave the 0F extension prefix (bit 2) on or off for other programs
VARSITY VER | ID        print model name + gateware version (via CPUID)
VARSITY MSR N [V]       read MSR N (RDMSR), or write V to it (WRMSR); N, V hex
VARSITY REBOOT RECOVERY|UPDATE  warm-reboot into the recovery/update image
VARSITY SET NN          write raw feature byte NN (hex; via the 0xFFFF0 snoop; NN >= 80: OR mode)
VARSITY ? | HELP        help
```

Every command except `SET` uses `0F`-prefixed instructions, and each one
handles the prefix itself; **no command needs `EXT ON` first**. It checks
whether the prefix is on, using a probe that is harmless either way (with the
prefix off, or on stock hardware, `0F` is `POP CS`). If it is off, the command
turns it on with an OR-mode write (`0x84`). It then reads the register back,
checks the CPUID vendor, does its work, and writes back exactly what it found.
So the prefix and the fast bits end as they were, except where the command is
meant to change them (`FAST`, `EXT`, `MSR` writes). On a machine without the
accelerator, each command stops with "accelerator not detected".

`REBOOT` writes the boot-control MSR (index 1), which triggers a Spartan-6
warm reconfiguration (the PCjr resets like a power cycle) into the recovery
(`0x000000`) or update (`0x400000`) flash slot — see `docs/multiboot.md`. It
does not return on the accelerator.

Put `VARSITY FAST ON` in `AUTOEXEC.BAT`, or run it by hand.

`VARSITY VER` issues `CPUID` (`0F A2`), checks the `SeeICM` vendor signature,
and prints the model name and the build-stamped git version. CPUID uses Turbo
C's `__emit__(0x0F, 0xA2)` + pseudo-registers (no TASM needed).

The prefix probe, the OR-mode enable and the restore are checked against the
CPU core in `sim/build_ext_test.sh`, from every starting state of the prefix
and fast bits.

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
