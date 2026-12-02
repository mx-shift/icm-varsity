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
 *   VARSITY FLASH ID|STATUS|CORRUPT  SPI config-flash (DOWNLOAD MICROCODE)
 *   VARSITY UPDATE [file] [/Y]  write a new update image from a .VUP file
 *   VARSITY SET NN          write raw feature byte NN (hex, 0xFFFF0 snoop)
 *   VARSITY ? | HELP        show help
 *
 * Build, small model, 8086 code -- either compiler:
 *   OpenWatcom 2.0:   wcl -q -bt=dos -ms -0 -os -fe=VARSITY.EXE varsity.c
 *   Turbo C++ 3.0:    tcc -ms varsity.c
 *
 * Copyright (c) 2026 Interim Computer Museum.
 * SPDX-License-Identifier: MIT
 */

#include <stdio.h>
#include <dos.h>
#include <conio.h>
#include <io.h>
#ifdef __WATCOMC__
#include <i86.h>
#else
#include <alloc.h>
#include <mem.h>
#endif
#include <string.h>
#include <ctype.h>
#include <stdarg.h>

#define FEATURE_SEG    0xF000u
#define FEATURE_OFF    0xFFF0u        /* F000:FFF0 = physical 0xFFFF0 */

#define FEAT_FASTCLK    0x01
#define FEAT_FASTSRAM   0x02
#define FEAT_EXTPREFIX  0x04          /* 0F becomes a 2-byte opcode prefix (CPUID) */
#define FEAT_FASTBOTH   (FEAT_FASTCLK | FEAT_FASTSRAM)
#define FEAT_SETBITS    0x80          /* 0xFFFF0 write mode: OR bits 6:0 in */

/* ---- output, word-wrapped to the screen width --------------------------
   The PCjr starts in 40-column text mode, so every message goes through say():
   printf-style, wrapped at word boundaries one column short of the BIOS's
   current width (0040:004A), so a full line doesn't leave the cursor on a
   blank one. Continuation lines keep the indent (leading spaces) of the line
   they continue. */
static int out_col, out_indent, out_lead = 1, out_pend;

static int out_width(void)
{
    unsigned w = *(unsigned far *) MK_FP(0x0040, 0x004A);   /* BIOS: text columns */
    return (w >= 20 && w <= 132) ? (int) w - 1 : 79;
}

static void say(const char *fmt, ...)
{
    static char buf[512];
    va_list ap;
    char *s, *e;
    int n, k, w = out_width();

    va_start(ap, fmt);
    vsprintf(buf, fmt, ap);
    va_end(ap);
    for (s = buf; *s; ) {
        if (*s == '\n' || *s == '\r') {         /* end of line / progress redraw */
            putchar(*s++);
            out_col = 0; out_indent = 0; out_lead = 1; out_pend = 0;
        }
        else if (*s == ' ') {
            if (out_lead) { putchar(' '); out_col++; out_indent++; }
            else out_pend++;                      /* emitted only before a word */
            s++;
        }
        else {
            for (e = s; *e && *e != ' ' && *e != '\n' && *e != '\r'; e++) ;
            n = (int)(e - s);
            if (!out_lead && out_col + out_pend + n > w && out_col > out_indent) {
                putchar('\n');
                for (k = 0; k < out_indent; k++) putchar(' ');
                out_col = out_indent;
            }
            else
                for (; out_pend > 0; out_pend--, out_col++) putchar(' ');
            out_pend = 0;
            for (; s < e; s++) { putchar(*s); out_col++; }
            out_lead = 0;
        }
    }
}

static void usage(void)
{
    say("VARSITY - ICM Varsity\n\n");
    say(" FAST [ON|OFF|CLK|SRAM]  fast mode\n");
    say(" EXT ON|OFF   0F prefix for others\n");
    say(" VER          model, version, image\n");
    say(" MSR N [V]    read/write MSR N\n");
    say(" REBOOT RECOVERY|UPDATE\n");
    say(" FLASH ID|STATUS|CORRUPT\n");
    say(" UPDATE [file] [/Y]  new update\n");
    say("              image (UPDATE.VUP)\n");
    say(" SET NN       raw feature byte\n");
    say(" ?            this help\n\n");
    say("Commands leave fast mode and the "
        "prefix as they found them, except "
        "FAST, EXT, MSR writes and SET. Without "
        "the accelerator they stop with a "
        "message.\n");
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
    if (val & FEAT_FASTCLK)   { say("fast-clock");                          first = 0; }
    if (val & FEAT_FASTSRAM)  { say(first ? "fast-sram"   : " fast-sram");  first = 0; }
    if (val & FEAT_EXTPREFIX) { say(first ? "ext-prefix"  : " ext-prefix"); first = 0; }
    if (first) say("compatible");
}

