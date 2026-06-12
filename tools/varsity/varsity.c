/*
 * VARSITY.C -- control utility for the ICM Varsity
 *
 * Dispatches feature subcommands. Each one ultimately writes the 8-bit
 * feature register via a byte memory WRITE to physical address
 * 0xFFFF0, which the accelerator's bus-interface unit snoops
 * (rtl/biu_min.v):
 *
 *     bit 0  FAST CLOCK - full FPGA-speed core (no 8088 clock stretch)
 *     bit 1  FAST SRAM  - posted-write fast SRAM controller
 *     bit 2  EXT PREFIX - 0F becomes a 2-byte opcode prefix (CPUID / RDMSR / WRMSR)
 *     bit 3-7           - reserved
 *
 * 0xFFFF0 is the CPU reset vector (F000:FFF0) in ROM space: the BIU snoops
 * the write cycle and latches the byte; on a stock PC/PCjr the write lands
 * harmlessly on ROM. That snoop path is WRITE-ONLY; bit 7 of the byte picks
 * its mode: 0 = load the byte, 1 = OR bits 6:0 in. The accelerator also
 * exposes the register through RDMSR/WRMSR (0F 32 / 0F 30, under the
 * extension prefix), which gives a read-back. (RDMSR/WRMSR require the prefix;
 * 0F is POP CS otherwise. ABI: CX = MSR index, DX:AX = value, index 0 = the
 * feature register; an index with no MSR behind it reads as 0 and ignores
 * writes.)
 *
 * Every command that needs the prefix turns it on itself with an OR-mode write
 * (0x84: the fast bits are untouched), reads the register, does its work, and
 * writes back exactly what it found -- so no command needs EXT ON first, and
 * none changes the fast bits or the prefix behind the user's back.
 *
 * Usage:
 *   VARSITY                 show help
 *   VARSITY FAST [ON]       fast clock + fast SRAM
 *   VARSITY FAST OFF        compatible 8088-timed mode
 *   VARSITY FAST CLK        fast clock only
 *   VARSITY FAST SRAM       fast SRAM only
 *   VARSITY EXT ON|OFF      leave the extension prefix on / off for other programs
 *   VARSITY VER | ID        model name + gateware version (via CPUID)
 *   VARSITY MSR N [V]       read MSR N (RDMSR), or write V to it (WRMSR)
 *   VARSITY REBOOT REC|UPD  warm-reboot into the recovery/update image
 *   VARSITY SET NN          write raw feature byte NN (hex, 0xFFFF0 snoop)
 *   VARSITY ? | HELP        show help
 *
 * Build (Turbo C++ 3.0, small model):  tcc -ms varsity.c
 *
 * Copyright (c) 2026 Interim Computer Museum.
 * SPDX-License-Identifier: MIT
 */

#include <stdio.h>
#include <dos.h>
#include <string.h>
#include <ctype.h>

#define FEATURE_SEG    0xF000u
#define FEATURE_OFF    0xFFF0u        /* F000:FFF0 = physical 0xFFFF0 */

#define FEAT_FASTCLK    0x01
#define FEAT_FASTSRAM   0x02
#define FEAT_EXTPREFIX  0x04          /* 0F becomes a 2-byte opcode prefix (CPUID) */
#define FEAT_FASTBOTH   (FEAT_FASTCLK | FEAT_FASTSRAM)
#define FEAT_SETBITS    0x80          /* 0xFFFF0 write mode: OR bits 6:0 in */

