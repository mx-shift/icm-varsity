"""
ICM Varsity -- what is connected to each FPGA pin.

Source: the upstream MCL86jr KiCad netlist (MicroCoreLabs/Projects,
MCL86jr/PCBA/MCL86jr.net, Eeschema 5.1.5, 9/30/2020; md5 3a4bc022...).
The pin numbers were cross-checked against constraints/icm_varsity.ucf
(test_pinshort.py re-checks every LOC).

Each FPGA pin gets a net name and a role:

  drive    user I/O with output+input boundary cells that is safe to drive
           (nothing else on the board drives it with the guards below applied)
  observe  has an input cell but must NOT be driven: an external part drives
           it (U4 outputs, the oscillator), or it is a strap/config input
  rail     power/ground pin (no boundary cell) -- value given in volts
  jtag     TCK/TMS/TDI/TDO (no boundary cell; a short here breaks the scan)
  none     no boundary cell and not a rail (PROGRAM_B)

The role is derived from the BSDL (drivable vs input-only vs no cell) and
then overridden per pin here where the board makes driving unsafe.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""

PACKAGE_PINS = 144
PINS_PER_SIDE = 36

# pin number -> net name (None = FPGA pin not routed on the PCB).
# '#' comments list the other parts on the net.
NETS = {
      1: 'A13_5V',              # U9.3   (8088 socket, direct)
      2: 'A16_5V',              # U9.38
      3: 'GND',
      4: '+3V3',                # VCCO_3
      5: 'A12_5V',              # U9.4
      6: 'A17_5V',              # U9.37
      7: 'A11_5V',              # U9.5
      8: 'A18_5V',              # U9.36
      9: 'A10_5V',              # U9.6
     10: 'A19_5V',              # U9.35
     11: 'A9_5V',               # U9.7
     12: 'SSO_5V',              # U9.34
     13: 'GND',
     14: 'A8_5V',               # U9.8
     15: None,
     16: 'BUF2_DIR',            # U6.1   (AD transceiver direction)
     17: None,
     18: '+3V3',                # VCCO_3
     19: '+1V2',                # VCCINT
     20: '+3V3',                # VCCAUX
     21: 'BUF2_OE_n',           # U6.19
     22: 'AD7_3V',              # U6.18
     23: 'AD6_3V',              # U6.17
     24: None,
     25: 'GND',
     26: 'AD5_3V',              # U6.16
     27: 'AD4_3V',              # U6.15
     28: '+1V2',                # VCCINT
     29: None,
     30: None,
     31: '+3V3',                # VCCO_3
     32: 'AD3_3V',              # U6.14
     33: 'AD2_3V',              # U6.13
     34: 'AD1_3V',              # U6.12
     35: 'AD0_3V',              # U6.11
     36: '+3V3',                # VCCAUX
     37: 'FPGA_PROGRAM_n',      # R13 4.7k pull-up
     38: 'SPI_CS_n',            # U2.1 (config flash CS#), R15 4.7k pull-up
     39: 'FPGA_INIT_n',         # R14 4.7k pull-up
     40: 'HLDA_3V',             # U4.2   (U4 input, A side)
     41: 'ALE_3V',              # U4.9   (U4 input, A side)
     42: '+3V3',                # VCCO_2
     43: 'HOLD_3V',             # U4.17  (U4 OUTPUT -- U4 is hard-wired OE=GND, DIR=3V3)
     44: 'NMI_3V',              # U4.16  (U4 OUTPUT)
     45: 'INTR_3V',             # U4.15  (U4 OUTPUT)
     46: 'CLK_3V',              # U4.14  (U4 OUTPUT)
     47: 'RESET_3V',            # U4.13  (U4 OUTPUT)
     48: 'READY_3V',            # U4.12  (U4 OUTPUT)
     49: 'GND',
     50: 'RD_3V',               # U5.13  (U5 is DIR=GND: FPGA side is its input)
     51: 'WR_3V',               # U5.14
     52: '+1V2',                # VCCINT
     53: '+3V3',                # VCCAUX
     54: 'GND',
     55: 'IOM_3V',              # U5.15
     56: 'DTR_3V',              # U5.16
     57: 'DEN_3V',              # U5.17
     58: 'INTA_n_3V',           # U5.18
     59: 'BUF1_OE_n',           # U5.19
     60: 'FPGA_M1',             # R11 4.7k pull-DOWN
     61: 'SRAM_A4',             # U8.8
     62: 'SRAM_A5',             # U8.7
     63: '+3V3',                # VCCO_2
     64: 'SPI_MOSI',            # U2.5 (flash DI)
     65: 'SPI_MISO',            # U2.2 (flash DO)
     66: 'SRAM_A6',             # U8.6
     67: 'SRAM_A7',             # U8.5
     68: 'GND',
     69: 'FPGA_M0',             # R10 4.7k pull-up
     70: 'SPI_CCLK',            # R16 33R -> U2.6 (flash CLK)
     71: 'FPGA_DONE',           # R12 4.7k pull-up
     72: None,                  # CMPCS_B (input only)
     73: 'GND',                 # SUSPEND (input only), tied to GND
     74: 'SRAM_A12',            # U8.4
     75: 'SRAM_A14',            # U8.3
     76: '+3V3',                # VCCO_1
     77: 'GND',
     78: 'SRAM_A16',            # U8.2
     79: 'SRAM_A17',            # U8.1
     80: 'SRAM_D3',             # U8.17
     81: 'SRAM_D4',             # U8.18
     82: 'SRAM_D5',             # U8.19
     83: 'SRAM_D6',             # U8.20
     84: 'CLK_100MHZ',          # R1 33R <- Y1 oscillator output
     85: 'SRAM_D7',             # U8.21
     86: '+3V3',                # VCCO_1
     87: 'SRAM_CE_n',           # U8.22
     88: 'SRAM_A10',            # U8.23
     89: '+1V2',                # VCCINT
     90: '+3V3',                # VCCAUX
     91: 'GND',
     92: 'SRAM_OE_n',           # U8.24
     93: 'SRAM_A11',            # U8.25
     94: 'SRAM_A9',             # U8.26
     95: 'SRAM_A8',             # U8.27
     96: 'GND',
     97: 'SRAM_A13',            # U8.28
     98: 'SRAM_WE_n',           # U8.29
     99: 'SRAM_A18',            # U8.30
    100: 'SRAM_A15',            # U8.31
    101: None,
    102: None,
    103: '+3V3',                # VCCO_1
    104: None,
    105: None,
    106: 'JTAG_TDO',            # J1.5
    107: 'JTAG_TMS',            # J1.4
    108: 'GND',
    109: 'JTAG_TCK',            # J1.3
    110: 'JTAG_TDI',            # J1.2
    111: 'LED0',                # D1 cathode (anode via 330R to 3V3)
    112: 'LED1',                # D2
    113: 'GND',
    114: 'LED2',                # D3
    115: None,
    116: 'LED3',                # D4
    117: 'SRAM_D2',             # U8.15
    118: 'SRAM_D1',             # U8.14
    119: 'SRAM_D0',             # U8.13
    120: 'LED4',                # D5
    121: 'LED5',                # D6
    122: '+3V3',                # VCCO_0
    123: 'SRAM_A3',             # U8.9
    124: 'SRAM_A2',             # U8.10
    125: '+3V3',                # VCCO_0
    126: 'SRAM_A1',             # U8.11
    127: 'LED6',                # D7
    128: '+1V2',                # VCCINT
    129: '+3V3',                # VCCAUX
    130: 'GND',
    131: 'LED7',                # D8
    132: 'SRAM_A0',             # U8.12
    133: None,
    134: None,
    135: '+3V3',                # VCCO_0
    136: 'GND',
    137: None,
    138: None,
    139: None,
    140: None,
    141: None,
    142: 'A14_5V',              # U9.2
    143: 'A15_5V',              # U9.39
    144: '+3V3',                # HSWAPEN (input only), tied to 3V3
}

RAILS = {'GND': 0.0, '+3V3': 3.3, '+1V2': 1.2}

JTAG_PINS = {106: 'TDO', 107: 'TMS', 109: 'TCK', 110: 'TDI'}

# Pins with an input cell that must never be driven.
#   value: the level the pin should read when nothing is wrong, or None when
#   it legitimately changes (clocks) or is unknown (floating / host-dependent).
OBSERVE = {
     43: None,      # HOLD_3V   -- U4 output (depends on the host / bench)
     44: None,      # NMI_3V    -- U4 output
     45: None,      # INTR_3V   -- U4 output
     46: None,      # CLK_3V    -- U4 output, 4.77 MHz in a PCjr
     47: None,      # RESET_3V  -- U4 output
     48: None,      # READY_3V  -- U4 output
     84: None,      # CLK_100MHZ -- oscillator (100 MHz, samples look random)
     60: 0,         # M1: the BSDL says M0/M1 can only be captured, not updated
     69: 1,         # M0
     72: None,      # CMPCS_B: input-only, not routed on the PCB
     73: 0,         # SUSPEND: input-only, tied to GND
    144: 1,         # HSWAPEN: input-only, tied to +3V3
}

# --bench: on a breadboard (no PCjr) U4's inputs are free, so strap them to
# alternating levels. Every neighbouring pair in P42..P49 (3V3, U4 outputs,
# GND) then sits at different levels, and a bridge reads wrong.
#   FPGA pin: level      U4 input = 8088 socket pin (U9)
BENCH_STRAPS = {
     43: 0,         # HOLD_5V   U9.31 -> GND
     44: 1,         # NMI_5V    U9.17 -> +5V
     45: 0,         # INTR_5V   U9.18 -> GND
     46: 1,         # CLK_5V    U9.19 -> +5V
     47: 0,         # RESET_5V  U9.21 -> GND
     48: 1,         # READY_5V  U9.22 -> +5V
}

# U8 (CY62148, 512K x 8 SRAM) pin for each SRAM net, from the netlist -- for
# naming the far end of a failing line in the SRAM test.
SRAM_U8_PIN = {
    'SRAM_A0': 12, 'SRAM_A1': 11, 'SRAM_A2': 10, 'SRAM_A3': 9, 'SRAM_A4': 8, 'SRAM_A5': 7,
    'SRAM_A6': 6, 'SRAM_A7': 5, 'SRAM_A8': 27, 'SRAM_A9': 26, 'SRAM_A10': 23, 'SRAM_A11': 25,
    'SRAM_A12': 4, 'SRAM_A13': 28, 'SRAM_A14': 3, 'SRAM_A15': 31, 'SRAM_A16': 2, 'SRAM_A17': 1,
    'SRAM_A18': 30,
    'SRAM_D0': 13, 'SRAM_D1': 14, 'SRAM_D2': 15, 'SRAM_D3': 17, 'SRAM_D4': 18, 'SRAM_D5': 19,
    'SRAM_D6': 20, 'SRAM_D7': 21,
    'SRAM_CE_n': 22, 'SRAM_OE_n': 24, 'SRAM_WE_n': 29,
}

# Pins that are held at a fixed value in every vector unless the pin itself
# is the one under test. They stop the test patterns from doing anything to
# the rest of the board:
#   SPI_CS_n high, CCLK low  -> the config flash never sees a clocked command
#                               (only one of the two ever moves at a time)
#   SRAM_CE_n/OE_n/WE_n high -> SRAM never drives its data bus, never writes
#   BUF1_OE_n/BUF2_OE_n high -> U5/U6 outputs off (no strobes to the host bus)
#   BUF2_DIR low             -> U6 never drives the FPGA-side AD pins, even
#                               while BUF2_OE_n is the pin under test
GUARDS = {
     38: 1,         # SPI_CS_n
     70: 0,         # SPI_CCLK
     87: 1,         # SRAM_CE_n
     92: 1,         # SRAM_OE_n
     98: 1,         # SRAM_WE_n
     59: 1,         # BUF1_OE_n
     21: 1,         # BUF2_OE_n
     16: 0,         # BUF2_DIR
}

# Pins worth a note in the report when they come up.
NOTES = {
     37: 'PROGRAM_B has no observable boundary cell: a short here is invisible to '
         'the scan but holds the FPGA in reset (DONE never rises).',
    144: 'HSWAPEN is tied to +3V3 on this board, so P143/P144 bridging shows up as '
         'A15 stuck high.',
     73: 'SUSPEND is tied to GND on this board, so P72/P73 or P73/P74 bridging '
         'shows up as the neighbour stuck low.',
}


def side(pin):
    return (pin - 1) // PINS_PER_SIDE


def adjacent_pairs(corners=True):
    """(a, b, kind) for every pair of physically neighbouring package pins.

    kind is 'side' for pins next to each other along one edge of the TQFP, or
    'corner' for the last pin of one edge and the first pin of the next (they
    sit at right angles across the package corner -- farther apart, but a
    solder blob can still reach)."""
    out = []
    for p in range(1, PACKAGE_PINS + 1):
        q = p % PACKAGE_PINS + 1
        kind = 'side' if side(p) == side(q) else 'corner'
        if kind == 'corner' and not corners:
            continue
        out.append((p, q, kind))
    return out


def neighbours(pin, corners=True):
    out = []
    for a, b, _ in adjacent_pairs(corners):
        if a == pin:
            out.append(b)
        elif b == pin:
            out.append(a)
    return out


def label(pin):
    net = NETS.get(pin)
    return 'P%d(%s)' % (pin, net if net else 'n/c')
