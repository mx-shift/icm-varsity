# MultiBoot and field updates (Spartan-6, W25Q128JV)

The 16 MB configuration flash holds two full bitstreams: an immutable
**recovery** image and a field-updatable **update** image. Software
warm-reboots between them through `ICAP_SPARTAN6` (`VARSITY REBOOT`, the
boot-control MSR), and a jump into an image that does not configure falls
back to recovery.

## Flash map (W25Q128JV, 16 MB, 24-bit addressable)

| addr | image |
|---|---|
| `0x000000` | **recovery** — immutable factory image; the fallback |
| `0x400000` | **update** — the field-updatable slot |
| `0x800000+` | unused |

Both images read the flash as SPI x1 with the READ opcode (`0x03`) in
GENERAL2/4, as in Xilinx's MultiBoot header (XTP038).

## Warm reboot

`rtl/icap_reboot.v` clocks the IPROG sequence (below) into `ICAP_SPARTAN6` on
a software request: `WRMSR` index 1 with `AX[0]` = 0 reboots into recovery,
1 into update. The sequence writes the target address to GENERAL1/2 and the
recovery address to GENERAL3/4 as the fallback.

**Every IPROG writes `MODE_REG` = `0x2100`** (NEW_MODE=1, SPI x1,
BOOTMODE=001) before the IPROG command, as Xilinx's MultiBoot header does
(XTP038; UG380 Table 5-38: NEW_MODE "required for MultiBoot and Fallback").
Without it the jump itself works, but a jump into an image that does not
configure never falls back: the device halts (DONE and INIT_B Low).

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
GENERAL4=`0x16`.
- GENERAL1/2 = MultiBoot (target) address; GENERAL3/4 = fallback (recovery);
  high byte of GENERAL2/4 = SPI read opcode, low byte = addr[23:16].

**IPROG sequence** (UG380 Table 7-1, plus the MODE_REG write), each word
`icap_swap`'d:
`FFFF, AA99, 5566, 3261, <MB[15:0]>, 3281, <{op,MB[23:16]}>, 32A1, <RC[15:0]>,
32C1, <{op,RC[23:16]}>, 3301, 2100, 30A1, 000E (IPROG), 2000`.

**IPROG command = `0x000E`** (CMD value `01110`).