static void usage(void)
{
    printf("VARSITY - ICM Varsity control\n\n");
    printf("  VARSITY FAST [ON]   enable fast mode (fast clock + fast SRAM)\n");
    printf("  VARSITY FAST OFF    return to compatible (8088-timed) mode\n");
    printf("  VARSITY FAST CLK    fast clock only\n");
    printf("  VARSITY FAST SRAM   fast SRAM only\n");
    printf("  VARSITY EXT ON|OFF  leave the 0F extension prefix on/off for other programs\n");
    printf("  VARSITY VER         show model name + gateware version (via CPUID)\n");
    printf("  VARSITY MSR N [V]   read MSR N (RDMSR), or write V to it (WRMSR); hex\n");
    printf("  VARSITY REBOOT RECOVERY|UPDATE  warm-reboot into the recovery/update image\n");
    printf("  VARSITY SET NN      write raw feature byte NN (hex, via 0xFFFF0 snoop)\n");
    printf("  VARSITY ?           this help\n\n");
    printf("Commands leave fast mode and the prefix as they found them, except\n");
    printf("FAST, EXT, MSR writes and SET. Without the accelerator they stop with\n");
    printf("a message.\n");
}

/* Copy s into d (size n) upper-cased and NUL-terminated. */
static void upcase(char *d, const char *s, int n)
{
    int i;
    for (i = 0; i < n - 1 && s[i] != '\0'; i++) d[i] = (char) toupper(s[i]);
    d[i] = '\0';
}

static int parse_hex_byte(const char *s, unsigned char *out)
{
    unsigned int v = 0;
    int n = 0;
    char c;
    int d;

    if (s[0] == '=') s++;
    else if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;

    while ((c = *s++) != '\0') {
        if (c >= '0' && c <= '9') {
            d = c - '0';
        } else {
            c = (char) toupper(c);
            if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
            else return 0;
        }
        v = (v << 4) | (unsigned int) d;
        if (++n > 2) return 0;
    }
    if (n == 0) return 0;
    *out = (unsigned char) v;
    return 1;
}

/* Parse 1..maxdig hex digits (optional "0x") into *out. */
static int parse_hex(const char *s, int maxdig, unsigned long *out)
{
    unsigned long v = 0;
    int n = 0;
    char c;
    int d;

    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;

    while ((c = *s++) != '\0') {
        if (c >= '0' && c <= '9') {
            d = c - '0';
        } else {
            c = (char) toupper(c);
            if (c >= 'A' && c <= 'F') d = c - 'A' + 10;
            else return 0;
        }
        v = (v << 4) | (unsigned long) d;
        if (++n > maxdig) return 0;
    }
    if (n == 0) return 0;
    *out = v;
    return 1;
}

/* Print the human-readable bit names of a feature byte (no newline). */
static void describe(unsigned char val)
{
    int first = 1;
    if (val & FEAT_FASTCLK)   { printf("fast-clock");                          first = 0; }
    if (val & FEAT_FASTSRAM)  { printf(first ? "fast-sram"   : " fast-sram");  first = 0; }
    if (val & FEAT_EXTPREFIX) { printf(first ? "ext-prefix"  : " ext-prefix"); first = 0; }
    if (first) printf("compatible");
}

/* Write the feature byte via the 0xFFFF0 snoop path and report what it means.
   This is the write-only path (no read-back); a byte with bit 7 clear replaces
   the whole register, one with bit 7 set ORs bits 6:0 in. */
static void apply(unsigned char val)
{
    unsigned char far *p = (unsigned char far *) MK_FP(FEATURE_SEG, FEATURE_OFF);

    *p = val;

    printf("feature <- 0x%02X  [", val);
    describe(val);
    printf("]\n");
}

/* CPUID (0F A2): AX selects the leaf, results come back in AX:BX:CX:DX.
   Requires the extension-prefix feature bit to be enabled first -- on a
   machine WITHOUT the accelerator, 0F is POP CS and this corrupts CS. */
static void cpuid(unsigned leaf, unsigned *pa, unsigned *pb, unsigned *pc, unsigned *pd)
{
    unsigned va, vb, vc, vd;
    _AX = leaf;
    __emit__(0x0F, 0xA2);              /* CPUID (no TASM needed) */
    va = _AX; vb = _BX; vc = _CX; vd = _DX;   /* capture before any reg use */
    *pa = va; *pb = vb; *pc = vc; *pd = vd;
}

/* RDMSR (0F 32): CX selects the MSR, result returns in DX:AX. Index 0 is the
   feature register (low byte in AL). Like CPUID, requires the extension
   prefix -- on stock hardware 0F is POP CS, which corrupts CS. */
