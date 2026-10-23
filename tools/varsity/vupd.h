/*
 * VUPD.H -- the VARSITY UPDATE core: read a .VUP update file (see vupack.py)
 *           and write it to the update slot of the W25Q128 config flash.
 *
 * Portable C89 (16-bit int safe, no // comments) so the very same code is
 * unit-tested on the host against a W25Q128 model (test_vupd.c) before it
 * ever touches a board. The includer provides the SPI primitives:
 *
 *     static void     flash_cs(int assert);     assert = CS# low
 *     static unsigned flash_xfer(unsigned b);   shift a byte out, return the byte in
 *
 * and, optionally (VUP_HAVE_BLOCK), faster versions of the two page loops:
 *
 *     static void     flash_tx_block(const unsigned char *buf, unsigned n);
 *                         shift n bytes out
 *     static unsigned flash_rx_cmp(const unsigned char *buf, unsigned n, unsigned *got);
 *                         shift n bytes in, comparing with buf: returns the index
 *                         of the first mismatch (n if none), *got = the byte read
 *
 * Safety: only addresses inside the update slot (0x400000-0x7FFFFF) are ever
 * erased or programmed. The recovery image at 0x000000 is never touched, so
 * an interrupted or bad update still leaves a bootable board (MultiBoot falls
 * back to recovery) and the update can simply be run again.
 *
 * Copyright (c) 2026 Interim Computer Museum
 * SPDX-License-Identifier: MIT
 */

#define VUP_SLOT       0x400000UL
#define VUP_SLOT_END   0x800000UL
#define VUP_HDR_LEN    64
#define VUP_PART       "6slx9tqg144"
#define VUP_BLOCK      0x10000UL        /* 64 KB block erase (D8) */
#define VUP_PAGE       256              /* page program (02) */
#define VUP_JEDEC      0xEF4018UL       /* Winbond W25Q128 */

#define LZ_N  4096                      /* Okumura LZSS, as written by vupack.py */
#define LZ_F  18
#define LZ_T  2

/* errors */
#define VUP_OK          0
#define VUP_E_OPEN      1
#define VUP_E_HEADER    2
#define VUP_E_TRUNC     3
#define VUP_E_CRC       4
#define VUP_E_JEDEC     5
#define VUP_E_PROTECT   6
#define VUP_E_WEL       7
#define VUP_E_TIMEOUT   8
#define VUP_E_VERIFY    9

typedef struct {
    unsigned long addr, len, crc, clen;
    char part[13];
    char label[33];
} vup_hdr;

typedef struct {
    FILE          *f;
    unsigned       r, flags, mpos, mlen;
    unsigned long  left;
    unsigned       ip, iend;        /* position / fill of lz_in */
    int            err;             /* the file ran out */
    int            mem;             /* input from the in-memory copy of the file */
    unsigned long  ipos;            /* next offset in it */
} lz_state;

/* The compressed file can be read into memory once, up front, in large
   reads (on the PCjr's floppy, reading it 512 bytes at a time was most of
   the check's time), and decompressed from there on every pass. An includer
   with the memory defines VUP_HAVE_FILEBUF and provides:
       static unsigned long vup_file_load(FILE *f, unsigned long n,
                                          void (*prog)(int, unsigned long, unsigned long));
           read up to n bytes from f (positioned just past the header) into
           memory, calling prog('R', done, n) as it goes; returns the bytes
           read, 0 if there is no memory for them (the file is then read
           directly)
       static void vup_file_read(unsigned long off, unsigned char *b, unsigned n);
           n <= 512 bytes of the loaded copy, from offset off               */
static int           vup_inmem;     /* the compressed file is in memory */
static unsigned long vup_inlen;     /* bytes of it */

static unsigned char  lz_ring[LZ_N];
static unsigned char  lz_in[512];   /* compressed input, read a block at a time */
static unsigned short vup_crc_lo[256], vup_crc_hi[256];   /* CRC-32 table, 16-bit halves */
static unsigned long  vup_bad_addr;     /* first mismatch, for VUP_E_VERIFY */
static unsigned       vup_bad_got, vup_bad_want;
static unsigned       vup_status;       /* last status register read */

/* progress: phase 'C'heck, 'E'rase, 'P'rogram+verify */
static void (*vup_progress)(int phase, unsigned long done, unsigned long total);

