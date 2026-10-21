"""
A simulated JTAG link + board for exercising pinshort without hardware.

SimLink models the TAP at the register level (IR select; DR capture, shift,
update) for IDCODE, BYPASS, SAMPLE/PRELOAD and EXTEST, using the BSDL cell
map. Board models what is on each FPGA pin of the ICM Varsity:

  strength 3  rails (GND, +3V3; +1V2 reads as an indeterminate level)
  strength 2  FPGA output drivers (from the EXTEST update register), the
              U4 outputs, the 100 MHz oscillator
  strength 1  4.7k strap/pull resistors, resistive bridges ("leaks")
  strength .5 Spartan-6 PULL1 disable-result on DONE/INIT/M0/M1, LEDs
              (cathode on the pin, anode to 3V3 -> indeterminate level)
  none        floating: the node keeps its last value (pad capacitance)

Equal-strength drivers that disagree read back at random, as two CMOS
outputs fighting over one node do. A hard short merges two pins into one
node; a leak lets a driven pin pull a weakly held neighbour.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import random

import board as B

X = 'X'


class Board(object):
    def __init__(self, dev, shorts=(), leaks=(), rng=None, u4=None, opens=(), sram=True):
        self.dev = dev
        # opens: FPGA pins whose solder joint is open -- the pad is cut off
        # from its net (the FPGA reads its own pad; the board never sees it).
        self.opens = set(opens)
        self.sram = sram
        self.mem = {}
        self.pad_val = {}
        by_net = {n: p for p, n in B.NETS.items() if n}
        self.sram_a = [by_net['SRAM_A%d' % i] for i in range(19)]
        self.sram_d = [by_net['SRAM_D%d' % i] for i in range(8)]
        self.sram_ce, self.sram_oe, self.sram_we = by_net['SRAM_CE_n'], by_net['SRAM_OE_n'], by_net['SRAM_WE_n']
        self.rng = rng or random.Random(1)
        self.parent = {p: p for p in range(1, B.PACKAGE_PINS + 1)}
        for a, b in shorts:
            self._union(a, b)
        self.leaks = list(leaks)
        self.u4 = dict(u4 or {43: 0, 44: 0, 45: 0, 46: 'clk', 47: 0, 48: 1})
        self.node_val = {}
        self.fixed = {}           # pin -> [(strength, value)]
        for p in range(1, B.PACKAGE_PINS + 1):
            net = B.NETS.get(p)
            src = []
            if net in B.RAILS:
                v = B.RAILS[net]
                src.append((3, 0 if v < 0.8 else (1 if v > 2.0 else X)))
            if net and net.startswith('LED'):
                src.append((0.5, X))
            self.fixed[p] = src
        for p, v in self.u4.items():
            self.fixed[p].append((2, v))
        self.fixed[84].append((2, 'clk'))
        for p, v in ((37, 1), (38, 1), (39, 1), (69, 1), (71, 1), (60, 0)):
            self.fixed[p].append((1, v))
        self.weak_pull = set()
        for pc in dev.ports.values():
            if pc.disrslt == 'PULL1':
                pin = dev.port_pins[pc.port][0]
                self.weak_pull.add(int(pin[1:]))

    def _find(self, p):
        while self.parent[p] != p:
            self.parent[p] = self.parent[self.parent[p]]
            p = self.parent[p]
        return p

    def _union(self, a, b):
        self.parent[self._find(a)] = self._find(b)

    def resolve(self, fpga):
        """fpga: {pin: 0|1|None} for pins the FPGA drives (None = released).
        Returns {pin: 0|1}: what each pin's input buffer sees. With the SRAM
        modelled (CY62148: CE#, OE#, WE#; level-sensitive write), the SRAM
        drives D[7:0] while selected for read and latches them while WE# is
        low."""
        net = self._resolve(fpga, {})
        if self.sram and net[self.sram_ce] == 0:
            addr = sum(net[p] << i for i, p in enumerate(self.sram_a))
            if net[self.sram_we] == 0:
                self.mem[addr] = sum(net[p] << i for i, p in enumerate(self.sram_d))
            elif net[self.sram_oe] == 0:
                word = self.mem.get(addr, 0xFF)
                net = self._resolve(fpga, {p: (word >> i) & 1 for i, p in enumerate(self.sram_d)})
        out = dict(net)
        for p in self.opens:                # the FPGA only ever sees its own pad
            v = fpga.get(p)
            if v is None:
                v = self.pad_val.get(p, self.rng.randint(0, 1))
            self.pad_val[p] = v
            out[p] = v
        return out

    def _resolve(self, fpga, external):
        nodes = {}
        for p in range(1, B.PACKAGE_PINS + 1):
            nodes.setdefault(self._find(p), []).append(p)

        def drivers(members):
            src = []
            for p in members:
                src += self.fixed[p]
                if p in external:
                    src.append((2, external[p]))
                v = None if p in self.opens else fpga.get(p)
                if v is not None:
                    src.append((2, v))
                elif p in self.weak_pull and p not in self.opens:
                    src.append((0.5, 1))
            return src

        def settle(src):
            if not src:
                return None, 0
            top = max(s for s, _ in src)
            vals = set(v for s, v in src if s == top)
            vals = set(self.rng.randint(0, 1) if v in (X, 'clk') else v for v in vals)
            if len(vals) == 1:
                return vals.pop(), top
            return self.rng.randint(0, 1), top

        level = {}
        strength = {}
        for root, members in nodes.items():
            v, s = settle(drivers(members))
            level[root], strength[root] = v, s
        for a, b in self.leaks:
            ra, rb = self._find(a), self._find(b)
            for x, y in ((ra, rb), (rb, ra)):
                if strength[y] >= 2 and strength[x] < 1:
                    level[x], strength[x] = level[y], 1
        out = {}
        for root, members in nodes.items():
            v = level[root]
            if v is None:
                v = self.node_val.get(root)
                if v is None:
                    v = self.rng.randint(0, 1)
            self.node_val[root] = v
            for p in members:
                out[p] = v
        return out

    def jtag_partner(self, jpin):
        """The (pin) shorted to a JTAG pin, if any."""
        r = self._find(jpin)
        for p in range(1, B.PACKAGE_PINS + 1):
            if p != jpin and self._find(p) == r:
                return p
        return None


class SimLink(object):
    def __init__(self, dev, board, rng=None, capture_outputs=False):
        self.capture_outputs = capture_outputs     # contrary to the BSDL, for tests
        self.dev = dev
        self.board = board
        self.rng = rng or random.Random(2)
        self.op = dev.opcodes['IDCODE']
        self.bsr_shift = 0
        self.bsr_update = dev.safe_vector()
        self.idcode = (0x2 << 28) | (dev.idcode[0] & 0x0FFFFFFF)
        self.ir_len = dev.ir_len

    def _extest(self):
        return self.op == self.dev.opcodes['EXTEST']

    def fpga_drive(self):
        out = {}
        if not self._extest():
            return out
        v = self.bsr_update
        for pc in self.dev.ports.values():
            if pc.output is None or pc.control is None:
                continue
            pin = int(self.dev.port_pins[pc.port][0][1:])
            en = ((v >> pc.control) & 1) != pc.disval
            out[pin] = ((v >> pc.output) & 1) if en else None
        return out

    def ir(self, opcode):
        self.op = opcode

    def reset(self):
        self.op = self.dev.opcodes['IDCODE']

    def capture(self):
        """Capture-DR for the selected register: (length, contents)."""
        d = self.dev
        if self.op == d.opcodes['IDCODE']:
            return 32, self.idcode
        if self.op == d.opcodes['BYPASS']:
            return 1, 0
        if self.op not in (d.opcodes['SAMPLE'], d.opcodes['EXTEST']):
            return 1, 0
        pads = self.board.resolve(self.fpga_drive())
        reg = self.bsr_shift
        for pc in d.ports.values():
            if pc.input is None:
                continue
            pin = int(d.port_pins[pc.port][0][1:])
            reg = (reg & ~(1 << pc.input)) | (pads[pin] << pc.input)
        if not self._extest() or self.capture_outputs:
            # SAMPLE captures the (unconfigured) core's output/enable too
            for pc in d.ports.values():
                if pc.output is not None:
                    reg &= ~(1 << pc.output)
                if pc.control is not None:
                    reg = (reg | (1 << pc.control)) if pc.disval else (reg & ~(1 << pc.control))
        return d.bsr_len, reg

    def update(self, length, reg):
        """Update-DR. (The BSR shift stage keeps its contents between scans.)"""
        if length == self.dev.bsr_len:
            self.bsr_shift = reg
            self.bsr_update = reg

    def dr(self, nbits, value):
        drive = self.fpga_drive()
        tdi_p = self.board.jtag_partner(110)
        tdo_p = self.board.jtag_partner(106)
        L, reg = self.capture()
        out = 0
        for t in range(nbits):
            o = reg & 1
            i = (value >> t) & 1
            if tdo_p is not None and drive.get(tdo_p) is not None and drive[tdo_p] != o:
                o = self.rng.randint(0, 1)
            if tdi_p is not None and drive.get(tdi_p) is not None and drive[tdi_p] != i:
                i = self.rng.randint(0, 1)
            out |= o << t
            reg = (reg >> 1) | (i << (L - 1))
        self.update(L, reg)
        return out

    def close(self):
        pass