static unsigned long rdmsr(unsigned index)
{
    unsigned lo, hi;
    _CX = index;
    __emit__(0x0F, 0x32);              /* RDMSR */
    lo = _AX;                          /* capture before any reg use */
    hi = _DX;
    return ((unsigned long) hi << 16) | lo;
}

/* Is the extension prefix on?  Asked without risking a crash, so commands can
   refuse instead of hanging.  The probe runs bytes 0F 32 F8 with CS pushed:
     prefix on:  RDMSR (index 0: AX = feature byte, never FFFF), then CLC
     prefix off: POP CS (pops the CS just pushed -- no change), then 32 F8 =
                 XOR BH,AL (harmless); AX keeps its FFFF sentinel
   SP is saved in DI around it (DI itself pushed), so the stack is balanced
   whichever way the core decodes 0F.  Also safe on a stock 8088. */
static int prefix_on(void)
{
    unsigned v;
    __emit__(0x57,                     /* push di        */
             0x89, 0xE7,               /* mov  di, sp    */
             0xB8, 0xFF, 0xFF,         /* mov  ax, FFFFh */
             0x89, 0xC2,               /* mov  dx, ax    */
             0x31, 0xC9,               /* xor  cx, cx    */
             0x0E,                     /* push cs        */
             0x0F, 0x32, 0xF8,         /* RDMSR;CLC  |  POP CS;XOR BH,AL */
             0x89, 0xFC,               /* mov  sp, di    */
             0x5F);                    /* pop  di        */
    v = _AX;
    return v != 0xFFFFu;
}

/* WRMSR (0F 30): write DX:AX to the MSR selected by CX. Index 0 = the
   feature register (low byte of AX). Same prefix hazard as RDMSR. */
static void wrmsr(unsigned index, unsigned long value)
{
    unsigned lo = (unsigned) value, hi = (unsigned) (value >> 16);
    _AX = lo;
    _DX = hi;
    _CX = index;
    __emit__(0x0F, 0x30);              /* WRMSR */
}

/* ---- the extension prefix, for one command --------------------------------
   ext_begin() turns the prefix on (if it is off) with an OR-mode write to
   0xFFFF0 -- 0x84 sets the prefix bit and leaves the fast bits alone --
   reads the feature register back (RDMSR) into ext_saved, and checks the
   CPUID vendor. ext_end() writes ext_saved back (WRMSR), so the register,
   prefix bit included, ends as it was found; commands that change the
   register (FAST, EXT, MSR 0 V) change ext_saved instead. */
static unsigned ext_saved;
static int      ext_live;

static void ext_end(void)
{
    if (ext_live) wrmsr(0, ext_saved);   /* last 0F op: may turn the prefix off */
    ext_live = 0;
}

static int ext_begin(const char *cmd)
{
    unsigned char far *p = (unsigned char far *) MK_FP(FEATURE_SEG, FEATURE_OFF);
    unsigned va, vb, vc, vd, cur;
    int was_on = prefix_on();

    if (!was_on) {
        *p = (unsigned char)(FEAT_SETBITS | FEAT_EXTPREFIX);
        if (!prefix_on()) {              /* no accelerator: 0F is still POP CS */
            printf("VARSITY: %s: accelerator not detected (the extension prefix did not enable).\n", cmd);
            return 0;
        }
    }
    cur = (unsigned) rdmsr(0) & 0xFFu;
    ext_saved = was_on ? cur : (cur & ~(unsigned) FEAT_EXTPREFIX);
    ext_live = 1;

    cpuid(0, &va, &vb, &vc, &vd);
    if (vb != 0x6553 || vc != 0x4965 || vd != 0x4D43) {     /* "SeeICM" */
        ext_end();
        printf("VARSITY: %s: accelerator not detected (CPUID vendor mismatch).\n", cmd);
        return 0;
    }
    return 1;
}

/* Print the ASCII bytes packed (low-byte-first) into a CPUID string leaf's
   AX:BX:CX:DX.  skip_ax=1 omits AX (leaf 0 puts the max-leaf number there). */
