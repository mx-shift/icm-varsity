/*
 * Host test for vupd.h (VARSITY UPDATE core) against a W25Q128 model.
 *
 *   cc -std=c89 -Wall -o test_vupd test_vupd.c && ./test_vupd UPDATE.VUP update.bit
 *
 * The model behaves like real NOR: program only clears bits, a page program
 * wraps inside its 256-byte page, erase/program need WEL (set by WREN,
 * cleared after each), WIP stays busy for a few status polls, block
 * protection rejects writes. It starts with every byte of the chip holding a
 * known non-FF pattern (an "old image"), so a missing erase shows up.
 *
 * Copyright (c) 2026 Interim Computer Museum
 * SPDX-License-Identifier: MIT
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define FL_SIZE 0x1000000UL
static unsigned char *fl;
static int cs, wel, busy, bp, stuck_bit_addr_set;
static unsigned long stuck_addr;
static int cmd, nbytes;
static unsigned long addr;
static unsigned long erases, programs;
static int cs_violations;               /* writes outside the update slot */
static long power_cut_after = -1;       /* programs allowed before the "power" goes */

static void op_end(void)
{
    if (cmd == 0x02 && nbytes >= 4 && wel) { wel = 0; busy = 3; programs++; }
    cmd = 0; nbytes = 0;
}

static void flash_cs(int assert)
{
    if (assert && !cs) { cs = 1; cmd = 0; nbytes = 0; }
    else if (!assert && cs) { cs = 0; op_end(); }
}

static unsigned flash_xfer(unsigned b)
{
    unsigned out = 0xFF;
    b &= 0xFF;
    if (!cs) return 0xFF;
    if (nbytes == 0) {
        cmd = (int) b;
        nbytes = 1;
        if (cmd == 0x06 && !busy) wel = 1;
        if (cmd == 0x04) wel = 0;
        return 0xFF;
    }
    switch (cmd) {
    case 0x05:
        out = (unsigned)((busy ? 1 : 0) | (wel ? 2 : 0) | (bp ? 0x0C : 0));
        if (busy) busy--;
        break;
    case 0x9F:
        out = (nbytes == 1) ? 0xEF : (nbytes == 2) ? 0x40 : (nbytes == 3) ? 0x18 : 0;
        break;
    case 0x03:
        if (nbytes <= 3) addr = (addr << 8) | b;
        else { out = fl[addr & (FL_SIZE - 1)]; addr++; }
        if (nbytes == 3) addr &= FL_SIZE - 1;
        break;
    case 0x02:
        if (nbytes <= 3) { addr = (addr << 8) | b; if (nbytes == 3) addr &= FL_SIZE - 1; }
        else if (wel && !busy && !bp && (power_cut_after < 0 || (long) programs < power_cut_after)) {
            unsigned long a = (addr & ~0xFFUL) | ((addr + (unsigned long)(nbytes - 4)) & 0xFFUL);
            if (a < 0x400000UL) cs_violations++;
            fl[a] &= (unsigned char) b;
            if (stuck_bit_addr_set && a == stuck_addr) fl[a] |= 0x01;
        }
        break;
    case 0xD8:
    case 0x20:
        addr = (addr << 8) | b;
        if (nbytes == 3 && wel && !busy && !bp) {
            unsigned long sz = (cmd == 0xD8) ? 0x10000UL : 0x1000UL;
            unsigned long a = (addr & (FL_SIZE - 1)) & ~(sz - 1);
            if (a < 0x400000UL) cs_violations++;
            memset(fl + a, 0xFF, sz);
            wel = 0; busy = 50; erases++;
        }
        break;
    }
    nbytes++;
    return out;
}

/* Free memory for the two buffers together (-1: no limit). check() frees
   both before each vup_check, so each check starts with all of it. */
static long mem_free = -1;
static unsigned long used_buf, used_z;

#define VUP_HAVE_BUF
static unsigned char *hostbuf;
static int use_buf;
static unsigned long buf_reads_from_file;
static int vup_buf_alloc(unsigned long n)
{
    free(hostbuf);
    used_buf = 0;
    hostbuf = use_buf && (mem_free < 0 || used_z + n <= (unsigned long) mem_free) ? malloc(n) : 0;
    if (hostbuf) used_buf = n;
    return hostbuf != 0;
}
static long ram_fault = -1;         /* index whose stored byte gets corrupted */
static void vup_buf_write(unsigned long i, const unsigned char *b, unsigned n)
{
    memcpy(hostbuf + i, b, n);
    if (ram_fault >= (long) i && ram_fault < (long)(i + n)) hostbuf[ram_fault] ^= 0x40;
}
static void vup_buf_read(unsigned long i, unsigned char *b, unsigned n) { memcpy(b, hostbuf + i, n); }