static void vup_crc_init(void)
{
    unsigned i, k;
    unsigned long c;
    for (i = 0; i < 256; i++) {
        c = i;
        for (k = 0; k < 8; k++)
            c = (c & 1UL) ? (0xEDB88320UL ^ (c >> 1)) : (c >> 1);
        vup_crc_lo[i] = (unsigned short)(c & 0xFFFFu);
        vup_crc_hi[i] = (unsigned short)(c >> 16);
    }
}

/* CRC-32 (zlib) over n bytes, kept as two 16-bit halves: on the 8088-class
   core 32-bit shifts and XORs are several instructions each. */
static unsigned long vup_crc_block(unsigned long crc, const unsigned char *p, unsigned n)
{
    unsigned short lo = (unsigned short)(crc & 0xFFFFu), hi = (unsigned short)(crc >> 16);
    unsigned i;
    while (n--) {
        i = (unsigned)((lo ^ *p++) & 0xFFu);
        lo = (unsigned short)((lo >> 8) | (hi << 8));
        hi = (unsigned short)(hi >> 8);
        lo ^= vup_crc_lo[i];
        hi ^= vup_crc_hi[i];
    }
    return ((unsigned long) hi << 16) | lo;
}

static unsigned long vup_le32(const unsigned char *p)
{
    return (unsigned long)p[0] | ((unsigned long)p[1] << 8) |
           ((unsigned long)p[2] << 16) | ((unsigned long)p[3] << 24);
}

/* Open a .VUP and validate its header; leaves the file positioned at the
   compressed data. */
static int vup_open(const char *path, vup_hdr *h, FILE **pf)
{
    unsigned char b[VUP_HDR_LEN];
    FILE *f = fopen(path, "rb");
    if (!f) return VUP_E_OPEN;
    if (fread(b, 1, VUP_HDR_LEN, f) != VUP_HDR_LEN || memcmp(b, "VUP1", 4) != 0) {
        fclose(f);
        return VUP_E_HEADER;
    }
    h->addr = vup_le32(b + 4);
    h->len  = vup_le32(b + 8);
    h->crc  = vup_le32(b + 12);
    h->clen = vup_le32(b + 16);
    memcpy(h->part, b + 20, 12);  h->part[12] = 0;
    memcpy(h->label, b + 32, 32); h->label[32] = 0;
    if (h->addr != VUP_SLOT || h->len == 0 || h->len > VUP_SLOT_END - VUP_SLOT ||
        strcmp(h->part, VUP_PART) != 0) {
        fclose(f);
        return VUP_E_HEADER;
    }
    *pf = f;
    return VUP_OK;
}

static void lz_start(lz_state *s, FILE *f, unsigned long len)
{
    memset(lz_ring, ' ', LZ_N);
    s->f = f;
    s->r = LZ_N - LZ_F;
    s->flags = 0;
    s->mlen = 0;
    s->left = len;
    s->ip = s->iend = 0;
    s->err = 0;
    s->mem = vup_inmem;
    s->ipos = 0;
}

/* Next compressed byte, or -1 if the file ran out. */
static int lz_in_byte(lz_state *s)
{
    if (s->ip == s->iend) {
#ifdef VUP_HAVE_FILEBUF
        if (s->mem) {
            s->iend = (vup_inlen - s->ipos < sizeof lz_in) ? (unsigned)(vup_inlen - s->ipos)
                                                           : (unsigned) sizeof lz_in;
            if (s->iend) vup_file_read(s->ipos, lz_in, s->iend);
            s->ipos += s->iend;
        } else
#endif
        s->iend = (unsigned) fread(lz_in, 1, sizeof lz_in, s->f);
        s->ip = 0;
        if (s->iend == 0) return -1;
    }
    return lz_in[s->ip++];
}

/* Decompress up to max more bytes into out; returns how many (fewer only at
   the end of the data, or if the file ran out: then s->err is set). The
   decoder state lives in locals in the loop -- this is the hot path of the
   UPDATE check on an 8088-class core. */
