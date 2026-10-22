#!/usr/bin/env python3
"""
Self-test for bootjtag: the commands against a fake link that records every
scan and answers CFG_OUT / USER1 reads from a model (no hardware).

    python3 tools/bootjtag/test_bootjtag.py

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import contextlib
import io
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bootjtag as bj                                       # noqa: E402

bj.time.sleep = lambda s: None


def words_in(nbits, value):
    """The 16-bit words a CFG_IN scan carried (inverse of bj.cfg_in)."""
    s = format(value, '0%db' % nbits)[::-1]
    return [int(s[i:i + 16], 2) for i in range(0, nbits, 16)]


def bits_out(words):
    """A CFG_OUT scan result carrying `words`, first word first."""
    s = ''.join(format(w, '016b') for w in words)
    return int(s[::-1], 2)


class FakeLink(object):
    """Models the config port: a Type-1 read of a register queues its value for
    the next CFG_OUT scan; FDRO reads return `frames`; USER1 returns `user1`."""

    def __init__(self, regs=None, user1=0, frames=()):
        self.regs = dict(regs or {})
        self.user1 = user1
        self.frames = list(frames)
        self.log = []
        self.op = None
        self.pending = []

    def ir(self, op):
        self.op = op
        self.log.append(('ir', op))

    def dr(self, nbits, value):
        if self.op == bj.IR_CFG_IN:
            w = words_in(nbits, value)
            self.log.append(('cfg_in', w))
            for k, x in enumerate(w):
                if x >> 11 == 0b00101:                      # Type-1 read
                    self.pending = [self.regs.get(x >> 5 & 0x3F, 0)] * (x & 0x1F)
                elif x == 0x4880:                           # Type-1 read FDRO + Type-2 count
                    self.pending = list(self.frames)
            return 0
        if self.op == bj.IR_CFG_OUT:
            n = nbits // 16
            out, self.pending = (self.pending + [0] * n)[:n], self.pending[n:]
            return bits_out(out)
        if self.op == bj.IR_USER1:
            return self.user1 & ((1 << nbits) - 1)
        return 0

    def cfg_writes(self):
        return [e[1] for e in self.log if e[0] == 'cfg_in']


def run(argv, link):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        bj.main(argv, link=link)
    return out.getvalue()


class Tests(unittest.TestCase):
    def test_cfg_in_msb_first(self):
        l = FakeLink()
        bj.cfg_in(l, [0x8001])
        self.assertEqual(l.log[0], ('ir', bj.IR_CFG_IN))
        self.assertEqual(l.cfg_writes(), [[0x8001]])

    def test_read_then_desync(self):
        l = FakeLink(regs={0x17: 0x00FF})
        self.assertEqual(bj.cfg_read(l, 0x17), 0x00FF)
        w = l.cfg_writes()
        self.assertEqual(w[0], [0xFFFF, 0xAA99, 0x5566, 0x2000, 0x2AE1, 0x2000, 0x2000, 0x2000, 0x2000])
        self.assertEqual(w[1], [0xFFFF, 0xAA99, 0x5566, 0x30A1, 0x000D, 0x2000, 0x2000])

    def test_status(self):
        dbg = (0xB007 | 4 << 16 | 1 << 19 | 1 << 20 | 5 << 22 | 1 << 29
               | 0x1234 << 32 | 1 << 545 | 1 << 546 | 1 << 547)
        l = FakeLink(regs={0x08: 0x3CEC, 0x20: 0x0001, 0x13: 0x0000, 0x14: 0x0340,
                           0x15: 0x0000, 0x16: 0x0300, 0x17: 0x0000}, user1=dbg)
        out = run(['status'], l)
        self.assertIn('STAT     3CEC   DONE=1', out)
        self.assertIn('IPROG since power-on: yes, to 0x400000', out)
        self.assertIn('update image cleared it (healthy)', out)
        self.assertIn('image          : update', out)
        self.assertIn('decision       : update image: cleared GENERAL5', out)
        self.assertIn('ICAP read      : GENERAL5=1234', out)
        self.assertIn('slot probe     : done=1 ok=1 attempts=1', out)
        self.assertEqual(l.log[-1], ('ir', bj.IR_BYPASS))

    def test_status_without_diagnostics(self):
        out = run(['status'], FakeLink(user1=0))
        self.assertIn('no diagnostics register (magic 0000)', out)

    def test_status_hex(self):
        out = run(['status', '--hex', 'dbg=%020X' % (0xB007 | 3 << 22 | 1 << 31)], None)
        self.assertIn('image          : recovery', out)
        self.assertIn('stayed: GENERAL5 >= MAX_TRIES', out)
        self.assertNotIn('slot probe', out)                # an 80-bit dump has no probe bytes

    def test_iprog(self):
        l = FakeLink(regs={0x08: 1 << 13})
        out = run(['iprog', '400000', '--g5', '2', '--mode', '0x2100'], l)
        self.assertEqual(l.cfg_writes()[0],
                         [0xFFFF, 0xFFFF, 0xAA99, 0x5566, 0x2000,
                          0x3261, 0x0000, 0x3281, 0x0340, 0x32A1, 0x0000, 0x32C1, 0x0300,
                          0x32E1, 0x0002, 0x3301, 0x2100, 0x30A1, 0x000E,
                          0x2000, 0x2000, 0x2000, 0x2000])
        self.assertIn('iprog done: STAT 2000 (DONE=1)', out)

    def test_jprogram_waits_for_done(self):
        l = FakeLink(regs={0x08: 1 << 13})
        out = run(['jprogram'], l)
        self.assertEqual(l.log[:2], [('ir', bj.IR_JPROGRAM), ('ir', bj.IR_BYPASS)])
        self.assertIn('jprogram done', out)

    def test_done_timeout(self):
        bj_time = bj.time.time
        t = [0.0]
        bj.time.time = lambda: t.__setitem__(0, t[0] + 1) or t[0]
        try:
            with self.assertRaises(SystemExit):
                run(['jprogram', '--timeout', '3'], FakeLink(regs={0x08: 0}))
        finally:
            bj.time.time = bj_time

    def test_imgid(self):
        nf = 3
        R = [(k * 7 + j) & 0xFFFF for k in range(nf) for j in range(bj.FW)]
        U = list(R)
        for j in range(bj.FW):
            U[bj.FW + j] ^= 0x5A5A                          # frame 1 differs
        bits = {}
        for name, w in (('recovery.bit', R), ('update.bit', U)):
            body = (b'\xff\xff\xaa\x99\x55\x66\x50\x60' + len(w).to_bytes(4, 'big')
                    + b''.join(x.to_bytes(2, 'big') for x in w))
            hdr = b'\x00\x09' + b'\x0f\xf0' * 4 + b'\x00\x00\x01'     # 13-byte preamble
            for key in b'abcd':
                hdr += bytes([key]) + (2).to_bytes(2, 'big') + b'x\x00'
            bits[name] = hdr + b'e' + len(body).to_bytes(4, 'big') + body
        self.assertEqual(bj.fdri(bj.bit_data(bits['update.bit'])), U)
        read_frames = bj.read_frames
        bj.read_frames = lambda p: bj.fdri(bj.bit_data(bits[os.path.basename(p)]))
        try:
            out = run(['imgid', 'build'], FakeLink(frames=[0] * bj.FW + U))
        finally:
            bj.read_frames = read_frames
        self.assertIn('only recovery.bit: 0, only update.bit: 1', out)
        self.assertIn('running: update', out)

if __name__ == '__main__':
    unittest.main()
