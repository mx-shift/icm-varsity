#!/usr/bin/env python3
"""
Self-tests for pinshort against the simulated board (sim.py).

    PINSHORT_BSDL=/path/to/xc6slx9_tqg144.bsd python3 test_pinshort.py

Without PINSHORT_BSDL the default BSDL locations in pinshort.py are tried
(ISE install, urjtag's data dir); the tests are skipped if none exists.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import io
import os
import random
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import board as B   # noqa: E402
import bsdl         # noqa: E402
import pinshort     # noqa: E402
import sim          # noqa: E402

BSDL_PATH = os.environ.get('PINSHORT_BSDL') or next(
    (p for p in pinshort.DEFAULT_BSDL if os.path.exists(p)), None)
UCF = os.path.join(HERE, '..', '..', 'constraints', 'icm_varsity.ucf')


def run(shorts=(), leaks=(), seed=1, sweep=True, u4=None, expect=None):
    dev = bsdl.load(BSDL_PATH)
    link = sim.SimLink(dev, sim.Board(dev, shorts=shorts, leaks=leaks, rng=random.Random(seed), u4=u4),
                       rng=random.Random(seed + 100))
    bs = pinshort.Bscan(dev, link, random.Random(seed + 200))
    idc, _ = bs.check_chain()
    bs.enter_extest()
    t = pinshort.Tester(bs, expect=expect, log=lambda s: None)
    t.run_all(sweep=sweep)
    bs.leave_extest()
    out = io.StringIO()
    n = pinshort.report(t, idc, out=out)
    return t, n, out.getvalue()


def pair(t, a, b):
    for r in t.pairs:
        if (r['a'], r['b']) in ((a, b), (b, a)):
            return r
    raise KeyError((a, b))


@unittest.skipUnless(BSDL_PATH, 'no XC6SLX9 TQG144 BSDL available')
class TestPinshort(unittest.TestCase):

    def test_clean_board_has_no_findings(self):
        for seed in range(1, 9):
            t, n, txt = run(seed=seed)
            self.assertEqual(n, 0, 'seed %d:\n%s' % (seed, txt))
            self.assertEqual(t.bs.integrity_failures, [])

    def test_roles(self):
        t, _, _ = run(sweep=False)
        self.assertEqual(len(t.drive_pins), 93)
        for p in (43, 44, 45, 46, 47, 48, 84, 60, 69, 72, 73, 144):
            self.assertEqual(t.role[p], 'observe', p)
        for p in (3, 4, 19, 28, 52, 89, 128):
            self.assertEqual(t.role[p], 'rail', p)
        self.assertEqual(t.role[37], 'none')
        for p in B.JTAG_PINS:
            self.assertEqual(t.role[p], 'jtag')
        for p in B.GUARDS:
            self.assertEqual(t.role[p], 'drive', p)

    def test_adjacent_drivable_short(self):
        t, n, txt = run(shorts=[(22, 23)])
        self.assertEqual(pair(t, 22, 23)['status'], 'SHORT', txt)
        self.assertGreater(n, 0)
        others = [r for r in t.pairs if r['status'] in ('SHORT', 'SUSPECT', 'LEAK')
                  and (r['a'], r['b']) != (22, 23)]
        self.assertEqual(others, [], txt)

    def test_short_involving_guard_pin(self):
        t, _, txt = run(shorts=[(98, 99)])          # SRAM_WE_n - SRAM_A18
        self.assertEqual(pair(t, 98, 99)['status'], 'SHORT', txt)

    def test_short_to_gnd(self):
        t, _, txt = run(shorts=[(2, 3)])
        self.assertEqual(t.stuck[2]['status'], 'stuck-0')
        self.assertEqual(pair(t, 2, 3)['status'], 'SHORT')
        self.assertIn('P3(GND)', txt)

    def test_short_to_3v3(self):
        t, _, txt = run(shorts=[(4, 5)])
        self.assertEqual(t.stuck[5]['status'], 'stuck-1')
        self.assertEqual(pair(t, 4, 5)['status'], 'SHORT', txt)

    def test_short_to_hswapen(self):
        t, _, txt = run(shorts=[(143, 144)])        # A15 to HSWAPEN (= +3V3 here)
        self.assertEqual(t.stuck[143]['status'], 'stuck-1')
        self.assertIn('P144', txt)

    def test_short_to_vccint(self):
        t, _, txt = run(shorts=[(27, 28)])          # AD4_3V to +1V2
        self.assertNotEqual(t.stuck[27]['status'], 'ok')
        self.assertIn(pair(t, 27, 28)['status'], ('SHORT', 'SUSPECT'), txt)

    def test_short_to_oscillator(self):
        t, _, txt = run(shorts=[(83, 84)])
        self.assertEqual(pair(t, 83, 84)['status'], 'SHORT', txt)

    def test_short_to_strap(self):
        t, _, txt = run(shorts=[(69, 70)])          # M0 (4.7k up) to CCLK
        self.assertEqual(pair(t, 69, 70)['status'], 'SHORT', txt)
        t, _, txt = run(shorts=[(60, 61)])          # M1 (4.7k down) to SRAM_A4
        self.assertEqual(pair(t, 60, 61)['status'], 'SHORT', txt)

    def test_m0_shorted_to_gnd(self):
        t, n, txt = run(shorts=[(68, 69)])
        self.assertEqual(pair(t, 68, 69)['status'], 'SHORT', txt)

    def test_resistive_bridge(self):
        t, _, txt = run(leaks=[(133, 134)])
        self.assertEqual(pair(t, 133, 134)['status'], 'LEAK', txt)

    def test_non_adjacent_short(self):
        t, _, txt = run(shorts=[(123, 132)])        # SRAM_A3 - SRAM_A0
        self.assertIn(132, t.sweep['partners'].get(123, []) + [p for f in t.sweep['partners']
                      for p in ([f] if 123 in t.sweep['partners'][f] else [])])
        self.assertRegex(txt, r'SHORT\s+P123\(SRAM_A3\) - P132\(SRAM_A0\)\s+\(NOT adjacent\)')

    def test_short_to_tdo(self):
        t, n, txt = run(shorts=[(105, 106)])
        self.assertEqual(pair(t, 105, 106)['status'], 'SUSPECT', txt)
        self.assertIn('SCAN INTEGRITY', txt)

    def test_short_to_tdi(self):
        t, n, txt = run(shorts=[(110, 111)])
        self.assertEqual(pair(t, 110, 111)['status'], 'SUSPECT', txt)

    def test_two_u4_outputs_shorted(self):
        # Clean: RESET=0, READY=1 read differently -> proven not shorted.
        t, _, _ = run(sweep=False)
        self.assertEqual(pair(t, 47, 48)['status'], 'ok')
        # Shorted 0-vs-1 drivers: one fought-over node, toggling in lock-step.
        t, n, txt = run(shorts=[(47, 48)], sweep=False)
        self.assertEqual(pair(t, 47, 48)['status'], 'SHORT', txt)
        # HOLD and NMI both sit at 0: a bridge looks identical -> untestable,
        # and listed for a manual check.
        t, n, txt = run(shorts=[(43, 44)], sweep=False)
        self.assertEqual(pair(t, 43, 44)['status'], 'untestable', txt)
        self.assertIn('P43(HOLD_3V)', txt.split('cannot test')[1])

    def test_bench_straps_make_u4_block_testable(self):
        bench = dict(u4=B.BENCH_STRAPS, expect=B.BENCH_STRAPS, sweep=False)
        for seed in (1, 2, 3):
            t, n, txt = run(seed=seed, **bench)
            self.assertEqual(n, 0, txt)
            for a in range(42, 49):
                self.assertEqual(pair(t, a, a + 1)['status'], 'ok', (a, txt))
        # A bridge pulls one pin off its strap. Its two neighbours are both at
        # the level it reads, so it is localised to that pin's two pairs.
        for a in range(42, 49):
            for seed in (a, a + 50):
                t, n, txt = run(shorts=[(a, a + 1)], seed=seed, **bench)
                self.assertGreater(n, 0, txt)
                self.assertIn(pair(t, a, a + 1)['status'], ('SHORT', 'SUSPECT'), (a, txt))
                flagged = set((r['a'], r['b']) for r in t.pairs
                              if r['status'] in ('SHORT', 'SUSPECT', 'LEAK'))
                near = set((p, p + 1) for p in range(a - 1, a + 2))
                self.assertTrue(flagged <= near, (a, flagged, txt))
        # Between two U4 outputs the drivers fight: both pins read the same
        # changing samples, which names the pair exactly.
        for a in range(43, 48):
            t, n, txt = run(shorts=[(a, a + 1)], seed=a, **bench)
            self.assertEqual(pair(t, a, a + 1)['status'], 'SHORT', (a, txt))

    def sram(self, seed=3, **kw):
        dev = bsdl.load(BSDL_PATH)
        link = sim.SimLink(dev, sim.Board(dev, rng=random.Random(seed), **kw), rng=random.Random(seed + 1))
        bs = pinshort.Bscan(dev, link, random.Random(5))
        idc, _ = bs.check_chain()
        bs.enter_extest()
        t = pinshort.Tester(bs, log=lambda s: None)
        t.run_baseline()
        t.run_stuck()
        t.run_adjacent()
        t.run_sram()
        bs.leave_extest()
        out = io.StringIO()
        n = pinshort.report(t, idc, out=out)
        return t.sram, n, out.getvalue()

    def test_sram_clean(self):
        sr, n, txt = self.sram()
        self.assertEqual(n, 0, txt)
        self.assertIn('all 8 data lines, all 19 address lines and CE#/OE#/WE# OK', txt)

    def test_sram_open_address_line(self):
        sr, n, txt = self.sram(opens=[88])                       # A10 joint open
        self.assertEqual(list(sr['addr_bits']), [10], txt)
        self.assertIn('this is an OPEN', txt)

    def test_sram_open_data_line(self):
        sr, n, txt = self.sram(opens=[83])                       # D6 joint open
        self.assertTrue(sr['data_bits'][6].startswith('open'), txt)
        self.assertEqual([i for i, s in sr['data_bits'].items() if s != 'ok'], [6], txt)

    def test_sram_shorted_address_lines_left_out(self):
        for seed in (3, 4, 5, 6, 7):
            sr, n, txt = self.sram(seed, shorts=[(74, 75)])      # A12-A14: the pair test finds it
            self.assertEqual(sr['addr_skipped'], [12, 14], txt)
            self.assertEqual(sr['addr_bits'], {}, txt)            # the rest test clean
            self.assertIn('the other 17 address lines', txt)

    def test_sram_control_lines(self):
        for pin, line in ((87, 'ce'), (92, 'oe')):
            sr, n, txt = self.sram(opens=[pin])
            self.assertNotEqual(sr['ctl'][line], 'ok', (line, txt))
        sr, n, txt = self.sram(opens=[98])                       # WE#: nothing can be written
        self.assertIn('NO RESPONSE', txt)

    def test_strap_next_to_guard_not_misattributed(self):
        # M0 bridged to the CCLK guard must not read as "M0 shorted to GND".
        t, _, txt = run(shorts=[(69, 70)], sweep=False)
        self.assertEqual(pair(t, 69, 70)['status'], 'SHORT', txt)
        self.assertEqual(pair(t, 68, 69)['status'], 'ok', txt)

    def test_stuck_pin_does_not_implicate_other_neighbour(self):
        t, _, txt = run(shorts=[(49, 50)], sweep=False)         # RD_3V to GND
        self.assertEqual(pair(t, 49, 50)['status'], 'SHORT', txt)
        self.assertEqual(pair(t, 50, 51)['status'], 'ok', txt)

    def test_echo_check_disabled_when_silicon_captures_outputs(self):
        dev = bsdl.load(BSDL_PATH)
        link = sim.SimLink(dev, sim.Board(dev, shorts=[(22, 23)], rng=random.Random(1)),
                           rng=random.Random(2), capture_outputs=True)
        bs = pinshort.Bscan(dev, link, random.Random(3))
        idc, _ = bs.check_chain()
        bs.enter_extest()
        t = pinshort.Tester(bs, log=lambda s: None)
        t.run_all(sweep=False)
        out = io.StringIO()
        pinshort.report(t, idc, out=out)
        self.assertTrue(bs.echo_disabled)
        self.assertEqual(pair(t, 22, 23)['status'], 'SHORT')
        self.assertEqual(pair(t, 105, 106)['status'], 'ok')
        self.assertNotIn('SCAN INTEGRITY', out.getvalue())

    def test_several_faults(self):
        t, n, txt = run(shorts=[(22, 23), (2, 3), (83, 84), (123, 132)], seed=5)
        self.assertEqual(pair(t, 22, 23)['status'], 'SHORT', txt)
        self.assertEqual(pair(t, 2, 3)['status'], 'SHORT', txt)
        self.assertEqual(pair(t, 83, 84)['status'], 'SHORT', txt)
        self.assertIn('NOT adjacent', txt)


OPENOCD = os.environ.get('PINSHORT_OPENOCD')


@unittest.skipUnless(BSDL_PATH and OPENOCD, 'set PINSHORT_OPENOCD=/path/to/openocd for the end-to-end test')
class TestOpenOCDEndToEnd(unittest.TestCase):
    """openocd walks a real TAP state machine (sim_tap.py, over remote_bitbang)
    in front of the simulated board: checks the OpenOCD backend's bit order,
    drscan/irscan usage and the Capture/Update timing pinshort relies on."""

    def test_finds_shorts_through_openocd(self):
        import jtag
        import sim_tap
        dev = bsdl.load(BSDL_PATH)
        link = sim.SimLink(dev, sim.Board(dev, shorts=[(22, 23), (2, 3)], rng=random.Random(4)))
        port = jtag._free_port()
        sim_tap.start_thread(link, port)
        ocd = jtag.OpenOCD(dev.ir_len, dev.idcode[0] & 0x0FFFFFFF, openocd=OPENOCD, commands=[
            'adapter driver remote_bitbang', 'remote_bitbang host localhost',
            'remote_bitbang port %d' % port])
        try:
            bs = pinshort.Bscan(dev, ocd, random.Random(5))
            idc, _ = bs.check_chain()
            self.assertEqual(idc & 0x0FFFFFFF, 0x04001093)
            bs.enter_extest()
            t = pinshort.Tester(bs, log=lambda s: None)
            t.drive_pins = [1, 2, 22, 23, 24, 26]
            t.run_baseline(samples=4)
            t.run_stuck()
            self.assertEqual(t.stuck[2]['status'], 'stuck-0')
            for p in (1, 22, 23, 24, 26):
                self.assertEqual(t.stuck[p]['status'], 'ok', p)
            for a, b, want in ((22, 23, 'SHORT'), (23, 24, 'ok')):
                res = {}
                t._pair_drive_drive(a, b, res)
                self.assertEqual(res['status'], want, (a, b, res))
            bs.leave_extest()
            self.assertEqual(bs.integrity_failures, [])
        finally:
            ocd.close()


@unittest.skipUnless(BSDL_PATH, 'no XC6SLX9 TQG144 BSDL available')
class TestData(unittest.TestCase):

    def test_ucf_matches_board_table(self):
        """Every UCF LOC lands on the net board.py says is on that pin."""
        expect = {
            'AD%d' % i: 'AD%d_3V' % i for i in range(8)}
        expect.update({'A%d' % i: 'A%d_5V' % i for i in range(8, 20)})
        expect.update({'SRAM_A[%d]' % i: 'SRAM_A%d' % i for i in range(19)})
        expect.update({'SRAM_D[%d]' % i: 'SRAM_D%d' % i for i in range(8)})
        expect.update({'LED[%d]' % i: 'LED%d' % i for i in range(8)})
        expect.update({
            'CLK': 'CLK_3V', 'INTR': 'INTR_3V', 'NMI': 'NMI_3V', 'READY': 'READY_3V',
            'RESET': 'RESET_3V', 'ALE': 'ALE_3V', 'INTA_n': 'INTA_n_3V', 'RD_n': 'RD_3V',
            'WR_n': 'WR_3V', 'IOM': 'IOM_3V', 'DTR': 'DTR_3V', 'DEN': 'DEN_3V',
            'SRAM_CE_n': 'SRAM_CE_n', 'SRAM_OE_n': 'SRAM_OE_n', 'SRAM_WE_n': 'SRAM_WE_n',
            'CORE_CLK': 'CLK_100MHZ', 'BUF1_OE_n': 'BUF1_OE_n', 'BUF2_OE_n': 'BUF2_OE_n',
            'BUF2_DIR': 'BUF2_DIR', 'SSO_n': 'SSO_5V', 'FLASH_CLK': 'SPI_CCLK',
            'FLASH_CS_N': 'SPI_CS_n', 'FLASH_MOSI': 'SPI_MOSI', 'FLASH_MISO': 'SPI_MISO',
        })
        with open(UCF) as f:
            locs = re.findall(r'NET\s+"([^"]+)"\s+LOC\s*=\s*P(\d+)', f.read())
        self.assertGreater(len(locs), 70)
        for net, pin in locs:
            self.assertIn(net, expect, 'UCF net %s not in the expected map' % net)
            self.assertEqual(B.NETS[int(pin)], expect[net], 'UCF %s LOC P%s' % (net, pin))

    def test_board_rails_match_bsdl(self):
        dev = bsdl.load(BSDL_PATH)
        for p in range(1, 145):
            port = dev.pin_port.get('P%d' % p)
            net = B.NETS.get(p)
            if port in ('GND', 'SUSPEND'):
                self.assertEqual(net, 'GND', p)
            elif port and port.startswith(('VCCO', 'VCCAUX')) or port == 'HSWAPEN':
                self.assertEqual(net, '+3V3', p)
            elif port == 'VCCINT':
                self.assertEqual(net, '+1V2', p)
            elif port in ('TCK', 'TDI', 'TDO', 'TMS'):
                self.assertEqual(net, 'JTAG_' + port, p)

    def test_bsdl_formats_agree(self):
        alt = os.environ.get('PINSHORT_BSDL_ALT')
        if not alt:
            self.skipTest('set PINSHORT_BSDL_ALT to the other-format file to compare')
        a, b = bsdl.load(BSDL_PATH), bsdl.load(alt)
        self.assertEqual((a.ir_len, a.bsr_len), (b.ir_len, b.bsr_len))
        for op in ('EXTEST', 'SAMPLE', 'IDCODE', 'BYPASS'):
            self.assertEqual(a.opcodes[op], b.opcodes[op])
        self.assertEqual(a.idcode, b.idcode)
        self.assertEqual(sorted(a.ports), sorted(b.ports))
        for p in a.ports:
            x, y = a.ports[p], b.ports[p]
            self.assertEqual((x.input, x.output, x.control, x.disval),
                             (y.input, y.output, y.control, y.disval), p)
            self.assertEqual(a.port_pins[p], b.port_pins[p], p)


if __name__ == '__main__':
    unittest.main()