/* Write the feature byte via the 0xFFFF0 snoop path and report what it means.
   This is the write-only bootstrap path (no read-back); it writes the whole
   register.  Use it to first enable the extension prefix; once the prefix is
   on, prefer the RDMSR/WRMSR read-modify-write path (cmd_fast). */
static void apply(unsigned char val)
{
    unsigned char far *p = (unsigned char far *) MK_FP(FEATURE_SEG, FEATURE_OFF);

    *p = val;

    say("feature <- 0x%02X  [", val);
    describe(val);
    say("]\n");
}

/* The 0F instructions and the prefix probe are machine code: an 8088
   assembler knows none of CPUID / RDMSR / WRMSR. OpenWatcom takes the bytes
   as #pragma aux inline functions (registers in and out declared, so the
   compiler keeps nothing live across them); Turbo C as __emit__ with
   pseudo-registers. Both emit the same bytes. */
#ifdef __WATCOMC__

/* CPUID (0F A2): AX selects the leaf, results come back in AX:BX:CX:DX.
   Requires the extension-prefix feature bit to be enabled first -- on a
   machine WITHOUT the accelerator, 0F is POP CS and this corrupts CS. */
static void cpuid_regs(unsigned leaf, unsigned *r);
#pragma aux cpuid_regs = \
    0x0F 0xA2           /* CPUID */ \
    "mov [di],ax" "mov [di+2],bx" "mov [di+4],cx" "mov [di+6],dx" \
    parm [ax] [di] modify exact [ax bx cx dx];

static void cpuid(unsigned leaf, unsigned *pa, unsigned *pb, unsigned *pc, unsigned *pd)
{
    unsigned r[4];
    cpuid_regs(leaf, r);
    *pa = r[0]; *pb = r[1]; *pc = r[2]; *pd = r[3];
}

/* RDMSR (0F 32): CX selects the MSR, result returns in DX:AX. Index 0 is the
   feature register (low byte in AL). Like CPUID, requires the extension
   prefix -- on stock hardware 0F is POP CS, which corrupts CS. */
static unsigned long rdmsr(unsigned index);
#pragma aux rdmsr = 0x0F 0x32 parm [cx] value [dx ax] modify exact [ax dx];

/* Is the extension prefix on?  See the Turbo C version below for how the
   probe works; these are the same bytes. */
static unsigned prefix_probe(void);
#pragma aux prefix_probe = \
    0x57                /* push di        */ \
    0x89 0xE7           /* mov  di, sp    */ \
    0xB8 0xFF 0xFF      /* mov  ax, FFFFh */ \
    0x89 0xC2           /* mov  dx, ax    */ \
    0x31 0xC9           /* xor  cx, cx    */ \
    0x0E                /* push cs        */ \
    0x0F 0x32 0xF8      /* RDMSR;CLC  |  POP CS;XOR BH,AL */ \
    0x89 0xFC           /* mov  sp, di    */ \
    0x5F                /* pop  di        */ \
    value [ax] modify exact [ax bx cx dx];

static int prefix_on(void)
{
    return prefix_probe() != 0xFFFFu;
}

/* WRMSR (0F 30): write DX:AX to the MSR selected by CX. Index 0 = the
   feature register (low byte of AX). Same prefix hazard as RDMSR. */
static void wrmsr(unsigned index, unsigned long value);
#pragma aux wrmsr = 0x0F 0x30 parm [cx] [dx ax] modify exact [];

#else /* Turbo C */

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

#endif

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
            say("VARSITY: %s: accelerator not detected (the extension prefix did not enable).\n", cmd);
            return 0;
        }
    }
    cur = (unsigned) rdmsr(0) & 0xFFu;
    ext_saved = was_on ? cur : (cur & ~(unsigned) FEAT_EXTPREFIX);
    ext_live = 1;

    cpuid(0, &va, &vb, &vc, &vd);
    if (vb != 0x6553 || vc != 0x4965 || vd != 0x4D43) {     /* "SeeICM" */
        ext_end();
        say("VARSITY: %s: accelerator not detected (CPUID vendor mismatch).\n", cmd);
        return 0;
    }
    return 1;
}

