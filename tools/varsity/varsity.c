/*
 * VARSITY.C -- control utility for the ICM Varsity
 *
 * Dispatches feature subcommands. Each one ultimately writes the 8-bit
 * feature_reg register via a byte memory WRITE to physical address
 * 0xFFFF0, which the accelerator's bus-interface unit snoops
 * (rtl/biu_min.v):
 *
 *     bit 0  FAST CLOCK - full FPGA-speed core (no 8088 clock stretch)
 *     bit 1  FAST SRAM  - posted-write fast SRAM controller
 *     bit 2-7           - reserved
 *
 * 0xFFFF0 is the CPU reset vector (F000:FFF0) in ROM space: the BIU
 * snoops the write cycle and latches the byte; on a stock PC/PCjr the
 * write lands harmlessly on ROM. The register is WRITE-ONLY -- there is
 * no hardware read-back -- so this tool sets bits but cannot read the
 * current state; each subcommand writes the whole register.
 *
 * Usage:
 *   VARSITY                 show help
 *   VARSITY FAST [ON]       fast clock + fast SRAM     (writes 0x03)
 *   VARSITY FAST OFF        compatible 8088-timed mode (writes 0x00)
 *   VARSITY FAST CLK        fast clock only            (writes 0x01)
 *   VARSITY FAST SRAM       fast SRAM only             (writes 0x02)
 *   VARSITY SET NN          write raw feature byte NN (hex)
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

#define FEAT_FASTCLK   0x01
#define FEAT_FASTSRAM  0x02
#define FEAT_FASTBOTH  (FEAT_FASTCLK | FEAT_FASTSRAM)

static void usage(void)
{
    printf("VARSITY - ICM Varsity control\n\n");
    printf("  VARSITY FAST [ON]   enable fast mode (fast clock + fast SRAM)\n");
    printf("  VARSITY FAST OFF    return to compatible (8088-timed) mode\n");
    printf("  VARSITY FAST CLK    fast clock only\n");
    printf("  VARSITY FAST SRAM   fast SRAM only\n");
    printf("  VARSITY SET NN      write raw feature byte NN (hex)\n");
    printf("  VARSITY ?           this help\n\n");
    printf("Writes the feature_reg register at physical 0xFFFF0. On a\n");
    printf("machine without the accelerator this is a harmless no-op.\n");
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

/* Write the feature byte and report what it means. */
static void apply(unsigned char val)
{
    unsigned char far *p = (unsigned char far *) MK_FP(FEATURE_SEG, FEATURE_OFF);
    int first = 1;

    *p = val;

    printf("feature_reg <- 0x%02X  [", val);
    if (val & FEAT_FASTCLK)  { printf("fast-clock");                       first = 0; }
    if (val & FEAT_FASTSRAM) { printf(first ? "fast-sram" : " fast-sram"); first = 0; }
    if (first) printf("compatible");
    printf("]\n");
}

static int cmd_fast(int argc, char *argv[])
{
    char a[8];
    unsigned char val;

    if (argc < 3) {
        val = FEAT_FASTBOTH;
    } else {
        upcase(a, argv[2], sizeof(a));
        if      (!strcmp(a, "ON"))                       val = FEAT_FASTBOTH;
        else if (!strcmp(a, "OFF"))                      val = 0x00;
        else if (!strcmp(a, "CLK") || !strcmp(a, "CLOCK")) val = FEAT_FASTCLK;
        else if (!strcmp(a, "SRAM"))                     val = FEAT_FASTSRAM;
        else {
            printf("VARSITY: FAST: unknown option '%s' (ON|OFF|CLK|SRAM)\n", argv[2]);
            return 1;
        }
    }
    apply(val);
    return 0;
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
    if (!strcmp(cmd, "SET"))  return cmd_set(argc, argv);

    printf("VARSITY: unknown command '%s' (try VARSITY ?)\n", argv[1]);
    return 1;
}