static unsigned lz_read(lz_state *s, unsigned char *out, unsigned max)
{
    unsigned r = s->r, flags = s->flags, mpos = s->mpos, mlen = s->mlen, n = 0;
    int c, lo, hi;

    if ((unsigned long) max > s->left) max = (unsigned) s->left;
    while (n < max) {
        if (mlen == 0) {
            if (((flags >>= 1) & 0x100u) == 0) {
                if ((c = lz_in_byte(s)) < 0) goto ran_out;
                flags = (unsigned) c | 0xFF00u;
            }
            if (flags & 1u) {
                if ((c = lz_in_byte(s)) < 0) goto ran_out;
                lz_ring[r] = (unsigned char) c;
                r = (r + 1) & (LZ_N - 1);
                out[n++] = (unsigned char) c;
                continue;
            }
            if ((lo = lz_in_byte(s)) < 0 || (hi = lz_in_byte(s)) < 0) goto ran_out;
            mpos = (unsigned) lo | (((unsigned) hi & 0xF0u) << 4);
            mlen = ((unsigned) hi & 0x0Fu) + LZ_T + 1;
        }
        c = lz_ring[mpos & (LZ_N - 1)];
        mpos++;
        mlen--;
        lz_ring[r] = (unsigned char) c;
        r = (r + 1) & (LZ_N - 1);
        out[n++] = (unsigned char) c;
    }
    goto done;
ran_out:
    s->err = 1;
done:
    s->r = r; s->flags = flags; s->mpos = mpos; s->mlen = mlen;
    s->left -= n;
    return n;
}

/* The image comes either from memory (decompressed once by vup_check) or,
   when no buffer is available, decompressed again from the file on every
   pass. An includer that can hold the whole image (a PCjr with the
   accelerator has 640 KB) defines VUP_HAVE_BUF and provides, for blocks of
   at most VUP_PAGE bytes:
       static int  vup_buf_alloc(unsigned long n);    nonzero on success
       static void vup_buf_write(unsigned long i, const unsigned char *b, unsigned n);
       static void vup_buf_read(unsigned long i, unsigned char *b, unsigned n);  */
static int vup_buffered;            /* set by a successful vup_check() */
static int vup_ram_bad;             /* the in-memory copy failed its CRC */

typedef struct {
    lz_state      lz;
    FILE         *f;
    unsigned long pos, len;
} vup_src;

static int vup_src_open(vup_src *s, const char *path, vup_hdr *h)
{
    int rc;
    s->pos = 0;
    s->len = h->len;
    s->f = 0;
    if (vup_buffered) return VUP_OK;
    if (vup_inmem) { lz_start(&s->lz, 0, h->len); return VUP_OK; }
    if ((rc = vup_open(path, h, &s->f)) != VUP_OK) return rc;
    lz_start(&s->lz, s->f, h->len);
    return VUP_OK;
}

/* Up to max (<= VUP_PAGE) next bytes of the image into b; returns how many
   (0 at the end, or if the file ran out). */
static unsigned vup_src_read(vup_src *s, unsigned char *b, unsigned max)
{
    unsigned n;
#ifdef VUP_HAVE_BUF
    if (vup_buffered) {
        n = (s->len - s->pos < (unsigned long) max) ? (unsigned)(s->len - s->pos) : max;
        if (n) vup_buf_read(s->pos, b, n);
        s->pos += n;
        return n;
    }
#endif
    return lz_read(&s->lz, b, max);
}

static void vup_src_close(vup_src *s)
{
    if (s->f) fclose(s->f);
    s->f = 0;
}

/* Pass 1, before touching the flash: the file must decompress to exactly
   h->len bytes with the right CRC. Keeps the image in memory when it can,
   so the flash passes don't have to read the floppy again. */