/* --- DOWNLOAD MICROCODE: SPI config-flash access (MSR indices 2/3) ---------
   The in-fabric SPI master is driven through WRMSR/RDMSR: index 2 frames each
   transaction (CS#, AX[0]: 0 = assert/select), index 3 shifts one byte (WRMSR
   AX[7:0] out on MOSI; RDMSR -> AX[15]=busy, AX[7:0]=last byte in on MISO).
   Same prefix hazard as the other MSRs -- callers run inside ext_begin() /
   ext_end().  Lets software erase/program/read the config
   flash so the update slot can be rewritten or corrupted to test fallback. */

static void flash_cs(int assert)         /* assert = drive CS# low (select) */
{
    wrmsr(2, assert ? 0u : 1u);
}

/* Shift one byte out (MOSI) and return the byte shifted in (MISO). */
static unsigned flash_xfer(unsigned b)
{
    unsigned s;
    wrmsr(3, b & 0xFFu);                          /* start the transfer */
    do { s = (unsigned) rdmsr(3); } while (s & 0x8000u);   /* poll until not busy */
    return s & 0xFFu;
}

/* Write-enable (WREN, 0x06) -- required before erase/program. */
static void flash_wren(void)
{
    flash_cs(1); flash_xfer(0x06); flash_cs(0);
}

/* Poll the status register (0x05) until WIP (bit 0) clears. */
static void flash_wait_wip(void)
{
    unsigned st;
    do {
        flash_cs(1);
        flash_xfer(0x05);
        st = flash_xfer(0);
        flash_cs(0);
    } while (st & 0x01u);
}

/* 4 KB sector erase (0x20) at a 24-bit flash address. */
static void flash_sector_erase(unsigned long addr)
{
    flash_wren();
    flash_cs(1);
    flash_xfer(0x20);
    flash_xfer((unsigned)((addr >> 16) & 0xFFu));
    flash_xfer((unsigned)((addr >>  8) & 0xFFu));
    flash_xfer((unsigned)( addr        & 0xFFu));
    flash_cs(0);
    flash_wait_wip();
}

/* ---- memory blocks bigger than 64 KB ------------------------------------
   UPDATE keeps the decompressed image (341 KB) in memory when it can -- the
   accelerator gives the PCjr 640 KB -- so the floppy is read only once, and
   it reads the compressed file into memory up front. A block is a far
   pointer to its start; big_at() addresses byte i of it as a normalized far
   pointer (offset < 16), so a copy of up to 64 KB - 16 from there never
   crosses its segment. */
#ifdef __WATCOMC__
/* DOS memory straight from DOS: the OpenWatcom startup hands back what the
   program does not use. */
static void far *big_alloc(unsigned long n)
{
    unsigned seg;
    if (n == 0 || n > 0x9FFF0UL) return 0;
    if (_dos_allocmem((unsigned)((n + 15) >> 4), &seg) != 0) return 0;
    return MK_FP(seg, 0);
}
static void big_free(void far *p) { _dos_freemem(FP_SEG(p)); }
static unsigned long big_left(void)
{
    unsigned seg = 0;
    _dos_allocmem(0xFFFFu, &seg);          /* fails; seg = largest free block */
    return (unsigned long) seg << 4;
}
#else
/* The small model otherwise gives the near heap all of the 64 KB data
   segment that the program doesn't use. Only stdio's buffers live there;
   capping it leaves about 40 KB more far heap for those buffers. */
unsigned _heaplen = 8192;
#define big_alloc(n) farmalloc(n)
#define big_free(p)  farfree(p)
#define big_left()   farcoreleft()
#endif

static unsigned char far *big_at(void far *base, unsigned long i)
{
    i += ((unsigned long) FP_SEG(base) << 4) + FP_OFF(base);
    return (unsigned char far *) MK_FP((unsigned)(i >> 4), (unsigned) i & 15u);
}

/* Copy between a big block and a near buffer (n bytes, n < 64 KB - 16). */
static void big_put(void far *base, unsigned long i, const unsigned char *b, unsigned n)
{
    unsigned char far *d = big_at(base, i);
    movedata(FP_SEG((void far *) b), FP_OFF((void far *) b), FP_SEG(d), FP_OFF(d), n);
}
static void big_get(void far *base, unsigned long i, unsigned char *b, unsigned n)
{
    unsigned char far *s = big_at(base, i);
    movedata(FP_SEG(s), FP_OFF(s), FP_SEG((void far *) b), FP_OFF((void far *) b), n);
}

