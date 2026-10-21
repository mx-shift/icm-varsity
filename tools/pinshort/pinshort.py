#!/usr/bin/env python3
"""
pinshort -- find solder shorts on the ICM Varsity's FPGA pins with
JTAG boundary scan (EXTEST). No bitstream needed: it works on a blank or
unconfigurable FPGA, which is exactly the state a shorted board tends to be in.

What it does (see README.md for the reasoning):

  1. chain check   IDCODE, BYPASS and boundary-register length through J1.
  2. baseline      sample every observe-only pin with nothing driven.
  3. stuck         drive each drivable pin 0 then 1 on its own and read it back
                   -> shorts to GND / +3V3 / +1V2 / an externally driven net.
  4. adjacent      every pair of neighbouring package pins:
                     drivable/drivable: drive them opposite (a hard bridge makes
                       one node, so at least one pin reads back wrong), then a
                       float test (tri-state one, precharged to the opposite
                       level, drive the other, with a control scan) that also
                       catches resistive bridges the drivers would overpower;
                     drivable/observe-only: toggle the drivable pin and see if
                       the observe-only one follows;
                     observe-only/observe-only: only passive -- did they ever
                       read differently;
                     rail / JTAG / PROGRAM_B neighbours: inferred from the
                       stuck test and the per-scan integrity check, or listed
                       for a meter check.
  5. sweep         drive every non-guard drivable pin with a unique counting
                   code (and its complement) to find shorts between pins that
                   are NOT neighbours, then pin down the partner.

Every scan also shifts a random 32-bit marker through the chain and checks it
on TDO, and checks that output/control cells echo what was shifted in, so a
short on TCK/TMS/TDI/TDO, or a flaky cable, can't pass as a clean result.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import argparse
import json
import os
import random
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import board as B          # noqa: E402
import bsdl                # noqa: E402
import jtag                # noqa: E402

DEFAULT_BSDL = [
    '/opt/Xilinx/14.7/ISE_DS/ISE/spartan6/data/xc6slx9_tqg144.bsd',
    '/usr/share/urjtag/xilinx/xc6slx9/xc6slx9_tqg144',
]

MARKER_BITS = 32


class ChainError(Exception):
    pass


# --------------------------------------------------------------------------
# Boundary-scan access
# --------------------------------------------------------------------------
class Bscan(object):
    def __init__(self, dev, link, rng=None, log=None):
        self.dev = dev
        self.link = link
        self.rng = rng or random.Random()
        self.log = log or (lambda *a: None)
        self.n = dev.bsr_len
        self.mask = (1 << self.n) - 1
        self.safe = dev.safe_vector()
        self.last = None              # last vector shifted in (EXTEST only)
        self.in_extest = False
        self.scans = 0
        self.integrity_failures = []  # (context, kind)
        self.echo_mismatch_scans = 0
        self.check_echo = True
        self.echo_disabled = False
        self.context = None
        # bonded output + control cells: these must echo the last shifted vector
        echo = 0
        for pc in dev.ports.values():
            if pc.output is not None:
                echo |= 1 << pc.output
            if pc.control is not None:
                echo |= 1 << pc.control
        self.echo_mask = echo

    # ---- chain checks ----
    def check_chain(self):
        d = self.dev
        self.link.ir(d.opcodes['IDCODE'])
        idc = self.link.dr(32, 0)
        if idc in (0, 0xFFFFFFFF):
            raise ChainError('IDCODE read 0x%08X: TDO stuck %s -- no device answering. Check power, '
                             'the J1 cable, and P106-P110 (TDO/TMS/GND/TCK/TDI) for bridges.'
                             % (idc, 'low' if idc == 0 else 'high'))
        val, mask = d.idcode
        if (idc & mask) != (val & mask):
            raise ChainError('IDCODE 0x%08X does not match %s (0x%08X mask 0x%08X). Either the '
                             'chain is corrupted (check P105-P111) or this is not an XC6SLX9.'
                             % (idc, d.entity, val, mask))
        rev = idc >> 28
        self.link.ir(d.opcodes['BYPASS'])
        pat = self.rng.getrandbits(64) | 1
        out = self.link.dr(65, pat)
        if (out >> 1) != pat:
            raise ChainError('BYPASS check failed (sent %016X, got %017X): more than one device on '
                             'the chain, or the TDI/TDO path is corrupting bits.' % (pat, out))
        self.link.ir(d.opcodes['SAMPLE'])
        pat = self.rng.getrandbits(64)
        out = self.link.dr(self.n + 64, pat | (self.safe << 64))
        if (out >> self.n) != pat:
            raise ChainError('boundary register is not %d bits long (pattern did not come back '
                             'at offset %d) -- wrong BSDL, or a corrupted scan path.' % (self.n, self.n))
        return idc, rev

    # ---- EXTEST ----
    def enter_extest(self, vec=None):
        vec = self.safe if vec is None else vec
        self.link.ir(self.dev.opcodes['SAMPLE'])      # PRELOAD before EXTEST: no glitch
        self.link.dr(self.n, vec)
        self.link.ir(self.dev.opcodes['EXTEST'])
        self.last = vec
        self.in_extest = True

    def leave_extest(self):
        if not self.in_extest:
            return
        try:
            self.link.dr(self.n, self.safe)           # release every pin first
            self.link.ir(self.dev.opcodes['BYPASS'])
        finally:
            self.in_extest = False

    def recover(self):
        """After an integrity failure: get the TAP out of EXTEST without
        trusting TDI (a TMS-only TAP reset), then re-enter with all pins off."""
        self.in_extest = False
        try:
            self.link.reset()
        except Exception as e:
            self.log('  (TAP reset failed: %s)' % e)
        self.enter_extest()

    def scan(self, vec):
        """Shift `vec` in; return what was captured BEFORE it took effect
        (i.e. the pin states under the previous vector)."""
        marker = self.rng.getrandbits(MARKER_BITS)
        out = self.link.dr(self.n + MARKER_BITS, marker | (vec << MARKER_BITS))
        self.scans += 1
        cap = out & self.mask
        ok = True
        if (out >> self.n) != marker:
            self.integrity_failures.append((self.context, 'marker'))
            ok = False
        elif self.check_echo and ((cap ^ self.last) & self.echo_mask) != 0:
            self.echo_mismatch_scans += 1
            self.integrity_failures.append((self.context, 'echo'))
            ok = False
        self.last = vec
        return cap, ok

    def run(self, seq):
        """Apply each vector in turn; return (captures, all_ok) where
        captures[i] is the pin state while seq[i] was applied."""
        caps = []
        good = True
        _, ok = self.scan(seq[0])
        good &= ok
        for v in seq[1:]:
            c, ok = self.scan(v)
            caps.append(c)
            good &= ok
        c, ok = self.scan(seq[-1])
        caps.append(c)
        good &= ok
        return caps, good

    # ---- vector helpers ----
    def vector(self, drive=None, base=None):
        """`drive`: {pin: 0|1|None}; None = tri-state. Pins not mentioned take
        their value from `base` ({pin: 0|1}), else are tri-stated."""
        v = self.safe
        merged = dict(base or {})
        merged.update(drive or {})
        for pin, val in merged.items():
            pc = self.dev.pin_cells('P%d' % pin)
            if pc is None or not pc.drivable:
                raise ValueError('P%d is not drivable' % pin)
            if val is None:
                v = _setbit(v, pc.control, pc.disval)
            else:
                v = _setbit(v, pc.control, 1 - pc.disval)
                v = _setbit(v, pc.output, val)
        return v

    def bit(self, cap, pin):
        pc = self.dev.pin_cells('P%d' % pin)
        return (cap >> pc.input) & 1


def _setbit(v, i, b):
    return (v | (1 << i)) if b else (v & ~(1 << i))


# --------------------------------------------------------------------------
# The test plan
# --------------------------------------------------------------------------
class Tester(object):
    def __init__(self, bs, repeat=2, corners=True, guards=None, expect=None, log=print):
        self.bs = bs
        # observe-only pin -> level it must read (None = unknown / changes)
        self.expect = dict(B.OBSERVE)
        self.expect.update(expect or {})
        self.dev = bs.dev
        self.repeat = repeat
        self.corners = corners
        self.log = log
        self.guards = dict(B.GUARDS if guards is None else guards)
        self.nbrs = {p: set(B.neighbours(p, corners)) for p in range(1, B.PACKAGE_PINS + 1)}
        for g in self.guards:
            assert not (self.nbrs[g] & set(self.guards)), 'guard pins must not be neighbours'
        self.role = {}
        for p in range(1, B.PACKAGE_PINS + 1):
            self.role[p] = self._role(p)
        self.drive_pins = [p for p in sorted(self.role) if self.role[p] == 'drive']
        self.observe_pins = [p for p in sorted(self.role) if self.role[p] == 'observe']
        # results
        self.baseline = {}            # observe pin -> [samples]
        self.stuck = {}               # drive pin -> dict
        self.pairs = []               # dicts
        self.sweep = {}
        self.sram = {}
        self.integrity_by_pin = {}    # pin -> [(val, kind)]
        self.scan_ok = True           # no integrity failure since the last reset
        self.integrity_runs = []      # set of driven pins, per run that failed integrity

    def _role(self, p):
        if p in B.JTAG_PINS:
            return 'jtag'
        pc = self.dev.pin_cells('P%d' % p)
        if pc is None or not pc.observable:
            return 'rail' if B.NETS.get(p) in B.RAILS else 'none'
        if p in B.OBSERVE or not pc.drivable:
            return 'observe'
        return 'drive'

    def base(self, subjects=()):
        """Guard values for a vector whose pins under test are `subjects`.

        A guard that is itself under test, or that neighbours a pin under test,
        is released (tri-stated) instead: holding it would fight a bridge to
        that neighbour and make the neighbour look stuck. Releasing any single
        guard while the rest hold is safe (see board.GUARDS), and two guards
        are never neighbours."""
        near = set()
        for p in subjects:
            near.update(self.nbrs[p])
        return {p: (None if p in near else v) for p, v in self.guards.items() if p not in subjects}

    def vec(self, drive):
        subjects = drive.keys() if len(drive) <= 2 else ()
        return self.bs.vector(drive, self.base(subjects))

    def _ctx(self, pins, what):
        self.bs.context = (tuple(sorted(pins.items())) if isinstance(pins, dict) else pins, what)

    def _run(self, drives, what):
        """drives: list of {pin: val|None}. Returns captures; on an integrity
        failure records which driven pins were involved and recovers."""
        seq = [self.vec(d) for d in drives]
        before = len(self.bs.integrity_failures)
        caps, ok = self.bs.run(seq)
        self.scan_ok &= ok
        if not ok:
            fails = self.bs.integrity_failures[before:]
            kinds = sorted(set(k for _, k in fails))
            involved = set()
            for d in drives:
                involved.update(p for p, v in d.items() if v is not None and p not in self.guards)
            self.integrity_runs.append(involved)
            for d in drives:
                pins = [p for p, v in d.items() if v is not None and p not in self.guards]
                if len(pins) > 2:
                    continue            # (the sweep: too many pins to blame)
                for p in pins:
                    self.integrity_by_pin.setdefault(p, []).append((d[p], ','.join(kinds), what))
            if 'marker' in kinds:
                self.bs.recover()
        return caps, ok

    # ---- 1. baseline ----
    def run_baseline(self, samples=32):
        # Release the guards next to observe-only pins (P59 by M1, P70 by M0),
        # so a bridge to a guard doesn't read as the strap pulled to a rail.
        near = set()
        for p in self.observe_pins:
            near.update(g for g in self.nbrs[p] if g in self.guards)
        before = len(self.bs.integrity_failures)
        caps, _ = self._run([{g: None for g in near}] * samples, 'baseline')
        fails = self.bs.integrity_failures[before:]
        if sum(1 for _, k in fails if k == 'echo') >= samples // 2:
            # Nothing is driven here, so echo failures on most scans mean the
            # silicon captures output/control cells in EXTEST: stop checking.
            self.bs.check_echo = False
            self.bs.echo_disabled = True
            del self.bs.integrity_failures[before:]
            self.bs.integrity_failures += [f for f in fails if f[1] != 'echo']
            self.integrity_by_pin.clear()
        for p in self.observe_pins:
            self.baseline[p] = [self.bs.bit(c, p) for c in caps]
        # also note where the guards land, as a sanity check of the guard drive
        self.guard_readback = {p: self.bs.bit(caps[-1], p) for p in self.guards if p not in near}

    # ---- 2. stuck ----
    def run_stuck(self):
        for p in self.drive_pins:
            drives = []
            for _ in range(2 * self.repeat):
                drives += [{p: 0}, {p: 1}]
            self._ctx({p: 'toggle'}, 'stuck')
            caps, ok = self._run(drives, 'stuck')
            if not ok:
                self.stuck[p] = {'status': 'invalid', 'read0': [], 'read1': [], 'scan_ok': False}
                continue
            r0 = [self.bs.bit(c, p) for c, d in zip(caps, drives) if d[p] == 0]
            r1 = [self.bs.bit(c, p) for c, d in zip(caps, drives) if d[p] == 1]
            if all(x == 0 for x in r0) and all(x == 1 for x in r1):
                st = 'ok'
            elif all(x == 1 for x in r0 + r1):
                st = 'stuck-1'
            elif all(x == 0 for x in r0 + r1):
                st = 'stuck-0'
            else:
                st = 'unstable'
            self.stuck[p] = {'status': st, 'read0': r0, 'read1': r1, 'scan_ok': ok}

    # ---- 3. adjacency ----
    def run_adjacent(self):
        for a, b, kind in B.adjacent_pairs(self.corners):
            ra, rb = self.role[a], self.role[b]
            res = {'a': a, 'b': b, 'kind': kind, 'roles': (ra, rb)}
            self.scan_ok = True
            if ra == 'drive' and rb == 'drive':
                self._pair_drive_drive(a, b, res)
            elif 'drive' in (ra, rb) and 'observe' in (ra, rb):
                d, o = (a, b) if ra == 'drive' else (b, a)
                self._pair_drive_observe(d, o, res)
            elif ra == 'observe' and rb == 'observe':
                self._pair_observe_observe(a, b, res)
            else:
                self._pair_inferred(a, b, ra, rb, res)
            res['scan_ok'] = self.scan_ok
            if not self.scan_ok:
                res['status'] = 'invalid'
                res['why'] = ('scan integrity failed during this test, readings discarded -- see SCAN '
                              'INTEGRITY; fix that first and re-run')
            self.pairs.append(res)
        self.explain()

    def explain(self):
        """A real short makes its pins misbehave in their OTHER pair tests too
        (a pin stuck to a rail, an oscillator or a strap fights everything).
        Mark those secondary SUSPECTs as explained, so the report points at the
        actual bridge. Only SUSPECT is ever downgraded -- never SHORT."""
        shorted = {}
        for r in self.pairs:
            if r['status'] == 'SHORT':
                shorted.setdefault(r['a'], []).append(r['b'])
                shorted.setdefault(r['b'], []).append(r['a'])
        for r in self.pairs:
            if r['status'] != 'SUSPECT':
                continue
            for p, q in ((r['a'], r['b']), (r['b'], r['a'])):
                others = [x for x in shorted.get(p, []) if x != q]
                if others:
                    r['status'] = 'explained'
                    r['why'] = '%s -- explained by the P%d-P%d short (re-test once that is fixed)' % (
                        r.get('why', ''), p, others[0])
                    break
        # Marker failures that are all pinned on a pin next to a JTAG pin
        # explain the JTAG-pin pairs' SUSPECT too.
        primes = set(p for p, r in self.stuck.items() if r['status'] == 'invalid')
        near_jtag = set(q for j in B.JTAG_PINS for q in self.nbrs[j])
        blamed = primes
        if primes and primes <= near_jtag and all(run & primes for run in self.integrity_runs):
            for r in self.pairs:
                if r['status'] == 'SUSPECT' and all(self.role[x] in ('jtag', 'rail') for x in (r['a'], r['b'])):
                    r['status'] = 'explained'
                    r['why'] = ('scan markers failed, but only while driving %s -- see those pairs'
                                % ', '.join('P%d' % p for p in sorted(blamed)))

    def _pair_drive_drive(self, a, b, res):
        drives = []
        for _ in range(self.repeat):
            drives += [{a: 0, b: 1}, {a: 1, b: 0}]
        self._ctx({a: 'opp', b: 'opp'}, 'contention')
        caps, _ = self._run(drives, 'contention')
        bad = []
        for c, d in zip(caps, drives):
            ga, gb = self.bs.bit(c, a), self.bs.bit(c, b)
            if ga != d[a] or gb != d[b]:
                bad.append({'drive': (d[a], d[b]), 'read': (ga, gb)})
        res['contention_fail'] = bad
        res['follow'] = {}
        for victim, aggr in ((a, b), (b, a)):
            f = self._float_follow(victim, aggr)
            if f == 'follows':
                # A floating pin that sits near the threshold reads at random
                # and can pass a short run by luck: confirm with a long one.
                f = self._float_follow(victim, aggr, repeat=8)
                if f != 'follows':
                    f = 'unconfirmed'
            res['follow']['%d<-%d' % (victim, aggr)] = f
        stuck_conf = [p for p in (a, b) if self.stuck.get(p, {}).get('status', 'ok') != 'ok']
        follows = [k for k, v in res['follow'].items() if v == 'follows']
        if bad and follows:
            # Misreads, and a floating pin is dragged by the other: direct path.
            res['status'] = 'SHORT'
            res['why'] = 'driven opposite, read back %s; and a floating pin follows the other (%s)' % (
                _fmt_rd(bad), ', '.join(follows))
        elif bad and len(stuck_conf) == 1 and all(
                x['read'][0 if a != stuck_conf[0] else 1] == x['drive'][0 if a != stuck_conf[0] else 1]
                for x in bad):
            # One pin is already known stuck and the other read back right
            # every time: the misreads are all the stuck pin's own.
            res['status'] = 'ok'
            res['why'] = 'P%d is stuck on its own (see above); P%d drives fine against it' % (
                stuck_conf[0], b if stuck_conf[0] == a else a)
        elif bad and not stuck_conf:
            # Misreads under opposite drive, yet neither pin drags the other
            # when floating: one of them is fighting something else (e.g. a
            # bridge to a clock, which can pass the stuck test by luck).
            res['status'] = 'SUSPECT'
            res['why'] = ('opposite-drive readback wrong (%s) but neither pin pulls the other when '
                          'floating -- one of them is probably fighting another net' % _fmt_rd(bad))
        elif bad:
            res['status'] = 'SUSPECT'
            res['why'] = ('opposite-drive readback wrong (%s), but %s also fails the stuck test on '
                          'its own' % (_fmt_rd(bad), ' & '.join('P%d' % p for p in stuck_conf)))
        elif follows:
            res['status'] = 'LEAK'
            res['why'] = ('a tri-stated pin follows its driven neighbour (%s) but drivers win when '
                          'opposed: resistive bridge / flux / contamination' % ', '.join(follows))
        else:
            res['status'] = 'ok'

    def _ref_pin(self, victim, aggr):
        """A drivable pin far from both, preferably on the same kind of net
        as the aggressor (same bus, same loads), for the far control."""
        import re
        bus = re.sub(r'\d+.*$', '', B.NETS.get(aggr) or '')
        far = [p for p in self.drive_pins if p not in self.guards and p not in (victim, aggr)
               and p not in self.nbrs[victim] and p not in self.nbrs[aggr]
               and min(abs(p - victim), 144 - abs(p - victim)) > 6]
        same = [p for p in far if bus and (B.NETS.get(p) or '').startswith(bus)]
        pool = same or far
        return max(pool, key=lambda p: min(abs(p - victim), 144 - abs(p - victim)))

    def _float_follow(self, victim, aggr, repeat=None):
        """Precharge victim to !v (aggressor at !v too -- no contention), then
        tri-state the victim and drive the aggressor to v. A bridge drags the
        victim to v. Two controls reject a victim that just drifts:
          near -- the same, with the aggressor left at !v (pull-ups, LEDs);
          far  -- the same, but a distant pin on the same kind of net moves to
                  v instead of the neighbour. On real boards a floating net
                  with CMOS loads (the SRAM) drifts with the overall pin state
                  (measured: P61 follows P132 as readily as P62), which only
                  this control cancels."""
        ref = self._ref_pin(victim, aggr)
        verdicts = []
        for v in (0, 1):
            nv = 1 - v
            drives = []
            for _ in range(repeat or self.repeat):
                drives += [{victim: nv, aggr: nv}, {victim: None, aggr: v},
                           {victim: nv, aggr: nv}, {victim: None, aggr: nv},
                           {victim: nv, aggr: nv, ref: nv}, {victim: None, aggr: nv, ref: v}]
            self._ctx({victim: 'float', aggr: v}, 'float')
            caps, _ = self._run(drives, 'float')
            test = [self.bs.bit(caps[i], victim) for i in range(1, len(drives), 6)]
            ctrl = [self.bs.bit(caps[i], victim) for i in range(3, len(drives), 6)]
            far = [self.bs.bit(caps[i], victim) for i in range(5, len(drives), 6)]
            if all(x == v for x in test) and all(x == nv for x in ctrl) and all(x == nv for x in far):
                verdicts.append('follows')
            elif all(x == nv for x in test) and all(x == nv for x in ctrl):
                verdicts.append('holds')
            elif all(x == v for x in test) and any(x == v for x in far):
                verdicts.append('drifts')
            else:
                verdicts.append('inconclusive')
        # A resistive path pulls the floating pin toward the neighbour both
        # ways. Following in one direction only is leakage drift (measured on
        # the SRAM nets: they sag toward 0, or creep up with the pin state).
        if verdicts == ['follows', 'follows']:
            return 'follows'
        if 'follows' in verdicts:
            return 'one-way'
        if 'holds' in verdicts:
            return 'holds'
        if 'drifts' in verdicts:
            return 'drifts'
        return 'inconclusive'

    def _pair_drive_observe(self, d, o, res):
        k = max(8, 4 * self.repeat)
        drives = []
        for _ in range(k):
            drives += [{d: 0}, {d: 1}]
        self._ctx({d: 'toggle'}, 'observe-pair')
        caps, _ = self._run(drives, 'observe-pair')
        dv = [x[d] for x in drives]
        dr = [self.bs.bit(c, d) for c in caps]
        orr = [self.bs.bit(c, o) for c in caps]
        res['samples'] = {'drive': dv, 'drive_read': dr, 'observe_read': orr}
        follows = all(x == y for x, y in zip(orr, dv))
        overpowered = [i for i in range(len(dv)) if dr[i] != dv[i]]
        tracks = overpowered and all(dr[i] == orr[i] for i in overpowered)
        base = self.baseline.get(o, [])
        if follows:
            res['status'] = 'SHORT'
            res['why'] = 'P%d follows P%d toggling 0/1 (%d of %d samples)' % (o, d, len(dv), len(dv))
        elif tracks:
            res['status'] = 'SHORT'
            res['why'] = ('P%d cannot drive against P%d: reads P%d\'s level in %d of %d samples'
                          % (d, o, o, len(overpowered), len(dv)))
        elif overpowered:
            res['status'] = 'SUSPECT'
            res['why'] = 'P%d readback wrong in %d of %d samples (does not track P%d)' % (
                d, len(overpowered), len(dv), o)
        else:
            res['status'] = 'ok'
            exp = self.expect.get(o)
            if exp is not None and base and any(x != exp for x in base):
                res['status'] = 'SUSPECT'
                res['why'] = 'P%d reads %s with nothing driven, expected %d' % (o, _fmt_samples(base), exp)

    def _level(self, p):
        """The level pin p sits at by design: rail voltage, or strap."""
        if self.role[p] == 'rail':
            v = B.RAILS[B.NETS[p]]
            return 0 if v < 0.8 else (1 if v > 2.0 else None)
        return self.expect.get(p)

    def _strap_pair(self, a, b, res):
        """Pair (a, b) where at least one side is an observe-only pin with a
        known level. A pin read off its level has been pulled by a bridge to
        a neighbour at the level it reads -- with alternating straps that can
        be either neighbour, so name both when it is ambiguous."""
        def off(p):
            s = self.baseline.get(p)
            e = self.expect.get(p)
            if self.role[p] != 'observe' or e is None or not s or all(x == e for x in s):
                return None
            read = s[0] if all(x == s[0] for x in s) else None
            if read is None:
                # Fought over (two drivers at opposite levels): the partner is
                # the neighbour that reads the very same changing samples.
                cands = [q for q in self.nbrs[p] if self.baseline.get(q) == s]
            else:
                cands = [q for q in self.nbrs[p] if self._level(q) == read]
            return read, cands or sorted(self.nbrs[p])
        for p, q in ((a, b), (b, a)):
            o = off(p)
            if o is None or q not in o[1]:
                continue
            read, cands = o
            what = 'reads %s' % (_fmt_samples(self.baseline[p]))
            if len(cands) == 1:
                res['status'] = 'SHORT'
                res['why'] = 'P%d is strapped at %d but %s -- %s' % (
                    p, self.expect[p], what,
                    'the same changing samples as P%d' % q if read is None else 'the level of P%d' % q)
            else:
                res['status'] = 'SUSPECT'
                res['why'] = ('P%d is strapped at %d but %s: bridged to one of %s (inspect P%d-P%d)'
                              % (p, self.expect[p], what, ' / '.join(B.label(c) for c in sorted(cands)),
                                 min(cands), max(cands)))
            return True
        if all(self._level(p) is not None for p in (a, b)) and self._level(a) != self._level(b):
            res['status'] = 'ok'
            res['why'] = 'held at different levels (%d/%d) and read them' % (self._level(a), self._level(b))
            return True
        return False

    def _pair_observe_observe(self, a, b, res):
        if self._strap_pair(a, b, res):
            return
        sa, sb = self.baseline.get(a, []), self.baseline.get(b, [])
        if any(x != y for x, y in zip(sa, sb)):
            res['status'] = 'ok'
            res['why'] = 'observed reading differently (both are driven from off-chip)'
        elif len(set(sa)) > 1:
            # Two separate nets (here: different U4 outputs) toggling in
            # lock-step over every sample: one node.
            res['status'] = 'SHORT'
            res['why'] = ('both read the same toggling sequence in all %d samples -- two separate nets '
                          'only do that when bridged' % len(sa))
        else:
            res['status'] = 'untestable'
            res['why'] = ('neither pin can be driven; they always read %s, so a bridge would look the '
                          'same -- check with a meter / magnifier' % _fmt_samples(sa))

    def _pair_inferred(self, a, b, ra, rb, res):
        roles = {a: ra, b: rb}
        net = {a: B.NETS.get(a), b: B.NETS.get(b)}
        if ra == 'rail' and rb == 'rail':
            if net[a] == net[b]:
                res['status'] = 'same-net'
            else:
                res['status'] = 'manual'
                res['why'] = '%s to %s: measure resistance (power rails, not visible to boundary scan)' % (
                    net[a], net[b])
            return
        drv = [p for p in (a, b) if roles[p] == 'drive']
        other = [p for p in (a, b) if p not in drv]
        if drv:
            d, x = drv[0], other[0]
            st = self.stuck.get(d, {}).get('status', 'ok')
            rx = roles[x]
            if st == 'invalid' and rx != 'jtag':
                res['status'] = 'invalid'
                res['why'] = 'P%d\'s stuck test was discarded (scan integrity failed)' % d
            elif rx == 'rail':
                lvl = B.RAILS[net[x]]
                want = 'stuck-0' if lvl < 0.8 else ('stuck-1' if lvl > 2.0 else None)
                if st == 'ok':
                    res['status'] = 'ok'
                    res['why'] = 'P%d drives both levels' % d
                elif want is None or st == want or st == 'unstable':
                    res['status'] = 'SHORT' if st == want else 'SUSPECT'
                    res['why'] = 'P%d is %s next to %s' % (d, st, net[x])
                else:
                    res['status'] = 'ok'
                    res['why'] = 'P%d is %s, which a short to %s would not cause' % (d, st, net[x])
            elif rx == 'jtag':
                hits = self.integrity_by_pin.get(d, [])
                if hits:
                    res['status'] = 'SUSPECT'
                    res['why'] = 'scan integrity broke while driving P%d (%s): likely bridged to %s' % (
                        d, ', '.join('%s=%d' % (k, v) for v, k, _ in hits[:4]), B.JTAG_PINS[x])
                else:
                    res['status'] = 'ok'
                    res['why'] = 'scan stayed intact while P%d toggled next to %s' % (d, B.JTAG_PINS[x])
            else:   # PROGRAM_B etc.
                res['status'] = 'manual'
                res['why'] = B.NOTES.get(x, 'P%d has no boundary cell' % x)
            return
        obs = [p for p in (a, b) if roles[p] == 'observe']
        if obs:
            o, x = obs[0], (b if obs[0] == a else a)
            base = self.baseline.get(o, [])
            exp = self.expect.get(o)
            if roles[x] == 'rail' and self._strap_pair(a, b, res):
                return
            if roles[x] == 'rail':
                lvl = B.RAILS[net[x]]
                lv = 0 if lvl < 0.8 else (1 if lvl > 2.0 else None)
                if base and lv is not None and any(s != lv for s in base):
                    res['status'] = 'ok'
                    res['why'] = 'P%d reads %s, not just the %s level' % (o, _fmt_samples(base), net[x])
                elif exp is not None and exp != lv:
                    res['status'] = 'SHORT'
                    res['why'] = 'P%d stuck at the %s level, expected %d' % (o, net[x], exp)
                else:
                    res['status'] = 'untestable'
                    res['why'] = 'P%d is observe-only and normally sits at the %s level' % (o, net[x])
                return
        if 'jtag' in (ra, rb) and all(r in ('jtag', 'rail') for r in (ra, rb)):
            if not any(k == 'marker' for _, k in self.bs.integrity_failures):
                res['status'] = 'ok'
                res['why'] = ('inferred: the chain check and every scan marker passed, which a bridge '
                              'between JTAG pins (or one to GND) would break')
            else:
                res['status'] = 'SUSPECT'
                res['why'] = 'scan markers failed during the run -- inspect the JTAG pins'
            return
        res['status'] = 'manual'
        res['why'] = B.NOTES.get(a) or B.NOTES.get(b) or 'no boundary cell on either pin'

    # ---- 4. sweep ----
    def run_sweep(self):
        pins = [p for p in self.drive_pins if p not in self.guards
                and self.stuck.get(p, {}).get('status') == 'ok']
        n = 1
        while (1 << n) - 2 < len(pins):
            n += 1
        code = {p: i + 1 for i, p in enumerate(pins)}
        drives = []
        for bit in range(n):
            drives.append({p: (code[p] >> bit) & 1 for p in pins})
            drives.append({p: 1 - ((code[p] >> bit) & 1) for p in pins})
        self._ctx('all', 'sweep')
        faulty = set()
        for _ in range(self.repeat):
            caps, _ = self._run(drives, 'sweep')
            for c, d in zip(caps, drives):
                for p in pins:
                    if self.bs.bit(c, p) != d[p]:
                        faulty.add(p)
        partners = {}
        fights = {}
        for f in sorted(faulty):
            found = []
            for g in pins + sorted(self.guards):
                if g == f:
                    continue
                drv = [{f: 0, g: 1}, {f: 1, g: 0}]
                self._ctx({f: 'opp', g: 'opp'}, 'partner')
                caps, _ = self._run(drv, 'partner')
                if any(self.bs.bit(c, f) != d[f] or self.bs.bit(c, g) != d[g] for c, d in zip(caps, drv)):
                    # Same rule as adjacent pairs: a misread alone could be f
                    # fighting some other net; a floating pin dragged by the
                    # other proves the path between these two.
                    if any(self._float_follow(x, y, repeat=8) == 'follows' for x, y in ((f, g), (g, f))):
                        found.append(g)
                    else:
                        fights.setdefault(f, []).append(g)
            partners[f] = found
        self.sweep = {'pins': pins, 'codes_bits': n, 'faulty': sorted(faulty), 'partners': partners,
                      'fights': fights}

    # ---- 5. SRAM through boundary scan ----
    def run_sram(self):
        """Write and read U8 through EXTEST. Proves every SRAM line end to end
        (FPGA joint, trace, SRAM joint), which the pin tests above cannot: an
        open joint on an SRAM pin passes them all.

        Data bus: walking 1s and 0s at address 0. Address bus: the classic
        power-of-two test -- fill address 0 and every 2^k with a pattern, then
        write the complement at one of them at a time and see which others
        changed (aliasing = a stuck, open or shorted address line)."""
        by_net = {n: p for p, n in B.NETS.items() if n}
        A = [by_net['SRAM_A%d' % i] for i in range(19)]
        D = [by_net['SRAM_D%d' % i] for i in range(8)]
        ce, oe, we = by_net['SRAM_CE_n'], by_net['SRAM_OE_n'], by_net['SRAM_WE_n']
        # Address lines the pin tests already found shorted or stuck are held
        # at 0 and left out: a fought-over address line scatters writes
        # across the chip and would implicate every other line.
        flagged = set(p for p, r in self.stuck.items() if r.get('status') not in ('ok', None))
        for r in self.pairs:
            if r.get('status') in ('SHORT', 'SUSPECT'):
                flagged.update((r['a'], r['b']))
        for f, gs in self.sweep.get('partners', {}).items():
            if gs:
                flagged.add(f)
                flagged.update(gs)
        skip = [i for i, p in enumerate(A) if p in flagged]
        test_bits = [i for i in range(19) if i not in skip]

        def v(addr, data, c, o, w):
            d = {p: (addr >> i) & 1 for i, p in enumerate(A)}
            d.update({p: (None if data is None else (data >> i) & 1) for i, p in enumerate(D)})
            d.update({ce: c, oe: o, we: w})
            return d

        seq, reads = [], []

        def write(addr, data):
            seq.extend([v(addr, data, 0, 1, 1), v(addr, data, 0, 1, 0), v(addr, data, 0, 1, 1),
                        v(addr, data, 1, 1, 1)])

        def read(addr, tag, expect):
            # Precharge the data bus to the complement of what should come
            # back (SRAM deselected), then release it and select the SRAM.
            # A released FPGA pad keeps its charge, so without this an open
            # data joint would read back exactly what the FPGA last wrote.
            seq.extend([v(addr, expect ^ 0xFF, 1, 1, 1), v(addr, None, 0, 0, 1), v(addr, None, 0, 0, 1)])
            reads.append((len(seq) - 1, tag))
            seq.append(v(addr, None, 1, 1, 1))

        # data bus at address 0
        data_pats = [1 << i for i in range(8)] + [0xFF ^ (1 << i) for i in range(8)] + [0x55, 0xAA]
        for pat in data_pats:
            write(0, pat)
            read(0, ('data', pat), pat)
        # control lines: each must be able to switch the SRAM off
        def read_ctl(tag, expect, c, o):
            seq.extend([v(0, expect ^ 0xFF, 1, 1, 1), v(0, None, c, o, 1), v(0, None, c, o, 1)])
            reads.append((len(seq) - 1, tag))
            seq.append(v(0, None, 1, 1, 1))
        write(0, 0x3C)
        read_ctl(('ctl', 'ce', 0x3C), 0x3C, 1, 0)       # CE# high: must NOT drive
        read_ctl(('ctl', 'oe', 0x3C), 0x3C, 0, 1)       # OE# high: must NOT drive
        seq.extend([v(0, 0xC3, 0, 1, 1)] * 3 + [v(0, 0xC3, 1, 1, 1)])   # "write" with WE# held high
        read(0, ('ctl', 'we', 0x3C), 0x3C)              # must still hold 0x3C
        # address bus
        P, Q = 0xAA, 0x55
        addrs = [0] + [1 << k for k in test_bits]
        for a in addrs:
            write(a, P)
        for j in [None] + test_bits:                 # None = the offset-0 (stuck-high) pass
            ta = 0 if j is None else 1 << j
            write(ta, Q)
            for a in addrs:
                if a != ta:
                    read(a, ('addr', j, a), P)
            write(ta, P)
        self._ctx('sram', 'sram')
        caps, ok = self._run(seq, 'sram')
        word = lambda c: sum(self.bs.bit(c, p) << i for i, p in enumerate(D))
        got = [(tag, word(caps[i])) for i, tag in reads]

        res = {'scan_ok': ok, 'data': [], 'addr': [], 'data_bits': {}, 'addr_bits': {}, 'addr_skipped': skip}
        for tag, w in got:
            if tag[0] == 'data':
                res['data'].append((tag[1], w))
        # per data bit: compare to what was written
        for i in range(8):
            exp = [(pat >> i) & 1 for pat, _ in res['data']]
            obs = [(w >> i) & 1 for _, w in res['data']]
            if exp == obs:
                st = 'ok'
            elif obs == [1 - x for x in exp]:
                st = 'open: reads only the precharge, the SRAM never drives it'
            elif all(x == 0 for x in obs):
                st = 'stuck-0'
            elif all(x == 1 for x in obs):
                st = 'stuck-1'
            else:
                twins = [j for j in range(8) if j != i and obs == [(pat >> j) & 1 for pat, _ in res['data']]]
                st = ('follows D%d' % twins[0]) if twins else 'bad'
            res['data_bits'][i] = st
        data_ok = all(st == 'ok' for st in res['data_bits'].values())
        res['responds'] = any(st == 'ok' for st in res['data_bits'].values())
        # control: a working line leaves the precharge (complement) on the bus
        res['ctl'] = {}
        good = [i for i, st in res['data_bits'].items() if st == 'ok']
        mask = sum(1 << i for i in good)
        for tag, w in got:
            if tag[0] != 'ctl':
                continue
            line, val = tag[1], tag[2]
            if line == 'we':
                ok_ = (w & mask) == (val & mask)
                why = 'a write with WE# held high still changed the memory: WE# is stuck low or open'
            else:
                # Fail only if the STORED byte shows up. A deselected bus is
                # not guaranteed to hold the precharge: on real boards it
                # sags, and a selected CY62148 with OE# high pulls it weakly
                # to 00 (measured) -- neither looks like 0x3C.
                ok_ = (w & mask) != (val & mask)
                why = ('the SRAM still drives its data with %s# high: %s# is stuck low or open'
                       % (line.upper(), line.upper()))
            res['ctl'][line] = 'ok' if ok_ else why
        # address: which lines alias
        # Writing the complement at one address and finding it at another
        # means the two addresses reach the same cell. Aliasing with address
        # 0 means that line never reaches the SRAM as a 1 (or as a 0): stuck,
        # open, or shorted to a rail -- the test cannot tell which, the pin
        # tests above can. Aliasing between 2^j and 2^k means A_j and A_k are
        # tied together.
        alias0, partners = set(), {}
        for tag, w in got:
            if tag[0] != 'addr' or w == P:
                continue
            j, a = tag[1], tag[2]
            if j is None:
                alias0.add(a.bit_length() - 1)
            elif a == 0:
                alias0.add(j)
            else:
                k = a.bit_length() - 1
                partners.setdefault(j, set()).add(k)
                partners.setdefault(k, set()).add(j)
        # A bad line also spoils reads that merely involve it (a write that
        # lands in the wrong place shows up when some other line's pass reads
        # that address), so report the smallest set of lines that explains
        # every anomaly: the lines aliasing with 0 themselves, plus a greedy
        # cover of the remaining pairs, highest-degree first.
        edges = set(tuple(sorted((j, k))) for j in partners for k in partners[j])
        culprits = set(alias0)
        rest = set(e for e in edges if not (set(e) & culprits))
        while rest:
            deg = {}
            for e in rest:
                for x in e:
                    deg[x] = deg.get(x, 0) + 1
            pick = max(sorted(deg), key=lambda x: deg[x])
            culprits.add(pick)
            rest = set(e for e in rest if pick not in e)
        res['addr_bits'] = {}
        for k in sorted(culprits):
            why = []
            if k in alias0:
                why.append('does not reach the SRAM (stuck, open, or shorted to a rail)')
            tied = sorted(j for j in partners.get(k, ()) if j in culprits)
            if tied:
                why.append('tied to %s' % ', '.join('A%d' % j for j in tied))
            if not why:
                why.append('aliases with other addresses')
            res['addr_bits'][k] = why
        res['data_ok'] = data_ok
        self.sram = res

    def run_all(self, sweep=True, sram=True):
        t0 = time.time()
        self.log('baseline ...')
        self.run_baseline()
        self.log('stuck test (%d pins) ...' % len(self.drive_pins))
        self.run_stuck()
        self.log('adjacent pairs ...')
        self.run_adjacent()
        if sweep:
            self.log('non-adjacent sweep ...')
            self.run_sweep()
        if sram:
            self.log('SRAM test ...')
            self.run_sram()
        self.elapsed = time.time() - t0


def _fmt_rd(bad):
    return '; '.join('drove %d/%d read %d/%d' % (b['drive'] + b['read']) for b in bad[:2])


def _fmt_samples(s):
    if not s:
        return '?'
    if all(x == s[0] for x in s):
        return 'constant %d' % s[0]
    return 'toggling (%d ones / %d)' % (sum(s), len(s))


# --------------------------------------------------------------------------
# Report
# --------------------------------------------------------------------------
def explain_stuck(t, p):
    st = t.stuck[p]['status']
    lvl = {'stuck-0': 0, 'stuck-1': 1}.get(st)
    cands = []
    for q in B.neighbours(p, t.corners):
        role, net = t.role[q], B.NETS.get(q)
        if role == 'rail':
            v = B.RAILS[net]
            ql = 0 if v < 0.8 else (1 if v > 2.0 else None)
            if ql is None or ql == lvl or st == 'unstable':
                cands.append('%s (%s)' % (B.label(q), net))
        elif role == 'observe':
            base = t.baseline.get(q, [])
            if lvl is None or (base and all(x == lvl for x in base)) or t.expect.get(q) == lvl:
                cands.append('%s (observe-only, reads %s)' % (B.label(q), _fmt_samples(base)))
        elif role == 'jtag':
            cands.append('%s (%s)' % (B.label(q), B.JTAG_PINS[q]))
        elif role == 'none':
            cands.append(B.label(q))
    return cands


def report(t, idcode=None, out=sys.stdout, verbose=False):
    w = lambda s='': out.write(s + '\n')
    findings = 0
    w()
    w('=' * 72)
    w('pinshort report -- XC6SLX9-TQG144 on the ICM Varsity')
    if idcode is not None:
        w('IDCODE 0x%08X (silicon rev %d), %d scans in %.1f s'
          % (idcode, idcode >> 28, t.bs.scans, getattr(t, 'elapsed', 0)))
    w('=' * 72)

    invalid = [p for p in t.drive_pins if t.stuck.get(p, {}).get('status') == 'invalid']
    fails = [p for p in t.drive_pins if t.stuck.get(p, {}).get('status', 'ok') not in ('ok', 'invalid')]
    # pins already accounted for by a flagged pair are not counted again
    in_pair = set()
    for r in t.pairs:
        if r['status'] in ('SHORT', 'SUSPECT', 'LEAK'):
            in_pair.update((r['a'], r['b']))
    w()
    w('Pins that cannot be driven to both levels: %d of %d' % (len(fails), len(t.drive_pins)))
    if invalid:
        w('  (stuck test discarded -- scan integrity failed -- for %s)' % ', '.join(B.label(p) for p in invalid))
    for p in fails:
        findings += p not in in_pair
        s = t.stuck[p]
        c = explain_stuck(t, p)
        w('  %-18s %-9s drove 0 read %s, drove 1 read %s' % (
            B.label(p), s['status'], ''.join(map(str, s['read0'])), ''.join(map(str, s['read1']))))
        if c:
            w('      adjacent candidates: %s' % ', '.join(c))
        else:
            w('      no neighbour explains it: short elsewhere on the net (via, SRAM/translator pin),')
            w('      a dead output, or an open pin with something else holding the net')

    w()
    w('Adjacent package pins:')
    order = {'SHORT': 0, 'SUSPECT': 1, 'LEAK': 2, 'invalid': 3, 'explained': 4, 'manual': 5,
             'untestable': 6, 'ok': 7, 'same-net': 8}
    pr = sorted(t.pairs, key=lambda r: (order.get(r['status'], 9), r['a']))
    counts = {}
    for r in t.pairs:
        counts[r['status']] = counts.get(r['status'], 0) + 1
    w('  ' + ', '.join('%s %d' % (k, counts[k]) for k in sorted(counts, key=lambda k: order.get(k, 9))))
    for r in pr:
        if r['status'] in ('ok', 'same-net', 'manual', 'untestable', 'explained') and not verbose:
            continue
        if r['status'] in ('SHORT', 'SUSPECT', 'LEAK'):
            findings += 1
        w('  %-10s %s - %s%s' % (r['status'], B.label(r['a']), B.label(r['b']),
                                 '  [corner]' if r['kind'] == 'corner' else ''))
        if r.get('why'):
            w('             %s' % r['why'])

    if t.sweep:
        w()
        sw = t.sweep
        w('Non-adjacent sweep over %d pins (%d-bit codes): %d pin(s) misread'
          % (len(sw['pins']), sw['codes_bits'], len(sw['faulty'])))
        seen = set()
        for f in sw['faulty']:
            for g in sw['partners'].get(f, []):
                key = tuple(sorted((f, g)))
                if key in seen:
                    continue
                seen.add(key)
                adj = g in B.neighbours(f, True)
                if not adj:
                    findings += 1
                w('  %-10s %s - %s%s' % ('SHORT', B.label(key[0]), B.label(key[1]),
                                         '  (adjacent, see above)' if adj else '  (NOT adjacent)'))
            if not sw['partners'].get(f):
                adj_short = [r for r in t.pairs if r['status'] == 'SHORT' and f in (r['a'], r['b'])]
                n_f = len(sw.get('fights', {}).get(f, []))
                if adj_short:
                    r = adj_short[0]
                    w('  %-10s %s misreads under the sweep -- the %s - %s short above' % (
                        'explained', B.label(f), B.label(r['a']), B.label(r['b'])))
                    continue
                findings += 1
                if n_f:
                    w('  %-10s %s misreads when driven against %d other pin(s) but pulls none of them: '
                      'it is fighting some other net' % ('SUSPECT', B.label(f), n_f))
                else:
                    w('  %-10s %s misread under the sweep but no single partner reproduces it'
                      % ('SUSPECT', B.label(f)))

    if t.sram:
        sr = t.sram
        by_net = {n: p for p, n in B.NETS.items() if n}

        def ends(net):
            return '%s (FPGA P%d, U8 pin %d)' % (net, by_net[net], B.SRAM_U8_PIN[net])
        w()
        w('SRAM U8 written and read through boundary scan:')
        if not sr['scan_ok']:
            findings += 1
            w('  scan integrity failed during the test -- results discarded')
        elif not sr['responds']:
            findings += 1
            w('  NO RESPONSE: nothing written could be read back. Check the SRAM control lines')
            w('  (%s, %s, %s), its power and ground, or the SRAM itself.'
              % (ends('SRAM_CE_n'), ends('SRAM_OE_n'), ends('SRAM_WE_n')))
            w('  read back: %s' % ', '.join('%02X->%02X' % (p, g) for p, g in sr['data'][:6]))
        else:
            badd = {i: st for i, st in sr['data_bits'].items() if st != 'ok'}
            badA = sr['addr_bits']
            badc = {k: why for k, why in sr.get('ctl', {}).items() if why != 'ok'}
            skipped = sr.get('addr_skipped', [])
            if skipped:
                w('  address lines %s left out: the pin tests above already found them shorted or stuck'
                  % ', '.join('A%d' % i for i in skipped))
            if not badd and not badA and not badc:
                w('  all 8 data lines, %s address lines and CE#/OE#/WE# OK'
                  % ('all 19' if not skipped else 'the other %d' % (19 - len(skipped))))
            for k, why in sorted(badc.items()):
                findings += 1
                w('  %-10s %s: %s' % ('CONTROL', ends('SRAM_%s_n' % k.upper()), why))
            for i, st in sorted(badd.items()):
                findings += 1
                w('  %-10s %s: %s' % ('DATA', ends('SRAM_D%d' % i), st))
            if badd:
                w('  (address test not reported: it needs working data lines -- fix those first)')
                badA = {}
            for k, why in sorted(badA.items()):
                findings += 1
                w('  %-10s %s: %s' % ('ADDRESS', ends('SRAM_A%d' % k), '; '.join(why)))
                fp = by_net['SRAM_A%d' % k]
                if 'does not reach' in why[0] and t.stuck.get(fp, {}).get('status') == 'ok':
                    w('             P%d itself drives both levels and has no short, so this is an OPEN: the'
                      % fp)
                    w('             FPGA joint (P%d), the trace, or the SRAM joint (U8 pin %d). Meter from the'
                      % (fp, B.SRAM_U8_PIN['SRAM_A%d' % k]))
                    w('             top of the P%d leg to the top of the U8 pin %d leg, board unpowered.'
                      % (fp, B.SRAM_U8_PIN['SRAM_A%d' % k]))

    w()
    exp_bad = []
    for p in t.observe_pins:
        e = t.expect.get(p)
        base = t.baseline.get(p, [])
        if e is not None and base and any(x != e for x in base):
            exp_bad.append(p)
    w('Observe-only pins (not driven) with nothing driven:')
    for p in t.observe_pins:
        e = t.expect.get(p)
        base = t.baseline.get(p, [])
        flag = ''
        if p in exp_bad:
            flag = '   <-- expected %d' % e
            findings += p not in in_pair
        w('  %-18s %s%s' % (B.label(p), _fmt_samples(base), flag))
    gb = [p for p, v in getattr(t, 'guard_readback', {}).items() if v != t.guards[p]]
    if gb:
        w('  guard pins not reading their driven level: %s' % ', '.join(B.label(p) for p in gb))

    w()
    fails = t.bs.integrity_failures
    if t.bs.echo_disabled:
        w('NOTE: output/control cells did not echo what was shifted in during the baseline -- this '
          'device captures them in EXTEST (the BSDL says it does not), so only the marker check was used.')
    if fails:
        findings += 1
        kinds = {}
        for _, k in fails:
            kinds[k] = kinds.get(k, 0) + 1
        w('SCAN INTEGRITY: %s' % ', '.join('%d %s failure(s)' % (n, k) for k, n in kinds.items()))
        for p, hits in sorted(t.integrity_by_pin.items()):
            w('  while driving %s: %s' % (B.label(p), ', '.join('%s=%d (%s)' % (w_, v, k) for v, k, w_ in hits[:4])))
        w('  marker = the bits shifted through did not come back intact (TDI/TDO/TCK/TMS)')
        w('  echo   = output/control cells did not read back what was shifted in')
    else:
        w('Scan integrity: every scan returned its marker and echoed its cells (%d scans).' % t.bs.scans)

    w()
    w('Adjacent pairs boundary scan cannot test -- check with a meter / magnifier:')
    for r in pr:
        if r['status'] in ('manual', 'untestable'):
            w('  %-18s - %-18s %s' % (B.label(r['a']), B.label(r['b']), r.get('why', '')))
    w()
    w('RESULT: %s' % ('%d finding(s)' % findings if findings else 'no shorts found'))
    return findings


def to_json(t, idcode):
    return {
        'idcode': idcode,
        'scans': t.bs.scans,
        'roles': {str(p): r for p, r in t.role.items()},
        'baseline': {str(p): v for p, v in t.baseline.items()},
        'stuck': {str(p): v for p, v in t.stuck.items()},
        'pairs': t.pairs,
        'sweep': t.sweep,
        'integrity_failures': [[repr(c), k] for c, k in t.bs.integrity_failures],
    }


# --------------------------------------------------------------------------
def find_bsdl(path):
    if path:
        return path
    for p in DEFAULT_BSDL:
        if os.path.exists(p):
            return p
    sys.exit('pinshort: no BSDL found. Pass --bsdl PATH to xc6slx9_tqg144.bsd (ISE: '
             'ISE_DS/ISE/spartan6/data/; or AMD\'s Spartan-6 BSDL download), or install '
             'urjtag (dnf install urjtag) which ships it as %s' % DEFAULT_BSDL[1])


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0],
                                 formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog='examples:\n'
                                 '  %(prog)s --bench --dlp-2232m                       (DLP-2232M module, MPSSE)\n'
                                 '  %(prog)s --bench --ft232r-cable                    (FTDI USB-serial cable + probe/)\n'
                                 '  %(prog)s --openocd-config interface/ftdi/digilent-hs2.cfg\n'
                                 '  %(prog)s --openocd-config interface/ftdi/ft232h-module-swd.cfg  (any FT232H)\n'
                                 '  %(prog)s --urjtag-cable xpc_ext                    (Xilinx Platform Cable USB)\n'
                                 '  %(prog)s --sim --sim-short 22,23                   (self-test, no hardware)\n')
    ap.add_argument('--bsdl', help='XC6SLX9 TQG144 BSDL (raw .bsd or urjtag part file)')
    g = ap.add_argument_group('adapter (pick one)')
    g.add_argument('--openocd-config', action='append', default=[], metavar='CFG',
                   help='openocd -f file for your adapter (repeatable)')
    g.add_argument('--openocd-command', action='append', default=[], metavar='CMD',
                   help='extra openocd -c command, e.g. "ftdi device_desc ..." (repeatable)')
    g.add_argument('--ft232r-cable', action='store_true',
                   help='FTDI TTL-232R-3V3 style USB-serial cable (e.g. SparkFun DEV-09717) bit-banged by '
                        'openocd: TCK=TXD(orange) TDI=RXD(yellow) TDO=RTS(green) TMS=CTS(brown)')
    g.add_argument('--dlp-2232m', action='store_true',
                   help='DLP-2232M / -2232ML / -2232H module (FT2232, MPSSE) via openocd, using the '
                        'bundled dlp-2232m.cfg: TCK=pin40 TDI=pin39 TDO=pin38 TMS=pin37, VCCIOA (18)=3.3V')
    g.add_argument('--openocd-connect', metavar='HOST:PORT',
                   help='use an openocd already running with the TAP declared (its tcl_port)')
    g.add_argument('--openocd', default='openocd', help='openocd binary')
    g.add_argument('--openocd-log', metavar='FILE', help='write openocd output here')
    g.add_argument('--urjtag-cable', metavar='DRIVER', help='urjtag cable driver, e.g. xpc_ext, ft2232')
    g.add_argument('--urjtag-param', action='append', default=[], metavar='K=V',
                   help='urjtag cable parameter, e.g. vid=0x0403 (repeatable)')
    g.add_argument('--speed', type=int, default=1000, help='TCK in kHz (default 1000)')
    g.add_argument('--sim', action='store_true', help='simulated board instead of hardware')
    g.add_argument('--sim-short', action='append', default=[], metavar='P,Q',
                   help='with --sim: inject a short between pins P and Q (repeatable)')
    ap.add_argument('--bench', action='store_true',
                    help='board on a breadboard with U4\'s inputs strapped to alternating levels '
                         '(see README): makes P42-P49 testable')
    ap.add_argument('--expect', action='append', default=[], metavar='PIN=V',
                    help='an observe-only pin must read V (0/1), e.g. 46=1 (repeatable)')
    ap.add_argument('--loopback', nargs='?', const='tdi', choices=('tdi', 'tck', 'tms'),
                    help='cable self-test with NO board: jumper the TDI (default), TCK or TMS wire to '
                         'the TDO wire and run')
    ap.add_argument('--repeat', type=int, default=2, help='repetitions per measurement (default 2)')
    ap.add_argument('--no-corners', action='store_true', help='skip the 4 corner pin pairs')
    ap.add_argument('--no-sweep', action='store_true', help='skip the non-adjacent sweep')
    ap.add_argument('--no-sram', action='store_true', help='skip the SRAM write/read test')
    ap.add_argument('--json', metavar='FILE', help='also write raw results as JSON')
    ap.add_argument('-v', '--verbose', action='store_true', help='list passing pairs too')
    ap.add_argument('--seed', type=int, help='RNG seed (markers; --sim behaviour)')
    a = ap.parse_args(argv)

    dev = bsdl.load(find_bsdl(a.bsdl))
    rng = random.Random(a.seed)
    log = lambda s: sys.stderr.write('pinshort: %s\n' % s)

    try:
        link = _open_link(a, ap, dev)
    except jtag.JtagError as e:
        sys.stderr.write('pinshort: %s\n' % e)
        return 2
    return _run(a, dev, rng, log, link)


def _open_link(a, ap, dev):
    if a.sim:
        import sim
        shorts = [tuple(int(x) for x in s.split(',')) for s in a.sim_short]
        link = sim.SimLink(dev, sim.Board(dev, shorts=shorts, rng=random.Random(a.seed),
                                          u4=B.BENCH_STRAPS if a.bench else None))
    elif a.urjtag_cable:
        link = jtag.UrJtag(dev.ir_len, a.urjtag_cable, a.urjtag_param, a.speed * 1000)
    elif a.openocd_config or a.openocd_command or a.openocd_connect or a.ft232r_cable or a.dlp_2232m:
        if a.dlp_2232m:
            a.openocd_config.insert(0, os.path.join(HERE, 'dlp-2232m.cfg'))
        if a.ft232r_cable:
            a.openocd_config.insert(0, 'interface/ft232r.cfg')
            a.openocd_command[:0] = ['ft232r tck_num TXD', 'ft232r tdi_num RXD',
                                     'ft232r tdo_num RTS', 'ft232r tms_num CTS']
        link = jtag.OpenOCD(dev.ir_len, dev.idcode[0] & 0x0FFFFFFF, a.openocd_config, a.openocd_command,
                            a.speed, a.openocd_connect, a.openocd, a.openocd_log)
    else:
        ap.error('pick an adapter: --ft232r-cable, --openocd-config CFG, --openocd-connect, '
                 '--urjtag-cable, or --sim')
    return link


def loopback_test(link, rng, trials=4):
    """Cable self-test, no board: TDI jumpered straight to TDO. Whatever is
    shifted out must come straight back (a bit of skew between the adapter's
    output and its TDO sampling is allowed). Returns (ok, message)."""
    n = 64
    mask = (1 << n) - 1
    seen = []
    # An instruction scan first: openocd refuses (asserts on) a DR scan to a
    # TAP it still believes is in BYPASS after init. Over a bare wire this is
    # just 6 bits in and out.
    # IDCODE, so a real device on the wires gives itself away instead of
    # passing as a 1-bit-skewed loopback (which BYPASS would look like).
    link.ir(0x09)
    for _ in range(trials):
        pat = rng.getrandbits(n) | (1 << 7) | 1          # never all 0 / all 1
        out = link.dr(n + 8, pat)
        seen.append(out)
        idc = out & 0xFFFFFFFF
        if (idc & 0xFFF) == 0x093 and (idc & 0x0FFFFFFF) != (pat & 0x0FFFFFFF):
            return True, ('this is not a loopback: a Xilinx device answered with IDCODE 0x%08X -- the chain '
                          'works, run without --loopback' % idc)
        shift = [k for k in range(-1, 8) if ((out >> k if k >= 0 else out << 1) & mask) == (
            pat if k >= 0 else (pat & (mask >> 1)) << 1)]
        if not shift:
            if out == 0:
                return False, ('TDO reads constant 0: the green (TDO/RTS) wire is shorted to GND or '
                               'the loopback jumper is not on TDI')
            if out == (1 << (n + 8)) - 1:
                return False, ('TDO reads constant 1: nothing reaches the green (TDO/RTS) wire -- '
                               'loopback jumper missing, or TDI (yellow) not driving')
            return False, 'bits came back scrambled (sent %016X, got %018X): bad wire/contact' % (pat, out)
    return True, ('cable OK: TDI -> TDO loopback returned every pattern (%d bit(s) of skew). The adapter, '
                  'openocd and the yellow/green wires work; TCK and TMS are not exercised by this test.'
                  % (shift[0] if shift[0] >= 0 else -1))


def loopback_line_test(link, line, n=72):
    """TCK or TMS jumpered to TDO, no board. The adapter samples TDO with TCK
    low, just before each rising edge, so during a DR scan:
      TCK -> TDO reads all 0     (an open wire reads all 1: the pull-up)
      TMS -> TDO reads 0...01    (TMS rises only on the last bit, to leave Shift-DR)
    """
    link.ir(0x09)
    out = link.dr(n, 0)
    allones = (1 << n) - 1
    color = {'tck': 'orange (TXD)', 'tms': 'brown (CTS)'}[line]
    if out == allones:
        return False, ('TDO reads constant 1: the %s wire is not driving the green (TDO) wire -- '
                       'open, wrong pin, or the jumper is not on it' % color)
    if line == 'tck':
        if out == 0:
            return True, 'TCK OK: the %s wire drives (reads low before every rising edge)' % color
        return False, 'TCK loop read %018X, expected all 0' % out
    if out in (1 << (n - 1), 1 << (n - 2), 3 << (n - 2)):
        return True, 'TMS OK: the %s wire drives (high only on the last bit of the scan)' % color
    if (out & 0xFFF) == 0x093:
        return True, 'this is not a loopback: a Xilinx device answered (IDCODE 0x%08X)' % (out & 0xFFFFFFFF)
    if out == 0:
        return False, ('TMS loop read all 0. With the FT232R cable a working brown wire reads a single 1 '
                       'on the last bit (the driver samples TDO after setting TMS), so the brown wire is '
                       'not driving high -- or, on other adapters, they sample before TMS changes and '
                       'this test is inconclusive')
    return False, 'TMS loop read %018X, expected a single 1 in the top bit' % out


def _run(a, dev, rng, log, link):
    if a.loopback:
        try:
            ok, msg = (loopback_test(link, rng) if a.loopback == 'tdi'
                       else loopback_line_test(link, a.loopback))
        finally:
            link.close()
        sys.stderr.write('pinshort: LOOPBACK %s: %s\n' % ('PASSED' if ok else 'FAILED', msg))
        return 0 if ok else 2
    bs = Bscan(dev, link, rng, log)
    try:
        try:
            idc, rev = bs.check_chain()
        except ChainError as e:
            sys.stderr.write('pinshort: CHAIN CHECK FAILED: %s\n' % e)
            sys.stderr.write('pinshort: to tell cable from board: unplug the probe, jumper the TDI wire to the '
                             'TDO wire, and run with --loopback (see README, "When the chain check fails")\n')
            return 2
        log('found %s, IDCODE 0x%08X' % (dev.entity, idc))
        bs.enter_extest()
        expect = dict(B.BENCH_STRAPS) if a.bench else {}
        for e in a.expect:
            p, v = e.split('=')
            expect[int(p.strip().lstrip('Pp'))] = int(v)
        t = Tester(bs, repeat=a.repeat, corners=not a.no_corners, expect=expect, log=log)
        try:
            t.run_all(sweep=not a.no_sweep, sram=not a.no_sram)
        finally:
            bs.leave_extest()
        n = report(t, idc, verbose=a.verbose)
        if a.json:
            with open(a.json, 'w') as f:
                json.dump(to_json(t, idc), f, indent=1, default=list)
        return 1 if n else 0
    finally:
        link.close()


if __name__ == '__main__':
    sys.exit(main())
