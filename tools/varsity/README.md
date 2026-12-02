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
VARSITY FLASH ID|STATUS|CORRUPT  config flash via SPI (CORRUPT erases the update slot's first 4 KB)
VARSITY UPDATE [file] [/Y]      write a new update image from a .VUP file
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
and prints the model name, the build-stamped git version and which flash image
is running. CPUID, RDMSR and WRMSR are emitted as raw bytes (`#pragma aux`
under OpenWatcom, `__emit__` + pseudo-registers under Turbo C), so no
assembler that knows them is needed.

The prefix probe, the OR-mode enable and the restore are checked against the
CPU core in `sim/build_ext_test.sh`, from every starting state of the prefix
and fast bits.

## Adding a feature

1. Define the bit(s) in `varsity.c` (`FEAT_*`).
2. Add a `cmd_<name>()` handler and one line in `main()`'s dispatch.
3. Add the subcommand to `usage()` and this README.

## Building

Released `VARSITY.EXE`s are built by CI with **OpenWatcom 2.0** (open source,
cross-compiles on Linux): small model, 8086 instructions only.

```
WATCOM=/path/to/openwatcom bash tools/varsity/build_watcom.sh
```

`WATCOM` is the OpenWatcom directory (the one holding `h/` and `binl64/`;
e.g. `ow-snapshot.tar.xz` from the open-watcom-v2 GitHub releases, unpacked).
The flags are `wcl -bt=dos -ms -0 -os -s -wx`.

The same source also builds with **Turbo C++ 3.0**, small model, in a DOS
environment with Turbo C on the path:

```
tcc -ms varsity.c        (or run BUILD.BAT)
```

On a modern host, `build_dos.sh` runs that compile under DOSBox-X and copies
`VARSITY.EXE` back: `TC_DIR=/path/to/TC bash tools/varsity/build_dos.sh`,
with `TC_DIR` the Turbo C++ 3.0 directory holding `BIN/TCC.EXE`.
`VARSITY.EXE`/`*.OBJ` are git-ignored; rebuild from source.

`test_host.sh` runs the update path on the host: it packs an update `.bit`
(a synthetic one by default, or the one given) with `vupack.py` and runs
`test_vupd.c` (`vupd.h` against a W25Q128 model).

## Field update: `VARSITY UPDATE`

Writes a new **update** image into the config flash from DOS, without JTAG:

```
VARSITY UPDATE              (uses UPDATE.VUP in the current directory)
VARSITY UPDATE A:NEW.VUP /Y (no prompts; reboots into it when done)
```

1. The whole file is decompressed and CRC-checked **before anything is
   erased**. A damaged or truncated copy, or a file for the wrong slot or
   part, is refused and the flash is left alone.
2. The tool checks that this is the accelerator (CPUID) and that the flash
   is the W25Q128 (JEDEC `EF 40 18`), with no block protection set.
3. It erases the update slot (0x400000, six 64 KB blocks), then programs it
   in 256-byte pages, reading each page back and comparing before moving on.

The file is decompressed once and kept in memory (341 KB), and re-read to
check the copy before anything is erased, so the floppy is read only once.
That needs DOS to use the accelerator's memory: the PCjr's DOS only sees
128 KB without a driver such as `JRCONFIG.SYS` in `CONFIG.SYS`. Without
enough free memory, or if that in-memory copy fails its check, it streams from
the file instead, which means one more read of the floppy while writing.
4. Run from the update image, it offers to reboot straight into the new one.
   Run from recovery, it asks for a power-cycle instead: after a failed update
   boot the FPGA only warm-reboots into recovery until the power is cycled
   (UG380, Fallback MultiBoot), and a power-cycle always works.
5. It prints how long the check, erase and write+verify took.

Only the update slot is ever written. The recovery image at 0x000000 is never
touched, and the page holding the new bitstream's sync word is written **last**,
after everything else is in and verified. Recovery's boot manager reads the
update slot before jumping to it (`rtl/slot_probe.v`), and stays put if there
is no sync word. So an update interrupted at any point (power cut, crash)
leaves a board that boots straight into recovery. Run `UPDATE` again from
there. A slot that has a sync word but doesn't configure (damaged contents) is
caught by MultiBoot fallback: the jump fails, the FPGA falls back to recovery,
and recovery stays. See `docs/multiboot.md`.

**Making the .VUP**, on the host after a build:

```sh
tools/varsity/vupack.py build/ise/update.bit build/UPDATE.VUP \
    --check-mcs-bin build/ise/icm_varsity.bin
```

`vupack.py` takes the *update* image (`update.bit`, built with
`UPDATE_IMAGE`). `--check-mcs-bin` refuses anything that isn't byte-identical
to the update slot of the merged flash image, which catches `recovery.bit`
passed by mistake. The data is LZSS-compressed, 341 KB down to about 86 KB,
so it fits on the boot floppy:

```sh
FLOPPY_ADD="build/UPDATE.VUP" tools/varsity/make_floppy.sh DOS_DISK1.img [DOS_DISK2.img]
```

The update core (`vupd.h`) is shared with a host test, `test_vupd.c`, which
runs it against a W25Q128 model: NOR program semantics, page wrap, WEL/WIP,
block protection and a stuck bit. The test checks the slot contents, that
recovery is untouched, and that bad files are rejected before any erase.