#define VUP_HAVE_BUF
static void far *vup_big;
static int vup_buf_alloc(unsigned long n)
{
    vup_big = big_alloc(n);
    return vup_big != 0;
}
static void vup_buf_write(unsigned long i, const unsigned char *b, unsigned n)
{
    big_put(vup_big, i, b, n);
}
static void vup_buf_read(unsigned long i, unsigned char *b, unsigned n)
{
    big_get(vup_big, i, b, n);
}

/* The two page loops of UPDATE as machine code: per byte, one WRMSR to shift
   it and an RDMSR busy poll, ~10 instructions instead of three C calls. The
   loops keep CX = 3 (flash byte MSR) across WRMSR/RDMSR, which leave CX alone.
   Checked byte for byte against the core in sim/build_spiloop_test.sh. */
#define VUP_HAVE_BLOCK
#ifdef __WATCOMC__

static void flash_tx_loop(const unsigned char *buf, unsigned n);
#pragma aux flash_tx_loop = \
    0xFC                /*      cld                     */ \
    0xAC                /* top: lodsb                   */ \
    0x32 0xE4           /*      xor  ah,ah              */ \
    0x31 0xD2           /*      xor  dx,dx              */ \
    0xB9 0x03 0x00      /*      mov  cx,3               */ \
    0x0F 0x30           /*      WRMSR: shift AL         */ \
    0x0F 0x32           /* poll: RDMSR                  */ \
    0xF6 0xC4 0x80      /*      test ah,80h (busy)      */ \
    0x75 0xF9           /*      jnz  poll               */ \
    0x4B                /*      dec  bx                 */ \
    0x75 0xEC           /*      jnz  top                */ \
    parm [si] [bx] modify exact [ax bx cx dx si];

/* Returns DX = bytes left (BX at exit), AX = last byte read in AL. */
static unsigned long flash_rx_loop(const unsigned char *buf, unsigned n);
#pragma aux flash_rx_loop = \
    0x31 0xC0           /* top: xor  ax,ax              */ \
    0x31 0xD2           /*      xor  dx,dx              */ \
    0xB9 0x03 0x00      /*      mov  cx,3               */ \
    0x0F 0x30           /*      WRMSR: shift 00         */ \
    0x0F 0x32           /* poll: RDMSR                  */ \
    0xF6 0xC4 0x80      /*      test ah,80h (busy)      */ \
    0x75 0xF9           /*      jnz  poll               */ \
    0x3A 0x04           /*      cmp  al,[si]            */ \
    0x75 0x04           /*      jne  done               */ \
    0x46                /*      inc  si                 */ \
    0x4B                /*      dec  bx                 */ \
    0x75 0xE8           /*      jnz  top                */ \
    0x89 0xDA           /* done: mov dx,bx              */ \
    parm [si] [bx] value [dx ax] modify exact [ax bx cx dx si];

static void flash_tx_block(const unsigned char *buf, unsigned n)
{
    if (n) flash_tx_loop(buf, n);
}

static unsigned flash_rx_cmp(const unsigned char *buf, unsigned n, unsigned *got)
{
    unsigned long r;
    if (n == 0) return 0;
    r = flash_rx_loop(buf, n);
    *got = (unsigned) r & 0xFFu;
    return n - (unsigned)(r >> 16);
}

#else /* Turbo C: SI is saved by hand -- Turbo C expects it preserved. */

static unsigned blk_left, blk_ax;

static void flash_tx_block(const unsigned char *buf, unsigned n)
{
    if (n == 0) return;
    __emit__(0x56);                          /* push si */
    _BX = n;
    _SI = (unsigned) buf;
    __emit__(0xFC,                           /* cld                          */
             0xAC,                           /* top: lodsb                   */
             0x32, 0xE4,                     /*      xor  ah,ah              */
             0x31, 0xD2,                     /*      xor  dx,dx              */
             0xB9, 0x03, 0x00,               /*      mov  cx,3               */
             0x0F, 0x30,                     /*      WRMSR: shift AL         */
             0x0F, 0x32,                     /* poll: RDMSR                  */
             0xF6, 0xC4, 0x80,               /*      test ah,80h (busy)      */
             0x75, 0xF9,                     /*      jnz  poll               */
             0x4B,                           /*      dec  bx                 */
             0x75, 0xEC,                     /*      jnz  top                */
             0x5E);                          /* pop si */
}