static int vup_check(const char *path, vup_hdr *h)
{
    static unsigned char chunk[VUP_PAGE];
    FILE *f;
    lz_state s;
    unsigned long crc = 0xFFFFFFFFUL, n = 0;
    unsigned k;
    int keep = 0, rc = vup_open(path, h, &f);
    vup_buffered = 0;
    vup_ram_bad = 0;
    vup_inmem = 0;
    if (rc) return rc;
    /* The image buffer first: holding the image is what saves the later
       floppy reads. The compressed copy only speeds up this one read of the
       file, so it gets whatever memory is left. */
#ifdef VUP_HAVE_BUF
    keep = vup_buf_alloc(h->len);
#endif
#ifdef VUP_HAVE_FILEBUF
    if (vup_progress) vup_progress('R', 0, h->clen);
    vup_inlen = vup_file_load(f, h->clen, vup_progress);
    vup_inmem = vup_inlen != 0;
#endif
    vup_crc_init();
    if (vup_progress) vup_progress('C', 0, h->len);
    lz_start(&s, f, h->len);
    while ((k = lz_read(&s, chunk, VUP_PAGE)) != 0) {
        crc = vup_crc_block(crc, chunk, k);
#ifdef VUP_HAVE_BUF
        if (keep) vup_buf_write(n, chunk, k);
#endif
        n += k;
        if ((n & 0x3FFFUL) == 0 && vup_progress) vup_progress('C', n, h->len);
    }
    fclose(f);
    if (vup_progress) vup_progress('C', n, h->len);
    if (s.err || n != h->len) return VUP_E_TRUNC;
    if ((crc ^ 0xFFFFFFFFUL) != h->crc) return VUP_E_CRC;
#ifdef VUP_HAVE_BUF
    if (keep) {
        /* Read the in-memory copy back before trusting it: a RAM fault must
           not end up in the flash. Fall back to streaming if it is wrong. */
        crc = 0xFFFFFFFFUL;
        for (n = 0; n < h->len; n += k) {
            k = (h->len - n < VUP_PAGE) ? (unsigned)(h->len - n) : VUP_PAGE;
            vup_buf_read(n, chunk, k);
            crc = vup_crc_block(crc, chunk, k);
        }
        if ((crc ^ 0xFFFFFFFFUL) != h->crc) { keep = 0; vup_ram_bad = 1; }
    }
#endif
    vup_buffered = keep;
    return VUP_OK;
}

/* ---- W25Q128 ---- */

static unsigned long vup_jedec(void)
{
    unsigned long id;
    flash_cs(1);
    flash_xfer(0x9F);
    id  = (unsigned long) flash_xfer(0) << 16;
    id |= (unsigned long) flash_xfer(0) << 8;
    id |= (unsigned long) flash_xfer(0);
    flash_cs(0);
    return id;
}

static unsigned vup_rdsr(void)
{
    unsigned st;
    flash_cs(1);
    flash_xfer(0x05);
    st = flash_xfer(0);
    flash_cs(0);
    vup_status = st;
    return st;
}

/* Wait for WIP to clear, with a bound so a dead flash can't hang the PCjr. */
static int vup_wait(void)
{
    unsigned long n;
    for (n = 0; n < 4000000UL; n++)
        if ((vup_rdsr() & 0x01u) == 0) return VUP_OK;
    return VUP_E_TIMEOUT;
}

static int vup_wren(void)
{
    flash_cs(1); flash_xfer(0x06); flash_cs(0);
    if ((vup_rdsr() & 0x02u) == 0) return VUP_E_WEL;     /* WEL didn't set */
    return VUP_OK;
}

#ifndef VUP_HAVE_BLOCK
static void flash_tx_block(const unsigned char *buf, unsigned n)
{
    while (n--) flash_xfer(*buf++);
}

static unsigned flash_rx_cmp(const unsigned char *buf, unsigned n, unsigned *got)
{
    unsigned i, b;
    for (i = 0; i < n; i++) {
        b = flash_xfer(0) & 0xFFu;
        if (b != buf[i]) { *got = b; return i; }
    }
    return n;
}
#endif

static void vup_addr(unsigned long a)
{
    flash_xfer((unsigned)((a >> 16) & 0xFFu));
    flash_xfer((unsigned)((a >> 8) & 0xFFu));
    flash_xfer((unsigned)(a & 0xFFu));
}

static int vup_in_slot(unsigned long a, unsigned long n)
{
    return a >= VUP_SLOT && a + n <= VUP_SLOT_END;
}

static int vup_erase64(unsigned long a)
{
    int rc;
    if ((a & (VUP_BLOCK - 1)) || !vup_in_slot(a, VUP_BLOCK)) return VUP_E_HEADER;
    if ((rc = vup_wren()) != VUP_OK) return rc;
    flash_cs(1); flash_xfer(0xD8); vup_addr(a); flash_cs(0);
    return vup_wait();
}

