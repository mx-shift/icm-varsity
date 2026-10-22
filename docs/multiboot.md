# MultiBoot and field updates (Spartan-6, W25Q128JV)

The 16 MB configuration flash holds two full bitstreams. The **update** image
runs by default; the immutable **recovery** image is the fallback and carries
the boot manager. `VARSITY UPDATE` rewrites the update slot from DOS through
the in-fabric SPI flash engine (`DOWNLOAD MICROCODE`), and `ICAP_SPARTAN6`
warm-reboots between the two.

## Flash map (W25Q128JV, 16 MB, 24-bit addressable)

| addr | image |
|---|---|
| `0x000000` | **recovery** — immutable factory image; the fallback, and the boot manager |
| `0x400000` | **update** — the field-updatable slot, written by `VARSITY UPDATE` |
| `0x800000+` | unused |

Both images read the flash as SPI x1 with the READ opcode (`0x03`) in
GENERAL2/4, as in Xilinx's MultiBoot header (XTP038).

## Boot policy: update by default, recovery as the fallback

Plain bitstream `next_config_reboot` can't do this safely (a deliberate
`REBOOT RECOVERY` would bounce straight back to update, and a *valid-but-buggy*
update — loads fine, hangs — is never escaped). So **recovery carries a
boot-manager FSM** (`rtl/icap_reboot.v`) in fabric and uses `GENERAL5` (the
config scratchpad register: survives a soft IPROG reboot, cleared by POR) as a
**boot-attempt counter that also proves each image's fabric actually ran**:

```
GENERAL5 == 0          update healthy (cleared by update's fabric on bring-up)
GENERAL5 >= MAX_TRIES  stay in recovery (an attempt already made, or the
                       REBOOT RECOVERY sentinel 0xFF)
```

`MAX_TRIES` = 1: one attempt per power-up; if the update didn't clear
`GENERAL5`, the next recovery start stays. The slot identity (recovery vs
update) is a build-time define (`UPDATE_IMAGE`), so the boot manager only
auto-jumps in the recovery image.

- **Recovery power-up**: wait for the **slot probe** (`rtl/slot_probe.v`:
  right after reset it READs the first 64 bytes at `0x400000` through the SPI
  engine and looks for the sync word `AA 99 55 66`, up to 3 attempts ~1 ms
  apart), *then* read `GENERAL5` and `BOOTSTS`. Stay in recovery (run as the
  accelerator) if the slot has no sync word, if `GENERAL5 >= MAX_TRIES`, or if
  `BOOTSTS` reports a failed configuration. Else write `GENERAL5+1` and IPROG
  to the update slot.
- **Update power-up**: once the slot probe is done, write `GENERAL5 = 0`
  (proves the update fabric started, not just that the bitstream loaded).
- **`REBOOT UPDATE`** (`WRMSR` index 1, `AX[0]` = 1): write `GENERAL5 = 1` and
  IPROG to `0x400000`.
- **`REBOOT RECOVERY`** (`AX[0]` = 0): write the sentinel and IPROG to
  `0x000000`; recovery reads `>= MAX_TRIES` and stays.
- **A jump into an image that does not configure** (CRC error, erased slot)
  falls back to recovery, which finds `GENERAL5` = 1 and stays.

### What the board requires

- **Every IPROG writes `MODE_REG` = `0x2100`** (NEW_MODE=1, SPI x1,
  BOOTMODE=001) before the IPROG command, as Xilinx's MultiBoot header does
  (XTP038; UG380 Table 5-38: NEW_MODE "required for MultiBoot and Fallback").
  Without it the jump itself works, but a jump into an image that does not
  configure never falls back: on the board a CRC error (one flipped bit) or an
  erased target halted the device (DONE and INIT_B Low, `STAT` 0x8304/8305,
  GENERAL2 reading `E8xx` -- the config logic retrying with the DataFlash
  opcode) at every power-up.
- **Bitgen must not write the GENERAL registers.** By default every bitstream
  writes `GENERAL1-5 = 0` while loading, which wipes the counter on each IPROG.
  Both images are built with `-g next_config_register_write:Disable`.