static unsigned flash_rx_cmp(const unsigned char *buf, unsigned n, unsigned *got)
{
    if (n == 0) return 0;
    __emit__(0x56);                          /* push si */
    _BX = n;
    _SI = (unsigned) buf;
    __emit__(0x31, 0xC0,                     /* top: xor  ax,ax              */
             0x31, 0xD2,                     /*      xor  dx,dx              */
             0xB9, 0x03, 0x00,               /*      mov  cx,3               */
             0x0F, 0x30,                     /*      WRMSR: shift 00         */
             0x0F, 0x32,                     /* poll: RDMSR                  */
             0xF6, 0xC4, 0x80,               /*      test ah,80h (busy)      */
             0x75, 0xF9,                     /*      jnz  poll               */
             0x3A, 0x04,                     /*      cmp  al,[si]            */
             0x75, 0x04,                     /*      jne  done               */
             0x46,                           /*      inc  si                 */
             0x4B,                           /*      dec  bx                 */
             0x75, 0xE8);                    /*      jnz  top                */
    blk_left = _BX;                          /* done: bytes left, AL = last read */
    blk_ax = _AX;
    __emit__(0x5E);                          /* pop si */
    *got = blk_ax & 0xFFu;
    return n - blk_left;
}

#endif

/* The compressed .VUP is read into memory up front (defined below). */
#define VUP_HAVE_FILEBUF
static unsigned long vup_file_load(FILE *f, unsigned long n,
                                   void (*prog)(int, unsigned long, unsigned long));
static void vup_file_read(unsigned long off, unsigned char *b, unsigned n);

#include "vupd.h"                 /* UPDATE: .VUP reader + update-slot writer */

/* Read the compressed data in 32 KB DOS reads straight into a far buffer:
   DOS can then transfer whole runs of sectors, where 512-byte reads through
   stdio cost the PCjr's floppy (no DMA) a lot more per sector. */
static void far *vup_zbuf;

static unsigned long vup_file_load(FILE *f, unsigned long n,
                                   void (*prog)(int, unsigned long, unsigned long))
{
    unsigned long got = 0;
    unsigned want, nr;
    unsigned char far *d;
    int fd = fileno(f);
    long hpos;

    vup_zbuf = big_alloc(n ? n : 1);
    if (!vup_zbuf) return 0;
    /* stdio has read ahead past the header, and fseek() may only move within
       its buffer (OpenWatcom's does), so put the DOS handle at the data by
       hand -- and back where stdio left it if this falls back to stdio. */
    fseek(f, (long) VUP_HDR_LEN, SEEK_SET);
    hpos = lseek(fd, 0L, SEEK_CUR);
    lseek(fd, (long) VUP_HDR_LEN, SEEK_SET);
    while (got < n) {
        want = (n - got > 0x8000UL) ? 0x8000u : (unsigned)(n - got);
        d = big_at(vup_zbuf, got);                  /* normalized: no segment wrap */
        if (_dos_read(fd, d, want, &nr) != 0 || nr == 0) break;
        got += nr;
        if (prog) prog('R', got, n);
        if (nr < want) break;
    }
    if (got == 0) {
        big_free(vup_zbuf);
        vup_zbuf = 0;
        lseek(fd, hpos, SEEK_SET);
    }
    return got;
}

static void vup_file_read(unsigned long off, unsigned char *b, unsigned n)
{
    big_get(vup_zbuf, off, b, n);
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
        if (lo) say("%c", lo);
        if (hi) say("%c", hi);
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
            say("VARSITY: EXT: unknown option '%s' (ON|OFF)\n", argv[2]);
            return 1;
        }
    }
    if (!ext_begin("EXT")) return 1;
    if (on) ext_saved |= FEAT_EXTPREFIX;
    else    ext_saved &= ~(unsigned) FEAT_EXTPREFIX;
    ext_end();
    say("feature = 0x%02X  [", (unsigned char) ext_saved);
    describe((unsigned char) ext_saved);
    say("]\n");
    return 0;
}