static int vup_program(unsigned long a, const unsigned char *buf, unsigned n)
{
    int rc;
    if (n == 0 || n > VUP_PAGE || ((a & (VUP_PAGE - 1)) + n) > VUP_PAGE || !vup_in_slot(a, n))
        return VUP_E_HEADER;
    if ((rc = vup_wren()) != VUP_OK) return rc;
    flash_cs(1);
    flash_xfer(0x02);
    vup_addr(a);
    flash_tx_block(buf, n);
    flash_cs(0);
    return vup_wait();
}

/* Program one page and read it straight back (READ 03). */
static int vup_prog_verify(unsigned long a, const unsigned char *buf, unsigned n)
{
    unsigned i, got = 0;
    int rc;
    if ((rc = vup_program(a, buf, n)) != VUP_OK) return rc;
    flash_cs(1);
    flash_xfer(0x03);
    vup_addr(a);
    i = flash_rx_cmp(buf, n, &got);
    flash_cs(0);
    if (i < n) {
        vup_bad_addr = a + i; vup_bad_got = got; vup_bad_want = buf[i];
        return VUP_E_VERIFY;
    }
    return VUP_OK;
}

/* Erase, then program and verify the update slot page by page, from a .VUP
   already checked by vup_check().

   The FIRST page -- it holds the bitstream's sync word -- is written LAST,
   once everything else is in and verified. The recovery boot manager only
   jumps to the update slot when it finds a sync word there (slot_probe.v),
   so an update interrupted at any point (power cut, crash) leaves a slot
   recovery will simply not boot, instead of a half-written image. Each page
   is compared against the source (already CRC-checked) as it is written. */
static int vup_write(const char *path, vup_hdr *h)
{
    static unsigned char page[VUP_PAGE], first[VUP_PAGE];
    vup_src s;
    unsigned long a, end, off;
    unsigned n, nfirst = 0;
    int rc;

    if (vup_jedec() != VUP_JEDEC) return VUP_E_JEDEC;
    if (vup_rdsr() & 0x7Cu) return VUP_E_PROTECT;            /* BP0-2, TB, SEC set */

    /* The first block goes first, so the old image's sync word is gone
       before anything else changes. */
    end = (h->addr + h->len + VUP_BLOCK - 1) & ~(VUP_BLOCK - 1);
    for (a = h->addr; a < end; a += VUP_BLOCK) {
        if ((rc = vup_erase64(a)) != VUP_OK) return rc;
        if (vup_progress) vup_progress('E', a + VUP_BLOCK - h->addr, end - h->addr);
    }

    if ((rc = vup_src_open(&s, path, h)) != VUP_OK) return rc;
    for (off = 0; off < h->len; off += n) {
        n = vup_src_read(&s, page, VUP_PAGE);
        if (n == 0) break;
        if (off == 0) {                                        /* hold back: committed last */
            memcpy(first, page, n);
            nfirst = n;
        }
        else if ((rc = vup_prog_verify(h->addr + off, page, n)) != VUP_OK) {
            vup_src_close(&s);
            return rc;
        }
        if (((off + n) & 0x3FFFUL) == 0 && vup_progress) vup_progress('P', off + n, h->len);
    }
    vup_src_close(&s);

    /* commit: the page with the sync word */
    if ((rc = vup_prog_verify(h->addr, first, nfirst)) != VUP_OK) return rc;
    if (vup_progress) vup_progress('P', h->len, h->len);
    return VUP_OK;
}

static const char *vup_strerror(int rc)
{
    switch (rc) {
    case VUP_OK:        return "ok";
    case VUP_E_OPEN:    return "cannot open the file";
    case VUP_E_HEADER:  return "not a VARSITY update file for this board (bad header, part or slot)";
    case VUP_E_TRUNC:   return "file is truncated or damaged";
    case VUP_E_CRC:     return "file CRC mismatch -- damaged copy";
    case VUP_E_JEDEC:   return "config flash is not the expected W25Q128 (JEDEC EF 40 18)";
    case VUP_E_PROTECT: return "config flash has block protection set";
    case VUP_E_WEL:     return "config flash ignored write-enable";
    case VUP_E_TIMEOUT: return "config flash stayed busy (timeout)";
    case VUP_E_VERIFY:  return "read-back does not match what was written";
    }
    return "unknown error";
}
