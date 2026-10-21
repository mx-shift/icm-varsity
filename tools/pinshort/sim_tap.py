"""
The simulated board behind a real TAP state machine, served over OpenOCD's
remote_bitbang protocol -- so the OpenOCD backend can be tested end to end
(openocd itself walks the TAP and shifts every bit) without hardware:

    python3 sim_tap.py --bsdl xc6slx9_tqg144.bsd --port 4444 [--short 22,23 ...]
    pinshort.py --openocd-command "adapter driver remote_bitbang" \\
                --openocd-command "remote_bitbang host localhost" \\
                --openocd-command "remote_bitbang port 4444"

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import argparse
import random
import socket
import threading

import bsdl
import sim

# IEEE 1149.1 TAP states and their (tms=0, tms=1) successors
TLR, RTI, SEL_DR, CAP_DR, SH_DR, EX1_DR, PAU_DR, EX2_DR, UPD_DR, \
    SEL_IR, CAP_IR, SH_IR, EX1_IR, PAU_IR, EX2_IR, UPD_IR = range(16)
NEXT = {
    TLR: (RTI, TLR), RTI: (RTI, SEL_DR),
    SEL_DR: (CAP_DR, SEL_IR), CAP_DR: (SH_DR, EX1_DR), SH_DR: (SH_DR, EX1_DR),
    EX1_DR: (PAU_DR, UPD_DR), PAU_DR: (PAU_DR, EX2_DR), EX2_DR: (SH_DR, UPD_DR),
    UPD_DR: (RTI, SEL_DR),
    SEL_IR: (CAP_IR, TLR), CAP_IR: (SH_IR, EX1_IR), SH_IR: (SH_IR, EX1_IR),
    EX1_IR: (PAU_IR, UPD_IR), PAU_IR: (PAU_IR, EX2_IR), EX2_IR: (SH_IR, UPD_IR),
    UPD_IR: (RTI, SEL_DR),
}


class Loopback(object):
    """No board, just a wire from TDI, TCK or TMS to TDO (for --loopback)."""
    def __init__(self, line='tdi'):
        self.line = line
        self.v = {'tck': 0, 'tms': 0, 'tdi': 1}

    def clock(self, tck, tms, tdi):
        self.v = {'tck': tck, 'tms': tms, 'tdi': tdi}

    def tdo(self):
        return self.v[self.line]


class Tap(object):
    def __init__(self, link):
        self.link = link
        self.ir_len = link.ir_len
        self.state = TLR
        self.tck = 0
        self.reg = 0
        self.len = 1
        self.link.reset()

    def tdo(self):
        if self.state in (SH_DR, SH_IR):
            return self.reg & 1
        return 1

    def clock(self, tck, tms, tdi):
        rising = tck and not self.tck
        self.tck = tck
        if not rising:
            return
        st = self.state
        if st == CAP_DR:
            self.len, self.reg = self.link.capture()
        elif st == CAP_IR:
            self.len, self.reg = self.ir_len, 0b000001     # 1149.1: LSBs 01
        elif st in (SH_DR, SH_IR):
            self.reg = (self.reg >> 1) | (tdi << (self.len - 1))
        nxt = NEXT[st][tms]
        if nxt == UPD_DR:
            self.link.update(self.len, self.reg)
        elif nxt == UPD_IR:
            self.link.ir(self.reg)
        elif nxt == TLR:
            self.link.reset()
        self.state = nxt


def serve(link, port, ready=None, loopback=False):
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(('localhost', port))
    srv.listen(1)
    if ready:
        ready.set()
    conn, _ = srv.accept()
    tap = Loopback(loopback) if loopback else Tap(link)
    buf = b''
    try:
        while True:
            data = conn.recv(65536)
            if not data:
                break
            out = bytearray()
            for ch in data:
                c = chr(ch)
                if '0' <= c <= '7':
                    v = ord(c) - ord('0')
                    tap.clock((v >> 2) & 1, (v >> 1) & 1, v & 1)
                elif c == 'R':
                    out += b'1' if tap.tdo() else b'0'
                elif c == 'Q':
                    return
                elif c in 'rstu':           # trst/srst; no TRST pin on J1
                    pass
            if out:
                conn.sendall(bytes(out))
    finally:
        conn.close()
        srv.close()


def start_thread(link, port, loopback=False):
    ready = threading.Event()
    t = threading.Thread(target=serve, args=(link, port, ready, loopback), daemon=True)
    t.start()
    ready.wait(5)
    return t


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--bsdl', required=True)
    ap.add_argument('--port', type=int, default=4444)
    ap.add_argument('--short', action='append', default=[])
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--loopback', nargs='?', const='tdi', choices=('tdi', 'tck', 'tms'),
                    help='no board: TDO wired to TDI (default), TCK or TMS')
    a = ap.parse_args()
    dev = bsdl.load(a.bsdl)
    shorts = [tuple(int(x) for x in s.split(',')) for s in a.short]
    link = sim.SimLink(dev, sim.Board(dev, shorts=shorts, rng=random.Random(a.seed)))
    serve(link, a.port, loopback=a.loopback)


if __name__ == '__main__':
    main()