#define VUP_HAVE_FILEBUF
static unsigned char *hostz;
static int use_filebuf;
static unsigned long vup_file_load(FILE *f, unsigned long n,
                                   void (*prog)(int, unsigned long, unsigned long))
{
    unsigned long got;
    free(hostz);
    used_z = 0;
    hostz = use_filebuf && (mem_free < 0 || used_buf + n <= (unsigned long) mem_free) ? malloc(n ? n : 1) : 0;
    if (!hostz) return 0;
    used_z = n;
    got = (unsigned long) fread(hostz, 1, n, f);
    if (prog) prog('R', got, n);
    return got;
}
static void vup_file_read(unsigned long off, unsigned char *b, unsigned n) { memcpy(b, hostz + off, n); }

#include "vupd.h"

static int check(const char *path, vup_hdr *h)
{
    free(hostbuf); hostbuf = 0; used_buf = 0;
    free(hostz); hostz = 0; used_z = 0;
    return vup_check(path, h);
}

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL: " __VA_ARGS__); printf("\n"); } \
                           else { printf("ok:   " __VA_ARGS__); printf("\n"); } } while (0)

static unsigned char *bit_data(const char *path, unsigned long *n)
{
    FILE *f = fopen(path, "rb");
    unsigned char *b;
    long sz;
    unsigned long p = 13;
    if (!f) { perror(path); exit(2); }
    fseek(f, 0, SEEK_END); sz = ftell(f); fseek(f, 0, SEEK_SET);
    b = malloc((size_t) sz);
    if (fread(b, 1, (size_t) sz, f) != (size_t) sz) exit(2);
    fclose(f);
    while (p < (unsigned long) sz) {
        int k = b[p++];
        if (k == 'e') {
            *n = ((unsigned long) b[p] << 24) | ((unsigned long) b[p+1] << 16) |
                 ((unsigned long) b[p+2] << 8) | b[p+3];
            return b + p + 4;
        }
        p += 2 + (((unsigned long) b[p] << 8) | b[p+1]);
    }
    exit(2);
}

static void fresh_flash(void)
{
    unsigned long i;
    for (i = 0; i < FL_SIZE; i++) fl[i] = (unsigned char)(0x5A ^ (i * 7));   /* "old image" */
    wel = busy = bp = 0; erases = programs = 0; cs_violations = 0; stuck_bit_addr_set = 0;
}

static int recovery_untouched(void)
{
    unsigned long i;
    for (i = 0; i < 0x400000UL; i++) if (fl[i] != (unsigned char)(0x5A ^ (i * 7))) return 0;
    return 1;
}

static int run_all(int argc, char **argv);

int main(int argc, char **argv)
{
    int rc;
    use_buf = 1; use_filebuf = 1;
    printf("--- file and image held in memory ---\n");
    rc = run_all(argc, argv);
    use_buf = 0; use_filebuf = 1;
    printf("\n--- file in memory, image decompressed again on every pass ---\n");
    rc |= run_all(argc, argv);
    use_buf = 0; use_filebuf = 0;
    printf("\n--- no buffers: streamed from the file on every pass ---\n");
    rc |= run_all(argc, argv);
    if (argc >= 3) {
        /* Room for the image but not for the image and the file: the image
           must get the memory, and the file is read only once. */
        vup_hdr h;
        FILE *f;
        if (vup_open(argv[1], &h, &f) == VUP_OK) {
            fclose(f);
            mem_free = (long)(h.len + h.clen / 2);
            use_buf = 1; use_filebuf = 1;
            printf("\n--- %ld bytes free: the image fits, not with the file ---\n", mem_free);
            rc |= run_all(argc, argv);
            mem_free = -1;
        }
    }
    return rc;
}

