#!/usr/bin/env python3
"""
bootjtag -- read and drive the MultiBoot boot manager over JTAG (J1), on the
bench: no PCjr needed.

    bootjtag.py status                   configuration registers + the boot
                                         manager's USER1 diagnostics
    bootjtag.py status --hex dbg=...     decode a sim dump instead
                                         (DUMP_DBG=1 sim/obj_dir_icap/icap_test)
    bootjtag.py jprogram                 reconfigure from flash 0x000000, like
                                         power-on (recovery runs its power-up
                                         decision)
    bootjtag.py iprog ADDR [--g5 N]      IPROG to flash ADDR (hex), writing
                                         GENERAL5 = N first (default 0) and
                                         GENERAL3/4 = fallback 0x000000
    bootjtag.py imgid BUILD_DIR          which image is running, by readback
                                         against recovery.bit and update.bit

Every configuration access goes through CFG_IN/CFG_OUT (UG380 Table 6-5) and
ends with a DESYNC: without it the config logic stays synced, the next
access's sync word is taken as packet data, and reads come back as the 0x2000
NOOP.

jprogram and iprog then stay off the configuration port until the boot chain
is over and wait for DONE, so `status` can run right after. Examples:
    bootjtag.py iprog 0 --g5 1      recovery with an attempt "in flight"
                                    (must stay: GENERAL5 >= MAX_TRIES)
    bootjtag.py iprog 0 --g5 0xFF   as after REBOOT RECOVERY (must stay)
    bootjtag.py iprog 0             recovery with GENERAL5 = 0 (jumps when the
                                    update slot is valid)

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import argparse
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))

IR_LEN, IDCODE = 6, 0x04001093                      # XC6SLX9
IR_USER1, IR_CFG_OUT, IR_CFG_IN, IR_JPROGRAM, IR_BYPASS = 0x02, 0x04, 0x05, 0x0B, 0x3F

SYNC = [0xFFFF, 0xAA99, 0x5566]
NOOP = 0x2000
DESYNC = SYNC + [0x30A1, 0x000D, NOOP, NOOP]        # CMD = DESYNC

# configuration registers read by status: name, address, words
REGS = (('STAT', 0x08, 2), ('BOOTSTS', 0x20, 1), ('GENERAL1', 0x13, 1),
        ('GENERAL2', 0x14, 1), ('GENERAL3', 0x15, 1), ('GENERAL4', 0x16, 1),
        ('GENERAL5', 0x17, 1))

CONFIG_S = 6.0          # stay off the config port: recovery + reset + probe + IPROG + update + reset + clear
SETTLE_S = 0.5          # then let the decision settle

# --- the configuration port ----------------------------------------------------


def cfg_in(link, words):
    """Shift 16-bit words into CFG_IN, MSB of the first word first."""
    bits = ''.join(format(w, '016b') for w in words)
    link.ir(IR_CFG_IN)
    link.dr(len(bits), int(bits[::-1], 2))           # the link shifts LSB first


def cfg_read(link, reg, nwords=1):
    """Read a configuration register (Type-1 read), then DESYNC. Returns the
    first word."""
    cfg_in(link, SYNC + [NOOP, 0x2800 | (reg << 5) | nwords] + [NOOP] * 4)
    link.ir(IR_CFG_OUT)
    n = 16 * nwords
    s = format(link.dr(n, 0), '0%db' % n)[::-1]
    cfg_in(link, DESYNC)
    return int(s[:16], 2)


def iprog_words(addr, g5, op=0x03, fallback_op=0x03, mode=None):
    """IPROG to `addr` (UG380 Table 7-1): GENERAL1/2 = target with the SPI read
    opcode, GENERAL3/4 = fallback 0x000000, GENERAL5 = g5, optional MODE_REG."""
    return ([0xFFFF] + SYNC + [NOOP,
            0x3261, addr & 0xFFFF,                   # GENERAL1
            0x3281, op << 8 | (addr >> 16 & 0xFF),   # GENERAL2
            0x32A1, 0x0000,                          # GENERAL3: fallback 0x000000
            0x32C1, fallback_op << 8,                # GENERAL4
            0x32E1, g5 & 0xFFFF]                     # GENERAL5
            + ([0x3301, mode & 0xFFFF] if mode is not None else [])     # MODE_REG
            + [0x30A1, 0x000E,                       # CMD = IPROG
               NOOP, NOOP, NOOP, NOOP])


def wait_done(link, timeout=10.0):
    # Keep off the configuration port until the whole boot chain is over: a
    # CFG_IN access during configuration makes JTAG the configuration source
    # (the device then waits, DONE Low / INIT_B High, for a JTAG bitstream),
    # and one interleaved with the boot manager's ICAP packets (the update
    # image's GENERAL5 clear, ~2-3 s in) corrupted a register write and the
    # next IPROG (watchdog strike-out, GENERAL2 read E800).
    time.sleep(CONFIG_S)
    t0 = time.time()
    while time.time() - t0 < timeout:
        time.sleep(0.2)
        try:
            st = cfg_read(link, 0x08, 2)
        except Exception:
            continue
        if st >> 13 & 1:
            return st
    raise SystemExit('DONE did not go High within %.0f s' % timeout)

# --- status: the USER1 diagnostics register -------------------------------------


DBG_BITS = 560
STATES = {0: 'RESET', 1: 'PU', 2: 'RUNSEQ', 3: 'DECIDE (waiting for the probe)', 4: 'IDLE (running)', 5: 'RDBS'}
WHY = {0: 'no decision yet', 1: 'jumped to update', 2: 'stayed: probe found no sync word',
       3: 'stayed: GENERAL5 >= MAX_TRIES', 4: 'stayed: BOOTSTS shows a failed boot',
       5: 'update image: cleared GENERAL5'}


def field(v, lo, n):
    return (v >> lo) & ((1 << n) - 1)


def decode(v, have_probe=True):
    """Lines describing the USER1 register value v (rtl/icm_varsity.v layout)."""
    out = []
    p = out.append
    if field(v, 0, 16) != 0xB007:
        p('USER1: no diagnostics register (magic %04X) -- image built without rtl/jtag_dbg.v?'
          % field(v, 0, 16))
        return out
    st, why = field(v, 16, 3), field(v, 22, 3)
    g5, bs = field(v, 32, 16), field(v, 48, 16)
    p('image          : %s' % ('recovery' if field(v, 31, 1) else 'update'))
    p('boot manager   : state %s, phase %d' % (STATES.get(st, st), field(v, 29, 2)))
    p('decision       : %s' % WHY.get(why, why))
    p('probe (synced) : valid=%d ok=%d     bootsts_failed=%d     read timeouts=%d'
      % (field(v, 19, 1), field(v, 20, 1), field(v, 21, 1), field(v, 25, 4)))
    p('ICAP read      : GENERAL5=%04X (cycle %d)  BOOTSTS=%04X (cycle %d)   (read cycle the word came on; 0 = never, read as FFFF)'
      % (g5, field(v, 64, 5), bs, field(v, 69, 5)))
    if have_probe:
        tries = field(v, 547, 2)
        p('slot probe     : done=%d ok=%d attempts=%d' % (field(v, 545, 1), field(v, 546, 1), tries))
        a1 = [field(v, 80 + 8 * k, 8) for k in range(20)]
        p('  attempt 1, bytes shifted in during 03 + address: %s' % ' '.join('%02X' % x for x in a1[:4]))
        p('  attempt 1, data at 0x400000: %s' % ' '.join('%02X' % x for x in a1[4:20]))
        for a in (2, 3):
            b = [field(v, 80 + 32 + (a - 1) * 128 + 8 * k, 8) for k in range(16)]
            p('  attempt %d, data at 0x400000: %s%s'
              % (a, ' '.join('%02X' % x for x in b), '' if a <= tries else '  (not run)'))
        dg = field(v, 496, 49)
        sr1 = field(dg, 0, 8)
        if tries > 1 or not field(v, 546, 1):
            p('  after attempt 1: SR1=%02X (BUSY=%d WEL=%d) SR2=%02X SR3=%02X JEDEC=%02X %02X %02X'
              % (sr1, sr1 & 1, sr1 >> 1 & 1, field(dg, 8, 8), field(dg, 16, 8),
                 field(dg, 24, 8), field(dg, 32, 8), field(dg, 40, 8)))
        p('  flash DO with CS# high before attempt 1: %d' % field(dg, 48, 1))
    return out


def describe_regs(regs):
    """GENERAL1-4 tell whether the boot manager issued an IPROG since power-on:
    the bitstreams don't write them, and after POR they read 0 (GENERAL2
    0x0300). An IPROG writes GENERAL1/2 = target address with the SPI read
    opcode (0x0340 for 0x40xxxx) and GENERAL4 = opcode:fallback address
    (0x0300), so a nonzero GENERAL4 marks an IPROG and GENERAL2[7:0]:GENERAL1 is
    the target. (GENERAL2's opcode byte does not always read back as written.)"""
    stat = regs['STAT']
    out = ['STAT     %04X   DONE=%d INIT_B=%d SWWD_strikeout=%d'
           % (stat, stat >> 13 & 1, stat >> 12 & 1, stat >> 15 & 1),
           'BOOTSTS  %04X' % regs['BOOTSTS'],
           'GENERAL1-5  %04X %04X %04X %04X  %04X' % tuple(regs['GENERAL%d' % k] for k in range(1, 6))]
    g2, g4, g5 = regs['GENERAL2'], regs['GENERAL4'], regs['GENERAL5']
    out.append('IPROG since power-on: %s' % ('yes, to 0x%02X%04X' % (g2 & 0xFF, regs['GENERAL1'])
                                           if g4 != 0 else 'no (GENERAL4 = %04X)' % g4))
    out.append('GENERAL5 = %d: %s' % (g5, 'update image cleared it (healthy)' if g5 == 0 and g4 != 0
                                      else 'attempt in flight / update never cleared it' if 0 < g5 < 0xFF
                                      else 'REBOOT RECOVERY sentinel' if g5 == 0xFF else 'power-on value'))
    return out

# --- imgid: configuration readback ----------------------------------------------
#
# Reads every configuration frame back (FDRO) and compares it with the FDRI
# frames of both .bit files. Frames that change at run time (BRAM, LUT RAM,
# SRLs) and frames that are the same in both images say nothing; the count of
# non-constant frames matching only one image does. Frame layout (UG380): 65
# words per frame, word 32 holds dynamic bits and is ignored; the readback
# starts with one dummy frame. Spartan-6 readback disturbs 9K block RAM (the
# microcode ROM), so the board needs a power cycle afterwards.


FW = 65


def bit_data(blob):
    """Xilinx .bit: 13-byte preamble, then fields a..d (2-byte length) and e
    (4-byte length + the configuration data)."""
    if blob[:2] != b'\x00\x09' or blob[13:14] != b'a':
        raise ValueError('not a Xilinx .bit file')
    p = 13
    while p < len(blob):
        key = blob[p:p + 1]
        p += 1
        if key == b'e':
            n = int.from_bytes(blob[p:p + 4], 'big')
            return blob[p + 4:p + 4 + n]
        p += 2 + int.from_bytes(blob[p:p + 2], 'big')
    raise ValueError('.bit has no data field')


def read_frames(path):
    with open(path, 'rb') as f:
        return fdri(bit_data(f.read()))


def fdri(data):
    """The frame words of the bitstream's Type-2 FDRI write."""
    i = data.find(b'\xaa\x99\x55\x66')
    w = [int.from_bytes(data[k:k + 2], 'big') for k in range(i, len(data) - 1, 2)]
    q = next(q for q in range(len(w)) if w[q] == 0x5060)
    n = (w[q + 1] << 16) | w[q + 2]
    return w[q + 3:q + 3 + n]


def readback(link, nwords):
    cfg_in(link, SYNC + [0x30A1, 0x0007, NOOP, NOOP,              # CMD = RCRC
                         0x3022, 0x0000, 0x0000,                  # FAR = 0
                         0x30A1, 0x0004,                          # CMD = RCFG
                         0x4880, nwords >> 16, nwords & 0xFFFF, NOOP, NOOP])   # read FDRO
    link.ir(IR_CFG_OUT)
    words = []
    for c in range(0, nwords, 4096):
        n = min(4096, nwords - c) * 16
        s = format(link.dr(n, 0), '0%db' % n)[::-1]
        words += [int(s[i:i + 16], 2) for i in range(0, n, 16)]
    cfg_in(link, DESYNC)
    link.ir(IR_BYPASS)
    return words


def score(rb, R, U):
    only = {'recovery': 0, 'update': 0}
    for k in range(len(R) // FW):
        idx = [k * FW + j for j in range(FW) if j != 32]
        f = [rb[i] for i in idx]
        r, u = f == [R[i] for i in idx], f == [U[i] for i in idx]
        if r != u:
            X = R if r else U
            if len(set(X[i] for i in idx)) > 1:                  # skip constant frames
                only['recovery' if r else 'update'] += 1
    return only

# --- commands ---------------------------------------------------------------------


def cmd_status(link, a):
    regs = {name: cfg_read(link, reg, n) for name, reg, n in REGS}
    link.ir(IR_USER1)
    v = link.dr(DBG_BITS, 0)                    # first bit out (dbg bit 0) is bit 0
    link.ir(IR_BYPASS)
    print('\n'.join(describe_regs(regs) + decode(v)))


def cmd_jprogram(link, a):
    link.ir(IR_JPROGRAM)
    link.ir(IR_BYPASS)
    st = wait_done(link, a.timeout)
    time.sleep(SETTLE_S)
    print('jprogram done: STAT %04X (DONE=1)' % st)


def cmd_iprog(link, a):
    cfg_in(link, iprog_words(int(a.addr, 16), int(a.g5, 0), int(a.op, 0), int(a.fallback_op, 0),
                             int(a.mode, 0) if a.mode else None))
    link.ir(IR_BYPASS)
    st = wait_done(link, a.timeout)
    time.sleep(SETTLE_S)
    print('iprog done: STAT %04X (DONE=1)' % st)


def cmd_imgid(link, a):
    R = read_frames(os.path.join(a.build, 'recovery.bit'))
    U = read_frames(os.path.join(a.build, 'update.bit'))
    rb = readback(link, len(R) + FW)[FW:]                        # drop the dummy frame
    only = score(rb, R, U)
    print('non-constant frames matching only recovery.bit: %d, only update.bit: %d'
          % (only['recovery'], only['update']))
    if only['update'] and not only['recovery']:
        print('running: update')
    elif only['recovery'] and not only['update']:
        print('running: recovery')
    else:
        print('running: neither image clearly (different build?)')
    print('readback disturbed block RAM: power-cycle the board before using it')


def main(argv=None, link=None):
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0].strip())
    ap.add_argument('--config', action='append', default=[],
                    help='OpenOCD adapter config (repeatable; default: dlp-2232m.cfg)')
    ap.add_argument('--speed', type=int, help='TCK kHz (default 1000; imgid 3000)')
    sub = ap.add_subparsers(dest='cmd', required=True)
    s = sub.add_parser('status', help='configuration registers + USER1 diagnostics')
    s.add_argument('--hex', help='decode a sim dump (dbg=... from DUMP_DBG=1 icap_test) instead')
    for name, what in (('jprogram', 'reconfigure from flash, like power-on'),
                       ('iprog', 'IPROG to a flash address')):
        s = sub.add_parser(name, help=what)
        if name == 'iprog':
            s.add_argument('addr', help='flash address (hex)')
            s.add_argument('--g5', default='0', help='GENERAL5 value to write first')
            s.add_argument('--op', default='0x03', help='SPI read opcode for GENERAL2 (MultiBoot)')
            s.add_argument('--fallback-op', default='0x03', help='SPI read opcode for GENERAL4 (fallback)')
            s.add_argument('--mode', help='also write MODE_REG (e.g. 0x2100: NEW_MODE, SPI x1)')
        s.add_argument('--timeout', type=float, default=10.0,
                       help='seconds to wait for DONE after the quiet time')
    s = sub.add_parser('imgid', help='which image is running (destructive readback)')
    s.add_argument('build', help='directory with recovery.bit and update.bit')
    a = ap.parse_args(argv)

    if a.cmd == 'status' and a.hex:
        h = a.hex.split('=', 1)[-1]
        print('\n'.join(decode(int(h, 16), have_probe=len(h) * 4 > 80)))
        return 0

    own = link is None
    if own:
        import openocd
        try:
            link = openocd.OpenOCD(IR_LEN, IDCODE, list(a.config) or [os.path.join(HERE, 'dlp-2232m.cfg')],
                                   speed_khz=a.speed or (3000 if a.cmd == 'imgid' else 1000))
        except openocd.JtagError as e:
            raise SystemExit('bootjtag: %s' % e)
    try:
        {'status': cmd_status, 'jprogram': cmd_jprogram, 'iprog': cmd_iprog,
         'imgid': cmd_imgid}[a.cmd](link, a)
    finally:
        if own:
            link.close()
    return 0


if __name__ == '__main__':
    sys.exit(main())