- **No ICAP access while the slot probe runs**, in either image. An update
  image that cleared `GENERAL5` at the same moment as its probe lost the write
  (`GENERAL5` stayed 1).
- **The power-on reset must exist in the netlist.** `fpga_config_done` holds
  the core in reset until `prescaler[26]` (~0.6 s). It is only ever set, so
  without an explicit `= 1'b0` XST makes it a constant 1 and trims the reset
  away. The core, and the slot probe with it, then start the moment
  configuration ends, while the configuration logic is still clocking CCLK
  through the last start-up cycles: two CCLK pulses arrive on the SCK pin after
  CS# falls, the flash decodes `00` instead of `03`, and the first read comes
  back all zeros.
- **`BOOTSTS` does not record a failed MultiBoot attempt**: after a fallback
  it still reads `0x0001` (as OHWR's Spartan-6 MultiBoot notes say). The
  `GENERAL5` counter is what tells recovery an attempt failed; the `BOOTSTS`
  check is a second line.
- **After a fallback, every warm reboot goes to recovery until a power-cycle.**
  UG380: a successful fallback keeps the strike count, and "a subsequent soft
  reboot uses the address stored in GENERAL3,4 (the golden image)"; only
  PROGRAM_B or a power-cycle clears it. On the board, after a fallback (IPROG
  into erased flash), recovery's own jump to a good update image came straight
  back to recovery; the same jump without a prior fallback reached update.
  So from recovery, `VARSITY UPDATE` asks for a power-cycle instead of
  rebooting, and `VARSITY REBOOT UPDATE` says so and waits for a key.
- **ICAP register reads**: BUSY is High from the switch to read and goes Low
  for exactly one cycle with the word on O, on the 3rd or 4th read cycle from
  boot to boot. The word is taken on the first BUSY-Low cycle after BUSY was
  seen High, with O and BUSY sampled on the falling edge (the fabric-divided
  ICAP clock isn't timed against them). A read that never completes counts as
  `FFFF` (stay).

## ICAP_SPARTAN6 specifics (UG380)

Interface: `I[15:0]`, `O[15:0]`, `CLK`, `CE` (active-Low enable), `WRITE`
(0=write, 1=read), `BUSY`. Max ~20 MHz → driven from a core/8 BUFG-divided
clock.

**Data ordering:** `I`/`O` use SelectMAP ordering — *bits within each byte are
reversed* (UG380 Table 2-4/2-5; e.g. 0xAB ↔ 0xD5). `icap_swap()` applies the
per-byte reversal; it's an involution, so the same function un-swaps read data.

**Type-1 packet header** (UG380 Table 5-24): `[15:13]=001` type, `[12:11]` op
(`01`=read, `10`=write), `[10:5]` register address, `[4:0]` word count.

General registers: GENERAL1=`0x13`, GENERAL2=`0x14`, GENERAL3=`0x15`,
GENERAL4=`0x16`, **GENERAL5=`0x17`**; BOOTSTS=`0x20` (read only).
- GENERAL1/2 = MultiBoot (update) address; GENERAL3/4 = fallback (recovery);
  high byte of GENERAL2/4 = SPI read opcode, low byte = addr[23:16].
- write GENERAL5 header = `0x32E1`; **read GENERAL5 header = `0x2AE1`**; read
  BOOTSTS header = `0x2C01`.

**IPROG sequence** (UG380 Table 7-1, plus the GENERAL5 and MODE_REG writes),
each word `icap_swap`'d:
`FFFF, AA99, 5566, 3261, <MB[15:0]>, 3281, <{op,MB[23:16]}>, 32A1, <RC[15:0]>,
32C1, <{op,RC[23:16]}>, 32E1, <GENERAL5>, 3301, 2100, 30A1, 000E (IPROG), 2000`.

**Register read** (UG380 Configuration Register Read Procedure): `FFFF, FFFF,
AA99, 5566, 2000, <read header>, 2000, 2000, 2000, 2000, <READ: WRITE=1,
capture O[15:0]>, 30A1, 000D (DESYNC), 2000`.

**IPROG command = `0x000E`** (CMD value `01110`). DESYNC = `0x000D`.

## Build flow

`scripts/build.sh` builds **both** images (recovery, and update with
`-define UPDATE_IMAGE` ⇒ `IS_RECOVERY=0`) through the full ISE flow, then
`promgen -spi` merges them (recovery @ `0x0`, update @ `0x400000`) into two
flashable outputs:
- `build/icm_varsity.mcs` — Intel hex, for **iMPACT / JTAG**.
- `build/icm_varsity.bin` — raw **16 MB** image, `0xFF`-padded, for
  **flashrom** / any in-system SPI writer.

Both images get `golden_config_addr:0x000000` and
`next_config_register_write:Disable`, and RESET_ON_ERROR through the "Retry
Configuration if CRC Error Occurs" project property (`-g Reset_on_err` in the
options string is overridden by ISE's own default), so a configuration error
falls back to recovery. The recovery↔update auto-jump is done in fabric, not
`next_config_reboot`. `ICM_IMAGE=recovery|update bash scripts/build.sh` builds
just one.

**The `.bin` must be exactly the device size** (W25Q128JV = `16777216` bytes) —
flashrom rejects anything else, and unused space is `0xFF` so it can skip
unchanged sectors. `promgen -p bin` is *not* used: it truncates to the last data
byte. Instead the `.mcs` is converted with
`objcopy -I ihex -O binary --pad-to 16777216 --gap-fill 0xFF` (its ihex reader
handles the extended-address records). Flash with e.g.
`flashrom -p <programmer> -c W25Q128.V -w build/icm_varsity.bin`.

`tools/varsity/vupack.py` packages the update image's `.bit` as a `.VUP` for
`VARSITY UPDATE` (see `tools/varsity/README.md`).

## DOWNLOAD MICROCODE — in-fabric SPI flash engine

`rtl/spi_flash.v` is a byte-level SPI master (mode 0, MSB first, SCK = core/32
≈ 3.4 MHz) that lets software erase/program/read the **config flash at run
time**, so the update slot (`0x400000`) can be rewritten in the field.

On Spartan-6 the four config-flash pins are **dual-purpose**: after
configuration `CCLK`, `CSO_B`, `MOSI` and `DIN` become ordinary user I/O
(UG380: "CCLK … after configuration, it is a user pin unless PERSIST is used").
The engine bit-bangs all four directly — no `STARTUP_SPARTAN6` (which has no
`USRCCLKO` on Spartan-6 anyway). UCF: `CCLK`=P70, `CSO_B`=P38 (CS#), `MOSI`=P64
(DI), `DIN`=P65 (DO).

**Software ABI** (on the MSR path — needs the extension prefix enabled):

| op | index (CX) | sub-op | effect |
|---|---|---|---|
| `WRMSR` | 2 | 4 | drive CS# = `AX[0]` (0 = assert) — frames a transaction |
| `WRMSR` | 3 | 5 | shift one byte: `AX[7:0]` out (MOSI), one in (MISO) |
| `RDMSR` | 3 | 6 | `AX[15]` = SPI busy, `AX[7:0]` = last byte shifted in |

Software builds any flash command from these (WREN `06`, sector-erase `20`,
page-program `02`, read `03`, status `05`, JEDEC ID `9F`). `VARSITY FLASH
ID|STATUS|CORRUPT` drives it; `CORRUPT` sector-erases `0x400000` to wipe the
update image's sync word, so on the next power-up the slot probe sees no sync
word and recovery stays.

## Field update (VARSITY UPDATE)

`VARSITY UPDATE` writes a `.VUP` into the update slot from DOS: the file is
decompressed and CRC-checked before anything is erased, then the slot is
erased, programmed, and each page read back as it is written; recovery is
never touched. The first page (the sync word) is committed **last**, so an
update cut short leaves a slot the probe rejects. On the PCjr with JRCONFIG
and fast mode: read file 7.6 s, decompress+check 29.5 s, erase 2.4 s,
write+verify 11.0 s.

## Telling the images apart

- **CPUID leaf 1 CX** = `"UP"` (0x5055) in the update image, `"RE"` (0x4552)
  in recovery; `VARSITY VER` prints `Image: update|recovery`.
- **LEDs**: recovery sweeps one light end to end; update moves a mirrored pair
  from the ends to the middle and back.

## Verification

- **Sims** (Verilator):
  - `sim/build_flash_test.sh` reads the JEDEC ID (`EF 40 18`) through the
    whole WRMSR/RDMSR → `spi_flash` → behavioural-flash chain.
  - `sim/build_icap_test.sh` runs `icap_reboot.v` against a behavioural ICAP
    (`sim/icap_models.v`: packet parser, the board's BUSY/read timing as a
    one-cycle BUSY-Low pulse at a `+rd_lat` latency, GENERAL5/BOOTSTS/MODE_REG)
    over 21 scenarios (counter, sentinel, BOOTSTS failure, slot present/absent,
    probe arriving late, REBOOT, update clear, read latencies 1-4, a read that
    never completes), checking that neither image touches ICAP before the
    probe result and that every IPROG writes `MODE_REG` = `0x2100`.
  - `sim/build_probe_test.sh` checks `slot_probe.v` against the flash model
    (sync word present, absent, at an offset, past the 64 bytes, and reads
    that return zeros on the first one, two or three attempts).
  - `sim/build_spiloop_test.sh` runs VARSITY's flash page loops on the core
    against the flash model.
  - `tools/varsity/test_vupd.c` runs the update writer on the host against a
    W25Q128 model, including power cuts mid-write.
- **On the board** (bench jig, `tools/bootjtag`):
  with a good slot, JPROGRAM and IPROG with `GENERAL5` = 0 jump to update,
  which clears `GENERAL5`; `GENERAL5` = 1, 2 or `0xFF` stays in recovery; an
  erased slot stays (no sync word); a slot with one flipped bit makes recovery
  jump, the configuration fail and fall back, and recovery stay (`GENERAL5` =
  1). Readback (`bootjtag.py imgid`) confirmed the running image.
- **On the PCjr**: `VARSITY UPDATE` from the boot floppy wrote the update slot
  (read back on the jig afterwards: byte-for-byte the build's update image),
  and the board boots it.

## Reading the board over JTAG

On the bench jig, no PCjr needed, with `tools/bootjtag` (see its README):

- `bootjtag.py status` reads `STAT`, `BOOTSTS` and `GENERAL1-5`
  through CFG_IN/CFG_OUT (UG380 Table 6-5) and the design's USER1 diagnostics
  register (`rtl/jtag_dbg.v`: boot-manager state and decision, the ICAP values
  it read and the read cycle they came on, the probe's bytes per attempt, and
  the flash status / JEDEC ID after a failed first attempt). Every config
  access must end with a DESYNC (`30A1 000D`); without it the next access's
  sync word is taken as packet data and reads return the `0x2000` NOOP. `STAT`
  needs a 2-word read (`0x2902`).
- `GENERAL1-4` show whether the boot manager issued an IPROG since power-on:
  the bitstreams don't write them and they read 0 after POR (`GENERAL2`
  0x0300). After an IPROG, `GENERAL4` = `0x0300` and `GENERAL2[7:0]:GENERAL1`
  hold the target address (`GENERAL2`'s opcode byte does not always read back
  as written). `BOOTSTS` is not updated after a successful IPROG (UG380).
- `bootjtag.py jprogram` (reconfigure from flash, like power-on) and
  `bootjtag.py iprog ADDR --g5 N [--mode]` run boot scenarios. They stay
  off the configuration port for 6 s afterwards: a CFG_IN access during
  configuration makes JTAG the configuration source, and one that lands among
  the boot manager's ICAP packets corrupted a register write.
- `bootjtag.py imgid BUILD_DIR` identifies the running image by full
  configuration readback against both `.bit` files. Readback disturbs block
  RAM (the microcode ROM): power-cycle afterwards.
- The USER1 register's TCK goes through a BUFG with a period constraint. On
  local routing (8 ns skew across a 1344-flop chain) the shift chain broke
  hold and dropped bits.
