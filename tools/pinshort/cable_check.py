#!/usr/bin/env python3
"""
cable_check -- pin-level self-test of an FT232R USB-serial cable used as a
bit-banged JTAG adapter (pinshort --ft232r-cable). No board, no openocd.

It talks to the chip through libftdi1 (already on most Linux systems), puts
it in bit-bang mode, then drives each of the cable's output lines low and high
on its own and reads every pin back:

  * an output that does not read back what it is driven to is dead, shorted,
    or held by something on the wire;
  * whatever line is jumpered to the green (RTS) wire shows up there;
  * the EEPROM's per-pin INVERT flags are reported (a cable with TXD inverted
    clocks the JTAG TCK upside down).

  python3 cable_check.py            # first FT232R found (0403:6001)

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import argparse
import ctypes
import ctypes.util
import sys
import time

BITMODE_RESET = 0x00
BITMODE_BITBANG = 0x01          # asynchronous bit-bang: pins follow writes, read_pins samples now
INVERT = 30                     # enum ftdi_eeprom_value (libftdi1 ftdi.h)
CHIP_TYPE = 44

# FT232R bit-bang bit numbers, and the TTL-232R cable wire on each
PINS = [('TXD', 0, 'orange', 'TCK'), ('RXD', 1, 'yellow', 'TDI'), ('RTS', 2, 'green', 'TDO'),
        ('CTS', 3, 'brown', 'TMS'), ('DTR', 4, None, None), ('DSR', 5, None, None),
        ('DCD', 6, None, None), ('RI', 7, None, None)]
OUTPUTS = [p for p in PINS if p[0] in ('TXD', 'RXD', 'CTS')]
GREEN = 2


def load():
    name = ctypes.util.find_library('ftdi1') or 'libftdi1.so.2'
    try:
        lib = ctypes.CDLL(name)
    except OSError:
        sys.exit('cable_check: libftdi1 not found (Fedora: dnf install libftdi)')
    lib.ftdi_new.restype = ctypes.c_void_p
    lib.ftdi_free.argtypes = [ctypes.c_void_p]
    lib.ftdi_usb_open.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
    lib.ftdi_usb_close.argtypes = [ctypes.c_void_p]
    lib.ftdi_set_bitmode.argtypes = [ctypes.c_void_p, ctypes.c_ubyte, ctypes.c_ubyte]
    lib.ftdi_set_baudrate.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.ftdi_write_data.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    lib.ftdi_read_pins.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ubyte)]
    lib.ftdi_read_eeprom.argtypes = [ctypes.c_void_p]
    lib.ftdi_eeprom_decode.argtypes = [ctypes.c_void_p, ctypes.c_int]
    lib.ftdi_get_eeprom_value.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
    lib.ftdi_get_error_string.argtypes = [ctypes.c_void_p]
    lib.ftdi_get_error_string.restype = ctypes.c_char_p
    return lib


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    ap.add_argument('--vid', type=lambda s: int(s, 0), default=0x0403)
    ap.add_argument('--pid', type=lambda s: int(s, 0), default=0x6001)
    a = ap.parse_args()
    lib = load()
    ctx = lib.ftdi_new()

    def check(rc, what):
        if rc < 0:
            raise SystemExit('cable_check: %s failed (%d): %s'
                             % (what, rc, lib.ftdi_get_error_string(ctx).decode(errors='replace')))
        return rc

    check(lib.ftdi_usb_open(ctx, a.vid, a.pid), 'opening %04x:%04x' % (a.vid, a.pid))
    try:
        print('EEPROM:')
        if lib.ftdi_read_eeprom(ctx) >= 0 and lib.ftdi_eeprom_decode(ctx, 0) >= 0:
            inv = ctypes.c_int()
            check(lib.ftdi_get_eeprom_value(ctx, INVERT, ctypes.byref(inv)), 'reading INVERT')
            names = [n for n, b, _, _ in PINS if inv.value & (1 << b)]
            print('  inverted pins: %s' % (', '.join(names) if names else 'none'))
            if any(n in ('TXD', 'RXD', 'RTS', 'CTS') for n in names):
                print('  ** an inverted JTAG line will break the chain: TXD=TCK, RXD=TDI, RTS=TDO, CTS=TMS')
        else:
            print('  (could not read/decode: %s)' % lib.ftdi_get_error_string(ctx).decode(errors='replace'))

        mask = sum(1 << b for _, b, _, _ in OUTPUTS)
        check(lib.ftdi_set_baudrate(ctx, 9600), 'set baudrate')
        check(lib.ftdi_set_bitmode(ctx, mask, BITMODE_BITBANG), 'enter bit-bang')
        pins = ctypes.c_ubyte()

        def put(v):
            check(lib.ftdi_write_data(ctx, bytes([v]), 1), 'write')
            time.sleep(0.02)
            check(lib.ftdi_read_pins(ctx, ctypes.byref(pins)), 'read pins')
            return pins.value

        idle = put(0)
        print()
        print('All outputs driven low -- pin levels:')
        print('  ' + '  '.join('%s=%d' % (n, (idle >> b) & 1) for n, b, _, _ in PINS))
        print('  (inputs RTS/DTR/DSR/DCD/RI float high on their pull-ups unless something drives them)')

        print()
        print('Each output driven on its own (others low):')
        print('  %-14s %-10s %-10s %s' % ('line', 'drive 0', 'drive 1', 'green (RTS) reads'))
        bad = []
        follows = []
        for name, bit, color, jtag in OUTPUTS:
            r0 = put(0)
            r1 = put(1 << bit)
            put(0)
            s0, s1 = (r0 >> bit) & 1, (r1 >> bit) & 1
            g0, g1 = (r0 >> GREEN) & 1, (r1 >> GREEN) & 1
            ok = (s0, s1) == (0, 1)
            if not ok:
                bad.append((name, color, jtag, s0, s1))
            if (g0, g1) == (0, 1):
                follows.append((name, color))
            print('  %-14s reads %d    reads %d    %d / %d%s%s' % (
                '%s %s' % (color, name), s0, s1, g0, g1,
                '' if ok else '   <-- does not follow its drive',
                '   <-- jumpered to green' if (g0, g1) == (0, 1) else ''))
        put(0)
        print()
        for name, color, jtag, s0, s1 in bad:
            how = {(1, 1): 'stuck high', (0, 0): 'stuck low', (1, 0): 'INVERTED'}[(s0, s1)]
            print('PROBLEM: %s (%s, JTAG %s) is %s at the chip pin.' % (color, name, jtag, how))
        if not bad:
            print('All three outputs (orange TCK, yellow TDI, brown TMS) drive both levels.')
        if follows:
            print('Green (TDO) follows: %s' % ', '.join('%s %s' % (c, n) for n, c in follows))
        else:
            print('Green (TDO) follows none of the outputs (fine if nothing is jumpered to it).')
    finally:
        lib.ftdi_set_bitmode(ctx, 0, BITMODE_RESET)
        lib.ftdi_usb_close(ctx)
        lib.ftdi_free(ctx)


if __name__ == '__main__':
    main()