static int run_all(int argc, char **argv)
{
    vup_hdr h;
    unsigned long n, i, end;
    unsigned char *want;
    int rc;
    const char *bad = "test_vupd_bad.vup";
    FILE *in, *out;
    int c;
    long pos = 0;

    if (argc < 3) { fprintf(stderr, "usage: %s UPDATE.VUP update.bit\n", argv[0]); return 2; }
    fl = malloc(FL_SIZE);
    want = bit_data(argv[2], &n);

    /* 1. clean update */
    fresh_flash();
    rc = check(argv[1], &h);
    CHECK(rc == VUP_OK, "check passes (%s), %lu bytes, label '%s'", vup_strerror(rc), h.len, h.label);
    CHECK(h.len == n, "header length == update.bit data length (%lu)", n);
    CHECK(vup_buffered == use_buf, "image %s", use_buf ? "held in memory" : "streamed from the file");
    if (use_buf || use_filebuf) rename(argv[1], "test_vupd_moved.vup");   /* the flash passes */
    rc = vup_write(argv[1], &h);                                           /* must not need the file */
    if (use_buf || use_filebuf) rename("test_vupd_moved.vup", argv[1]);
    CHECK(rc == VUP_OK, "write+verify returns ok (%s)", vup_strerror(rc));
    CHECK(memcmp(fl + VUP_SLOT, want, n) == 0, "update slot == update.bit data");
    end = (VUP_SLOT + n + 0xFFFFUL) & ~0xFFFFUL;
    for (i = VUP_SLOT + n; i < end && fl[i] == 0xFF; i++) ;
    CHECK(i == end, "rest of the last erased block is FF");
    CHECK(fl[end] == (unsigned char)(0x5A ^ (end * 7)), "nothing past the last block touched");
    CHECK(recovery_untouched() && cs_violations == 0, "recovery region (0x000000-0x3FFFFF) untouched");
    CHECK(erases == 6 && programs == (n + 255) / 256, "6 block erases, %lu page programs", programs);

    /* 2. damaged file: rejected by the check, nothing erased */
    in = fopen(argv[1], "rb"); out = fopen(bad, "wb");
    while ((c = fgetc(in)) != EOF) { if (pos++ == 40000) c ^= 0x10; fputc(c, out); }
    fclose(in); fclose(out);
    fresh_flash();
    rc = check(bad, &h);
    CHECK(rc == VUP_E_CRC || rc == VUP_E_TRUNC, "damaged file rejected (%s)", vup_strerror(rc));
    CHECK(erases == 0 && programs == 0, "nothing erased or programmed for a damaged file");

    /* 3. truncated file */
    in = fopen(argv[1], "rb"); out = fopen(bad, "wb");
    pos = 0;
    while ((c = fgetc(in)) != EOF && pos++ < 50000) fputc(c, out);
    fclose(in); fclose(out);
    rc = check(bad, &h);
    CHECK(rc == VUP_E_TRUNC, "truncated file rejected (%s)", vup_strerror(rc));

    /* 4. wrong slot address in the header */
    in = fopen(argv[1], "rb"); out = fopen(bad, "wb");
    pos = 0;
    while ((c = fgetc(in)) != EOF) { if (pos == 6) c = 0x00; pos++; fputc(c, out); }   /* addr -> 0x000000 */
    fclose(in); fclose(out);
    rc = check(bad, &h);
    CHECK(rc == VUP_E_HEADER, "header pointing at the recovery slot rejected (%s)", vup_strerror(rc));

    /* 5. protected flash: refused before erasing */
    fresh_flash(); bp = 1;
    rc = check(argv[1], &h);
    rc = vup_write(argv[1], &h);
    CHECK(rc == VUP_E_PROTECT && erases == 0, "block-protected flash refused (%s)", vup_strerror(rc));

    /* 6. a stuck bit in the flash: verify catches it */
    fresh_flash(); stuck_bit_addr_set = 1; stuck_addr = VUP_SLOT + 12345;
    if (want[12345] & 1) stuck_addr = VUP_SLOT + 12346;
    rc = check(argv[1], &h);
    rc = vup_write(argv[1], &h);
    CHECK(rc == VUP_E_VERIFY && vup_bad_addr == stuck_addr, "stuck bit caught by verify at 0x%06lX (%s)",
          vup_bad_addr, vup_strerror(rc));

    /* 7. a RAM fault in the in-memory copy: detected, falls back to streaming */
    if (use_buf) {
        fresh_flash(); ram_fault = 200000;
        rc = check(argv[1], &h);
        CHECK(rc == VUP_OK && !vup_buffered && vup_ram_bad, "RAM fault in the buffer detected, falls back to streaming");
        rc = vup_write(argv[1], &h);
        CHECK(rc == VUP_OK && memcmp(fl + VUP_SLOT, want, n) == 0, "and the streamed write is still correct");
        ram_fault = -1;
    }

    /* 8. power cut mid-update: the slot must have no sync word (recovery won't boot it) */
    {
        long cuts[3] = {1, 600, 1331};
        int k;
        for (k = 0; k < 3; k++) {
            unsigned long j;
            int sync = 0;
            fresh_flash(); power_cut_after = cuts[k];
            rc = check(argv[1], &h);
            rc = vup_write(argv[1], &h);
            for (j = 0; j + 3 < 64; j++)
                if (fl[VUP_SLOT + j] == 0xAA && fl[VUP_SLOT + j + 1] == 0x99 &&
                    fl[VUP_SLOT + j + 2] == 0x55 && fl[VUP_SLOT + j + 3] == 0x66) sync = 1;
            CHECK(rc != VUP_OK && !sync, "power cut after %ld pages: update fails, no sync word in the slot", cuts[k]);
        }
        power_cut_after = -1;
        fresh_flash();
        rc = check(argv[1], &h);
        rc = vup_write(argv[1], &h);
        CHECK(rc == VUP_OK && fl[VUP_SLOT + 0x10] == 0xAA && memcmp(fl + VUP_SLOT, want, n) == 0,
              "uninterrupted update: sync word committed, slot == image");
    }

    remove(bad);
    printf(failures ? "\n%d FAILURE(S)\n" : "\nALL PASS\n", failures);
    (void) buf_reads_from_file;
    return failures ? 1 : 0;
}