/* VER / ID: CPUID the accelerator, print model + version + running image. */
static int cmd_ver(void)
{
    unsigned a, b, c, d, maxleaf, leaf;

    if (!ext_begin("VER")) return 1;
    cpuid(0, &a, &b, &c, &d);
    maxleaf = a;

    say("Model:   ");
    for (leaf = 2; leaf <= 4 && leaf <= maxleaf; leaf++) {
        cpuid(leaf, &a, &b, &c, &d);
        emit_str(a, b, c, d, 0);
    }
    say("\n");

    say("Version: ");
    for (leaf = 5; leaf <= maxleaf; leaf++) {
        cpuid(leaf, &a, &b, &c, &d);
        emit_str(a, b, c, d, 0);
    }
    say("\n");

    /* Leaf 1 CX: which MultiBoot image is running ("UP"/"RE"). */
    cpuid(1, &a, &b, &c, &d);
    say("Image:   %s\n", c == 0x5055 ? "update (flash 0x400000)" :
                             c == 0x4552 ? "recovery (flash 0x000000)" :
                             "unknown");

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
            say("VARSITY: FAST: unknown option '%s' (ON|OFF|CLK|SRAM)\n", argv[2]);
            return 1;
        }
    }

    if (!ext_begin("FAST")) return 1;
    cur = ext_saved;
    val = (cur & ~(unsigned) FEAT_FASTBOTH) | (unsigned) fastbits;
    ext_saved = val;
    ext_end();

    say("feature 0x%02X -> 0x%02X  [", (unsigned char) cur, (unsigned char) val);
    describe((unsigned char) val);
    say("]\n");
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
        say("VARSITY: MSR: give a hex index (MSR N [V])\n");
        return 1;
    }
    if (argc >= 4 && (!parse_hex(argv[3], 8, &val) || (idx == 0 && val > 0xFFu))) {
        say("VARSITY: MSR: bad hex value '%s'%s\n", argv[3],
            idx == 0 ? " (index 0 takes a byte)" : "");
        return 1;
    }
    if (!ext_begin("MSR")) return 1;
    if (argc < 4) {
        val = idx == 0 ? ext_saved : rdmsr((unsigned) idx);
        ext_end();
        say("MSR %X = %08lX", (unsigned) idx, val);
    } else {
        if (idx == 0) ext_saved = (unsigned) val;
        else          wrmsr((unsigned) idx, val);
        ext_end();
        say("MSR %X <- %08lX", (unsigned) idx, val);
    }
    if (idx == 0) {
        say("  [");
        describe((unsigned char) val);
        say("]");
    }
    say("\n");
    return 0;
}

/* After a MultiBoot fallback (a jump into an image that did not configure),
   the FPGA keeps its strike count until power is cycled, and every warm
   reboot goes to the fallback image -- recovery (UG380, Fallback MultiBoot). */
#define FALLBACK_NOTE "Running in recovery: if the last update boot failed, the FPGA " \
                      "only warm-reboots into recovery until the power is cycled. If it " \
                      "comes back up in recovery, power-cycle the PCjr.\n"

/* Running in the recovery image? (CPUID leaf 1 CX = "RE"; inside ext_begin.) */
static int in_recovery(void)
{
    unsigned a, b, c, d;
    cpuid(1, &a, &b, &c, &d);
    return c == 0x4552;
}

/* REBOOT RECOVERY|UPDATE: warm-reboot the accelerator into the recovery or
   update image via the boot-control MSR (index 1). The FPGA reconfigures (the
   PCjr resets like a power cycle), so this does not return on the accelerator. */
static int cmd_reboot(int argc, char *argv[])
{
    char a[12];
    unsigned slot;

    if (argc < 3) {
        say("VARSITY: REBOOT needs RECOVERY or UPDATE\n");
        return 1;
    }
    upcase(a, argv[2], sizeof(a));
    if      (!strcmp(a, "RECOVERY") || !strcmp(a, "REC"))  slot = 0;
    else if (!strcmp(a, "UPDATE")   || !strcmp(a, "UPD"))  slot = 1;
    else {
        say("VARSITY: REBOOT: unknown target '%s' (RECOVERY|UPDATE)\n", argv[2]);
        return 1;
    }

    if (!ext_begin("REBOOT")) return 1;
    if (slot && in_recovery()) {
        say(FALLBACK_NOTE);
        say("Press a key to reboot, Esc to cancel.\n");
        if (getch() == 27) { ext_end(); return 1; }
    }
    say("Rebooting into the %s image...\n", slot ? "update" : "recovery");
    fflush(stdout);              /* flush before the device reconfigures */
    wrmsr(1, slot);              /* boot-control MSR: triggers IPROG, no return */

    ext_end();
    say("VARSITY: reboot did not take effect.\n");
    return 1;
}