static void emit_str(unsigned a, unsigned b, unsigned c, unsigned d, int skip_ax)
{
    unsigned r[4];
    int k, lo, hi;
    r[0] = a; r[1] = b; r[2] = c; r[3] = d;
    for (k = skip_ax ? 1 : 0; k < 4; k++) {
        lo = r[k] & 0xFF; hi = (r[k] >> 8) & 0xFF;
        if (lo) putchar(lo);
        if (hi) putchar(hi);
    }
}

/* EXT ON|OFF: leave the extension prefix on (for other programs using CPUID /
   RDMSR / WRMSR) or off (0F is POP CS again, as on an 8088).  Only the
   prefix bit changes. */
static int cmd_ext(int argc, char *argv[])
{
    char a[8];
    int on = 1;

    if (argc >= 3) {
        upcase(a, argv[2], sizeof(a));
        if      (!strcmp(a, "ON"))  on = 1;
        else if (!strcmp(a, "OFF")) on = 0;
        else {
            printf("VARSITY: EXT: unknown option '%s' (ON|OFF)\n", argv[2]);
            return 1;
        }
    }
    if (!ext_begin("EXT")) return 1;
    if (on) ext_saved |= FEAT_EXTPREFIX;
    else    ext_saved &= ~(unsigned) FEAT_EXTPREFIX;
    ext_end();
    printf("feature = 0x%02X  [", (unsigned char) ext_saved);
    describe((unsigned char) ext_saved);
    printf("]\n");
    return 0;
}

/* VER / ID: CPUID the accelerator, print model + version. */
static int cmd_ver(void)
{
    unsigned a, b, c, d, maxleaf, leaf;

    if (!ext_begin("VER")) return 1;
    cpuid(0, &a, &b, &c, &d);
    maxleaf = a;

    printf("Model:   ");
    for (leaf = 2; leaf <= 4 && leaf <= maxleaf; leaf++) {
        cpuid(leaf, &a, &b, &c, &d);
        emit_str(a, b, c, d, 0);
    }
    printf("\n");

    printf("Version: ");
    for (leaf = 5; leaf <= maxleaf; leaf++) {
        cpuid(leaf, &a, &b, &c, &d);
        emit_str(a, b, c, d, 0);
    }
    printf("\n");

    ext_end();
    return 0;
}

/* FAST: change the fast-clock / fast-SRAM bits, keeping every other bit of
   the feature register (the extension-prefix bit included). */
static int cmd_fast(int argc, char *argv[])
{
    char a[8];
    unsigned char fastbits;
    unsigned cur, val;

    if (argc < 3) {
        fastbits = FEAT_FASTBOTH;
    } else {
        upcase(a, argv[2], sizeof(a));
        if      (!strcmp(a, "ON"))                         fastbits = FEAT_FASTBOTH;
        else if (!strcmp(a, "OFF"))                        fastbits = 0x00;
        else if (!strcmp(a, "CLK") || !strcmp(a, "CLOCK")) fastbits = FEAT_FASTCLK;
        else if (!strcmp(a, "SRAM"))                       fastbits = FEAT_FASTSRAM;
        else {
            printf("VARSITY: FAST: unknown option '%s' (ON|OFF|CLK|SRAM)\n", argv[2]);
            return 1;
        }
    }

    if (!ext_begin("FAST")) return 1;
    cur = ext_saved;
    val = (cur & ~(unsigned) FEAT_FASTBOTH) | (unsigned) fastbits;
    ext_saved = val;
    ext_end();

    printf("feature 0x%02X -> 0x%02X  [", (unsigned char) cur, (unsigned char) val);
    describe((unsigned char) val);
    printf("]\n");
    return 0;
}

/* MSR: read or write an MSR through RDMSR/WRMSR.  "VARSITY MSR N" prints
   MSR N as DX:AX; "VARSITY MSR N V" writes V to it (N, V hex).  Index 0, the
   feature register, takes a byte; it reads as found and is written exactly
   (prefix bit included) by ext_end(). */
