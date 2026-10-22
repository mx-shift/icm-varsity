#!/usr/bin/env python3
"""
vupack -- package an update bitstream for VARSITY UPDATE.

    vupack.py build/update.bit [UPDATE.VUP] [--check-mcs-bin build/icm_varsity.bin]

Reads the UPDATE image's .bit (built with UPDATE_IMAGE -- not recovery.bit),
strips the .bit header, and writes an 8.3-friendly .VUP file: a 64-byte header
plus the configuration data LZSS-compressed (Okumura: 4 KB window, 18-byte max
match) so it fits on the boot floppy next to VARSITY.EXE. VARSITY UPDATE
decompresses it, checks the CRC, and writes it to the update slot at
0x400000 -- the same bytes promgen puts there in the merged image.

Header (little-endian):
    0  4  magic "VUP1"
    4  4  flash address (0x400000, the update slot)
    8  4  data length
   12  4  CRC-32 of the data (zlib/IEEE)
   16  4  compressed length
   20 12  part name from the .bit header, NUL-padded ("6slx9tqg144")
   32 32  label: build date and time from the .bit header, NUL-padded

--check-mcs-bin cross-checks the data against the merged 16 MB flash image
(the slot region must match byte for byte, followed by erased flash).

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import argparse
import struct
import sys
import zlib

MAGIC = b'VUP1'
SLOT = 0x400000
PART = b'6slx9tqg144'

N, F, THRESHOLD = 4096, 18, 2       # Okumura LZSS


def parse_bit(blob):
    """Xilinx .bit: 13-byte preamble, then fields a..d (2-byte length, NUL-
    terminated string) and e (4-byte length + configuration data)."""
    if blob[:2] != b'\x00\x09' or blob[13:14] != b'a':
        raise ValueError('not a Xilinx .bit file')
    p = 13
    fields = {}
    while p < len(blob):
        key = chr(blob[p])
        p += 1
        if key == 'e':
            n = int.from_bytes(blob[p:p + 4], 'big')
            p += 4
            return fields, blob[p:p + n]
        n = int.from_bytes(blob[p:p + 2], 'big')
        p += 2
        fields[key] = blob[p:p + n].rstrip(b'\0')
        p += n
    raise ValueError('.bit has no data field')


def lzss_compress(data):
    """Okumura-compatible LZSS. A flag byte (LSB first) precedes each group of
    8 items: 1 = literal byte, 0 = match (2 bytes: ring position low 8 bits,
    then high 4 bits << 4 | (length - THRESHOLD - 1)). Ring positions are
    (stream offset + N - F) mod N, as in the original decoder; matches only
    ever refer back into real data."""
    out = bytearray()
    heads = {}
    n = len(data)
    i = 0
    while i < n:
        flag_pos = len(out)
        out.append(0)
        flags = 0
        for bit in range(8):
            if i >= n:
                break
            best_len, best_pos = 0, 0
            if i + THRESHOLD < n:
                key = data[i:i + 3]
                cands = heads.get(key, ())
                for j in reversed(cands):
                    if i - j > N - F:          # keep the source out of the lookahead
                        break
                    L = 0
                    while L < F and i + L < n and data[j + L] == data[i + L]:
                        L += 1
                    if L > best_len:
                        best_len, best_pos = L, j
                        if L == F:
                            break
            if best_len > THRESHOLD:
                r = (best_pos + N - F) % N
                out.append(r & 0xFF)
                out.append(((r >> 4) & 0xF0) | (best_len - THRESHOLD - 1))
                step = best_len
            else:
                flags |= 1 << bit
                out.append(data[i])
                step = 1
            for k in range(i, min(i + step, n - 2)):
                lst = heads.setdefault(data[k:k + 3], [])
                lst.append(k)
                if len(lst) > 64:
                    del lst[0]
            i += step
        out[flag_pos] = flags
    return bytes(out)


def lzss_decompress(comp, n_out):
    """Reference decoder (same algorithm as varsity's), for self-checking."""
    ring = bytearray(b' ' * N)
    r = N - F
    out = bytearray()
    p = 0
    while len(out) < n_out:
        flags = comp[p]
        p += 1
        for bit in range(8):
            if len(out) >= n_out:
                break
            if flags & (1 << bit):
                c = comp[p]
                p += 1
                out.append(c)
                ring[r] = c
                r = (r + 1) & (N - 1)
            else:
                lo, hi = comp[p], comp[p + 1]
                p += 2
                pos = lo | ((hi & 0xF0) << 4)
                ln = (hi & 0x0F) + THRESHOLD + 1
                for k in range(ln):
                    c = ring[(pos + k) & (N - 1)]
                    out.append(c)
                    ring[r] = c
                    r = (r + 1) & (N - 1)
    return bytes(out[:n_out])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('bit', help='update.bit (the UPDATE_IMAGE build)')
    ap.add_argument('out', nargs='?', default='UPDATE.VUP')
    ap.add_argument('--check-mcs-bin', metavar='BIN',
                    help='merged 16 MB flash image to cross-check the slot against')
    a = ap.parse_args(argv)

    fields, data = parse_bit(open(a.bit, 'rb').read())
    part = fields.get('b', b'')
    if part != PART:
        sys.exit('vupack: %s is for part %r, not %r' % (a.bit, part, PART))
    if data.find(b'\xaa\x99\x55\x66') < 0:
        sys.exit('vupack: no sync word in the configuration data')
    if a.check_mcs_bin:
        img = open(a.check_mcs_bin, 'rb').read()
        if img[SLOT:SLOT + len(data)] != data:
            sys.exit('vupack: %s does not match the update slot of %s -- wrong image '
                     '(recovery.bit?) or a different build' % (a.bit, a.check_mcs_bin))
        if set(img[SLOT + len(data):0x800000]) - {0xFF}:
            sys.exit('vupack: the merged image has more data in the update slot than %s' % a.bit)

    comp = lzss_compress(data)
    if lzss_decompress(comp, len(data)) != data:
        sys.exit('vupack: internal error: compression round-trip failed')
    label = (fields.get('c', b'') + b' ' + fields.get('d', b'')).strip()[:31]
    hdr = MAGIC + struct.pack('<IIII', SLOT, len(data), zlib.crc32(data) & 0xFFFFFFFF, len(comp))
    hdr += part.ljust(12, b'\0') + label.ljust(32, b'\0')
    assert len(hdr) == 64
    with open(a.out, 'wb') as f:
        f.write(hdr + comp)
    print('%s: %d bytes -> %d (%.0f%%), CRC-32 %08X, slot 0x%06X, built %s'
          % (a.out, len(data), len(comp), 100.0 * len(comp) / len(data),
             zlib.crc32(data) & 0xFFFFFFFF, SLOT, label.decode()))


if __name__ == '__main__':
    main()