/* FLASH ID|STATUS|CORRUPT: exercise the DOWNLOAD MICROCODE SPI path against
   the config flash.  CORRUPT erases the first sector of the update slot, so
   its bitstream sync word is gone: at the next power-up the recovery image's
   slot probe finds no bitstream there and recovery stays (a test of the
   empty-slot path; an update interrupted before its last step looks the
   same). */
static int cmd_flash(int argc, char *argv[])
{
    char a[12];
    unsigned mfr, typ, cap, st;
    int rc = 0;

    if (argc < 3) {
        say("VARSITY: FLASH needs ID, STATUS, or CORRUPT\n");
        return 1;
    }
    upcase(a, argv[2], sizeof(a));
    if (strcmp(a, "ID") && strcmp(a, "STATUS") && strcmp(a, "CORRUPT")) {
        say("VARSITY: FLASH: unknown option '%s' (ID|STATUS|CORRUPT)\n", argv[2]);
        return 1;
    }
    if (!ext_begin("FLASH")) return 1;

    if (!strcmp(a, "ID")) {
        flash_cs(1);
        flash_xfer(0x9F);
        mfr = flash_xfer(0);
        typ = flash_xfer(0);
        cap = flash_xfer(0);
        flash_cs(0);
        say("Flash JEDEC ID: %02X %02X %02X%s\n", mfr, typ, cap,
               (mfr == 0xEF) ? "  (Winbond)" : "");
    }
    else if (!strcmp(a, "STATUS")) {
        flash_cs(1); flash_xfer(0x05); st = flash_xfer(0); flash_cs(0);
        say("Flash status: 0x%02X  (WIP=%u WEL=%u)\n",
               st, st & 1u, (st >> 1) & 1u);
    }
    else if (!strcmp(a, "CORRUPT")) {
        say("Erasing the update slot's first 4 KB (0x400000)...\n");
        flash_sector_erase(0x400000UL);
        say("Done. The update image's sync word is gone: at the next power-on "
            "recovery finds no bitstream in the slot and stays. VARSITY UPDATE "
            "writes a new image.\n");
    }

    ext_end();
    return rc;
}

static int cmd_set(int argc, char *argv[])
{
    unsigned char val;

    if (argc < 3) {
        say("VARSITY: SET needs a hex byte (e.g. VARSITY SET 03)\n");
        return 1;
    }
    if (!parse_hex_byte(argv[2], &val)) {
        say("VARSITY: bad hex byte '%s'\n", argv[2]);
        return 1;
    }
    apply(val);
    return 0;
}

/* UPDATE [file] [/Y]: write a new update image into the update slot of the
   config flash, from a .VUP made by vupack.py -- no JTAG needed. The file is
   fully decompressed and CRC-checked before anything is erased; then the
   slot (0x400000) is erased, programmed and read back to verify. Only the
   update slot is ever written: the recovery image at 0x000000 stays intact,
   so if anything goes wrong the board still boots (into recovery) and the
   update can be run again. */
static int upd_last = -1;
static unsigned long upd_t_prog;         /* BIOS tick when programming began */
static unsigned long upd_t_read, upd_t_dec;  /* ... reading the file / decompressing began */

/* BIOS timer ticks since midnight (18.2 per second). */
static unsigned long ticks(void)
{
    return *(unsigned long far *) MK_FP(0x0040, 0x006C);
}

/* Print a tick interval as seconds with one decimal. */
static void say_secs(const char *what, unsigned long t0, unsigned long t1)
{
    unsigned long d = (t1 - t0) * 100UL / 182UL;           /* tenths of a second */
    say("  %s %lu.%lu s\n", what, d / 10UL, d % 10UL);
}

static void upd_progress(int phase, unsigned long done, unsigned long total)
{
    int pct = (int)((done * 100UL) / total);
    const char *name = phase == 'R' ? "reading file     " : phase == 'C' ? "checking file    " :
                       phase == 'E' ? "erasing slot     " : "writing+verifying";
    if (phase != upd_last) {
        if (upd_last != -1) say("\n");
        if (phase == 'R') upd_t_read = ticks();
        if (phase == 'C') upd_t_dec = ticks();
        if (phase == 'P') upd_t_prog = ticks();
        upd_last = phase;
    }
    say("\r  %s %3d%%", name, pct);
    fflush(stdout);
}

static int yes(const char *q)
{
    int c;
    say("%s [Y/N] ", q);
    fflush(stdout);
    do { c = toupper(getch()); } while (c != 'Y' && c != 'N');
    say("%c\n", c);
    return c == 'Y';
}