static int cmd_msr(int argc, char *argv[])
{
    unsigned long idx, val;

    if (argc < 3 || !parse_hex(argv[2], 4, &idx)) {
        printf("VARSITY: MSR: give a hex index (MSR N [V])\n");
        return 1;
    }
    if (argc >= 4 && (!parse_hex(argv[3], 8, &val) || (idx == 0 && val > 0xFFu))) {
        printf("VARSITY: MSR: bad hex value '%s'%s\n", argv[3],
               idx == 0 ? " (index 0 takes a byte)" : "");
        return 1;
    }
    if (!ext_begin("MSR")) return 1;
    if (argc < 4) {
        val = idx == 0 ? ext_saved : rdmsr((unsigned) idx);
        ext_end();
        printf("MSR %X = %08lX", (unsigned) idx, val);
    } else {
        if (idx == 0) ext_saved = (unsigned) val;
        else          wrmsr((unsigned) idx, val);
        ext_end();
        printf("MSR %X <- %08lX", (unsigned) idx, val);
    }
    if (idx == 0) {
        printf("  [");
        describe((unsigned char) val);
        printf("]");
    }
    printf("\n");
    return 0;
}

/* REBOOT RECOVERY|UPDATE: warm-reboot the accelerator into the recovery or
   update image via the boot-control MSR (index 1). The FPGA reconfigures (the
   PCjr resets like a power cycle), so this does not return on the accelerator. */
static int cmd_reboot(int argc, char *argv[])
{
    char a[12];
    unsigned slot;

    if (argc < 3) {
        printf("VARSITY: REBOOT needs RECOVERY or UPDATE\n");
        return 1;
    }
    upcase(a, argv[2], sizeof(a));
    if      (!strcmp(a, "RECOVERY") || !strcmp(a, "REC"))  slot = 0;
    else if (!strcmp(a, "UPDATE")   || !strcmp(a, "UPD"))  slot = 1;
    else {
        printf("VARSITY: REBOOT: unknown target '%s' (RECOVERY|UPDATE)\n", argv[2]);
        return 1;
    }

    if (!ext_begin("REBOOT")) return 1;
    printf("Rebooting into the %s image...\n", slot ? "update" : "recovery");
    fflush(stdout);              /* flush before the device reconfigures */
    wrmsr(1, slot);              /* boot-control MSR: triggers IPROG, no return */

    ext_end();
    printf("VARSITY: reboot did not take effect.\n");
    return 1;
}

static int cmd_set(int argc, char *argv[])
{
    unsigned char val;

    if (argc < 3) {
        printf("VARSITY: SET needs a hex byte (e.g. VARSITY SET 03)\n");
        return 1;
    }
    if (!parse_hex_byte(argv[2], &val)) {
        printf("VARSITY: bad hex byte '%s'\n", argv[2]);
        return 1;
    }
    apply(val);
    return 0;
}

int main(int argc, char *argv[])
{
    char cmd[8];

    if (argc < 2) {
        usage();
        return 0;
    }
    upcase(cmd, argv[1], sizeof(cmd));

    if (!strcmp(cmd, "?")  || !strcmp(cmd, "/?") || !strcmp(cmd, "-?") ||
        !strcmp(cmd, "/H") || !strcmp(cmd, "HELP")) {
        usage();
        return 0;
    }
    if (!strcmp(cmd, "FAST")) return cmd_fast(argc, argv);
    if (!strcmp(cmd, "EXT"))  return cmd_ext(argc, argv);
    if (!strcmp(cmd, "VER") || !strcmp(cmd, "ID")) return cmd_ver();
    if (!strcmp(cmd, "MSR"))  return cmd_msr(argc, argv);
    if (!strcmp(cmd, "REBOOT")) return cmd_reboot(argc, argv);
    if (!strcmp(cmd, "SET"))  return cmd_set(argc, argv);

    printf("VARSITY: unknown command '%s' (try VARSITY ?)\n", argv[1]);
    return 1;
}