static int cmd_update(int argc, char *argv[])
{
    const char *path = "UPDATE.VUP";
    int i, assume_yes = 0, rc;
    unsigned long t0, t1, t2, mem_kb;
    vup_hdr h;
    char a[8];

    for (i = 2; i < argc; i++) {
        upcase(a, argv[i], sizeof(a));
        if (!strcmp(a, "/Y")) assume_yes = 1;
        else path = argv[i];
    }

    /* Fast mode for the whole update (decompression, CRC and the flash
       loops are CPU-bound); ext_end() puts back what was there. */
    if (!ext_begin("UPDATE")) return 1;
    wrmsr(0, ext_saved | FEAT_FASTBOTH | FEAT_EXTPREFIX);

    say("Update file %s\n", path);
    vup_progress = upd_progress;
    upd_last = -1;
    mem_kb = big_left() / 1024;   /* for the message if the image doesn't fit */
    t0 = upd_t_read = upd_t_dec = ticks();
    rc = vup_check(path, &h);
    t1 = ticks();
    if (rc != VUP_OK) {
        say("\nVARSITY: UPDATE: %s -- nothing was written.\n", vup_strerror(rc));
        ext_end();
        return 1;
    }
    say("\n  checked: CRC %08lX OK\n", h.crc);
    say("  size:    %lu bytes\n", h.len);
    say("  part:    %s\n", h.part);
    say("  built:   %s\n", h.label[0] ? h.label : "?");
    if (vup_inmem) {
        say_secs("reading file took", upd_t_read, upd_t_dec);
        say_secs("decompress+check took", upd_t_dec, t1);
    }
    else say_secs("check took", t0, t1);
    if (vup_buffered)
        say("  image held in memory (no more floppy reads)\n");
    else if (vup_ram_bad)
        say("  WARNING: the copy in memory did not read back correctly (RAM fault?) -- "
            "decompressing again while writing\n");
    else
        say("  not enough memory for the image (%lu KB free, %lu KB needed%s): %s\n",
            mem_kb, (h.len + 1023) / 1024, mem_kb < 128 ? "; JRCONFIG.SYS loaded?" : "",
            vup_inmem ? "decompressing again while writing" : "the file is read again while writing");

    if (!assume_yes &&
        !yes("Write it to the update slot? (the recovery image is not touched)")) {
        ext_end();
        return 1;
    }

    upd_last = -1;
    t1 = ticks();
    upd_t_prog = t1;
    rc = vup_write(path, &h);
    t2 = ticks();
    if (rc != VUP_OK) {
        say("\nVARSITY: UPDATE FAILED: %s\n", vup_strerror(rc));
        if (rc == VUP_E_VERIFY && vup_bad_addr)
            say("  first difference at 0x%06lX: read %02X, expected %02X\n",
                   vup_bad_addr, vup_bad_got, vup_bad_want);
        if (rc == VUP_E_PROTECT || rc == VUP_E_WEL || rc == VUP_E_TIMEOUT)
            say("  flash status register: 0x%02X\n", vup_status);
        say("The recovery image is intact. If the update slot is now damaged the "
            "board falls back to recovery on the next boot; run UPDATE again.\n");
        ext_end();
        return 1;
    }
    say("\nUpdate written and verified.\n");
    say_secs("erase took", t1, upd_t_prog);
    say_secs("write+verify took", upd_t_prog, t2);

    /* From recovery a warm reboot may not reach the new image (after a
       failed update boot the FPGA only warm-reboots into recovery until the
       power is cycled), and nothing tells the two cases apart; a
       power-cycle always works. From the update image it is fine. */
    if (in_recovery()) {
        say("Power-cycle the PCjr to start the new update image.\n");
    } else if (assume_yes || yes("Reboot into the new update image now?")) {
        say("Rebooting into the update image...\n");
        fflush(stdout);
        wrmsr(1, 1);                 /* boot-control MSR: IPROG to the update slot */
        say("VARSITY: reboot did not take effect.\n");
    } else {
        say("It takes effect on the next power-on (or VARSITY REBOOT UPDATE).\n");
    }
    ext_end();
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
    if (!strcmp(cmd, "FLASH")) return cmd_flash(argc, argv);
    if (!strcmp(cmd, "UPDATE")) return cmd_update(argc, argv);
    if (!strcmp(cmd, "SET"))  return cmd_set(argc, argv);

    say("VARSITY: unknown command '%s' (try VARSITY ?)\n", argv[1]);
    return 1;
}
