"""
Boundary-scan device description, parsed from the vendor BSDL.

Two input formats are accepted:

  * a raw IEEE 1149.1 BSDL file (Xilinx ships xc6slx9_tqg144.bsd with ISE,
    ISE_DS/ISE/spartan6/data/, and on the AMD BSDL download page), and
  * the pre-digested part file urjtag installs from that same BSDL
    (/usr/share/urjtag/xilinx/xc6slx9/xc6slx9_tqg144).

Neither file is committed to this repository (the Xilinx BSDL carries a
proprietary-notice header), so the tool loads one at run time.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import os
import re


class Cell(object):
    __slots__ = ('num', 'function', 'port', 'safe', 'ccell', 'disval', 'disrslt')

    def __init__(self, num, function, port, safe, ccell=None, disval=None, disrslt=None):
        self.num = num
        self.function = function    # input | output3 | output2 | bidir | control | controlr | internal
        self.port = port            # BSDL port name, or None for '*'
        self.safe = safe            # 0, 1 or None (X)
        self.ccell = ccell
        self.disval = disval
        self.disrslt = disrslt


class PortCells(object):
    """The boundary cells that belong to one bonded port."""
    __slots__ = ('port', 'input', 'output', 'control', 'disval', 'disrslt')

    def __init__(self, port):
        self.port = port
        self.input = None
        self.output = None
        self.control = None
        self.disval = None
        self.disrslt = None

    @property
    def drivable(self):
        return self.output is not None and self.control is not None

    @property
    def observable(self):
        return self.input is not None


class Device(object):
    def __init__(self):
        self.entity = None
        self.ir_len = None
        self.opcodes = {}           # name -> int
        self.bsr_len = None
        self.idcode = None          # (value, mask)
        self.cells = []             # index == cell number
        self.port_pins = {}         # port -> [pin, ...]  (pins as strings, e.g. 'P111')
        self.pin_port = {}          # pin -> port
        self.ports = {}             # port -> PortCells

    # ---- derived ----
    def _index(self):
        if len(self.cells) != self.bsr_len:
            raise ValueError('boundary register has %d cells, BOUNDARY_LENGTH says %d'
                             % (len(self.cells), self.bsr_len))
        for i, c in enumerate(self.cells):
            if c is None:
                raise ValueError('boundary cell %d missing' % i)
        for c in self.cells:
            if c.port is None:
                continue
            pc = self.ports.setdefault(c.port, PortCells(c.port))
            if c.function == 'input':
                pc.input = c.num
            elif c.function in ('output3', 'bidir'):
                pc.output = c.num
                pc.control = c.ccell
                pc.disval = c.disval
                pc.disrslt = c.disrslt
            elif c.function == 'output2':
                pc.output = c.num
        for name in ('EXTEST', 'SAMPLE', 'IDCODE', 'BYPASS'):
            if name not in self.opcodes:
                raise ValueError('BSDL has no %s instruction' % name)

    def pin_cells(self, pin):
        port = self.pin_port.get(pin)
        if port is None:
            return None
        return self.ports.get(port)

    def safe_vector(self):
        """Every output disabled, every other cell at its BSDL safe value."""
        v = 0
        for c in self.cells:
            bit = c.safe if c.safe is not None else 0
            if bit:
                v |= 1 << c.num
        # Force every control cell to its disable value (safe already is, for
        # Xilinx, but don't rely on it).
        for pc in self.ports.values():
            if pc.control is not None:
                if pc.disval:
                    v |= 1 << pc.control
                else:
                    v &= ~(1 << pc.control)
        return v


def _bits_to_int(s):
    return int(s, 2)


def _strip_comments(text):
    return '\n'.join(line.split('--', 1)[0] for line in text.splitlines())


def _attribute(text, name):
    """Return the concatenated string body of `attribute NAME of X : entity is "..." & "...";`."""
    m = re.search(r'attribute\s+%s\s+of\s+\w+\s*:\s*entity\s+is\s+(.*?);' % name,
                  text, re.S | re.I)
    if not m:
        return None
    body = m.group(1)
    strings = re.findall(r'"([^"]*)"', body)
    if strings:
        return ''.join(strings)
    return body.strip()


def parse_bsdl(text):
    dev = Device()
    raw = text
    text = _strip_comments(raw)

    m = re.search(r'\bentity\s+(\w+)\s+is', text, re.I)
    dev.entity = m.group(1) if m else None

    dev.ir_len = int(_attribute(text, 'INSTRUCTION_LENGTH'))
    dev.bsr_len = int(_attribute(text, 'BOUNDARY_LENGTH'))

    for name, code in re.findall(r'(\w+)\s*\(\s*([01]+)\s*\)', _attribute(text, 'INSTRUCTION_OPCODE')):
        dev.opcodes.setdefault(name.upper(), _bits_to_int(code))

    idc = _attribute(text, 'IDCODE_REGISTER')
    if idc:
        idc = re.sub(r'\s', '', idc)
        val = int(idc.replace('X', '0').replace('x', '0'), 2)
        mask = int(''.join('0' if ch in 'Xx' else '1' for ch in idc), 2)
        dev.idcode = (val, mask)

    # Pin map: the PIN_MAP_STRING constant named by the PHYSICAL_PIN_MAP generic.
    gm = re.search(r'PHYSICAL_PIN_MAP\s*:\s*string\s*:=\s*"(\w+)"', text, re.I)
    pmname = gm.group(1) if gm else None
    pm = None
    for cm in re.finditer(r'constant\s+(\w+)\s*:\s*PIN_MAP_STRING\s*:=\s*(.*?);', text, re.S | re.I):
        if pmname is None or cm.group(1).upper() == pmname.upper():
            pm = ''.join(re.findall(r'"([^"]*)"', cm.group(2)))
            break
    if pm is None:
        raise ValueError('no PIN_MAP_STRING found')
    for pm_m in re.finditer(r'(\w+)\s*:\s*(\([^)]*\)|[\w]+)', pm):
        port = pm_m.group(1)
        pins = pm_m.group(2).strip('()').split(',')
        pins = [p.strip() for p in pins if p.strip()]
        dev.port_pins[port] = pins
        for p in pins:
            dev.pin_port[p] = port

    br = _attribute(text, 'BOUNDARY_REGISTER')
    dev.cells = [None] * dev.bsr_len
    for cm in re.finditer(r'(\d+)\s*\(([^)]*)\)', br):
        num = int(cm.group(1))
        f = [x.strip() for x in cm.group(2).split(',')]
        port = None if f[1] == '*' else re.sub(r'\(.*', '', f[1])
        func = f[2].lower()
        safe = None if f[3].upper() == 'X' else int(f[3])
        ccell = disval = disrslt = None
        if len(f) >= 7:
            ccell, disval, disrslt = int(f[4]), int(f[5]), f[6].upper()
        dev.cells[num] = Cell(num, func, port, safe, ccell, disval, disrslt)
    dev._index()
    return dev


# Dedicated (non IO_Pnnn) ports of the XC6SLX9 TQG144, from the Xilinx BSDL
# PIN_MAP_STRING. Only needed for the urjtag format, which omits the pin map.
TQG144_DEDICATED = {
    'CMPCS_B': 'P72', 'DONE': 'P71', 'HSWAPEN': 'P144', 'PROGRAM_B': 'P37',
    'SUSPEND': 'P73', 'TCK': 'P109', 'TDI': 'P110', 'TDO': 'P106', 'TMS': 'P107',
}


def parse_urjtag(text, pin_map=None):
    """urjtag part-file format (generated by bsdl2jtag from the vendor BSDL)."""
    dev = Device()
    regs = {}
    ir_by_name = {}
    cells = {}
    for line in text.splitlines():
        t = line.split('#', 1)[0].split()
        if not t:
            continue
        if t[0] == 'signal':
            # bsdl2jtag drops the PIN_MAP; recover bonded pins from the port
            # name (Xilinx names user I/O ports IO_<pin>) or the fallback map.
            port = re.sub(r'\(.*', '', t[1])
            m = re.match(r'IO_(\w+)$', port)
            pin = m.group(1) if m else (pin_map or {}).get(port)
            if pin and port not in dev.port_pins:
                dev.port_pins[port] = [pin]
                dev.pin_port[pin] = port
        elif t[0] == 'instruction' and t[1] == 'length':
            dev.ir_len = int(t[2])
        elif t[0] == 'instruction' and len(t) >= 4:
            for name in t[1].upper().split('/'):        # 'SAMPLE/PRELOAD'
                ir_by_name.setdefault(name, _bits_to_int(t[2]))
        elif t[0] == 'register':
            regs[t[1]] = int(t[2])
        elif t[0] == 'bit':
            num = int(t[1])
            kind = t[2]                 # I O C B X
            safe = None if t[3] in '?X' else int(t[3])
            port = t[4] if len(t) > 4 and t[4] != '*' else None
            ccell = disval = disrslt = None
            if len(t) >= 8:
                ccell, disval, disrslt = int(t[5]), int(t[6]), t[7].upper()
            if port is None:
                func = 'controlr' if kind == 'C' else 'internal'
            elif kind == 'I':
                func = 'input'
            elif kind == 'O':
                func = 'output3' if ccell is not None else 'output2'
            elif kind == 'B':
                func = 'bidir'
            else:
                func = 'internal'
            cells[num] = Cell(num, func, port, safe, ccell, disval, disrslt)
    dev.opcodes = ir_by_name
    dev.bsr_len = regs.get('BSR')
    dev.cells = [cells.get(i) for i in range(dev.bsr_len)]
    dev._index()
    return dev


def _urjtag_idcode(path):
    """urjtag keeps the IDCODE outside the part file: <vendor>/PARTS maps the
    16-bit part number to the part directory, MANUFACTURERS maps the 11-bit
    JEDEC code to the vendor directory (layout: data/<vendor>/<part>/<file>)."""
    part_dir = os.path.dirname(os.path.abspath(path))
    vendor_dir = os.path.dirname(part_dir)

    def lookup(index, name):
        try:
            with open(index) as f:
                for line in f:
                    t = line.split('#', 1)[0].split()
                    if len(t) >= 2 and t[1] == name:
                        return t[0]
        except IOError:
            return None
        return None
    part = lookup(os.path.join(vendor_dir, 'PARTS'), os.path.basename(part_dir))
    mfr = lookup(os.path.join(os.path.dirname(vendor_dir), 'MANUFACTURERS'), os.path.basename(vendor_dir))
    if not part or not mfr:
        return None
    bits = part + mfr + '1'
    return int(bits, 2), (1 << len(bits)) - 1        # version nibble don't-care


def load(path):
    with open(path) as f:
        text = f.read()
    if re.search(r'^\s*bit\s+\d+\s+[IOCBX]\s', text, re.M) and 'BOUNDARY_REGISTER' not in text:
        dev = parse_urjtag(text, TQG144_DEDICATED)
        dev.entity = os.path.basename(path).upper()
        dev.idcode = _urjtag_idcode(path)
        if dev.idcode is None:
            raise ValueError('%s: urjtag part file without its PARTS/MANUFACTURERS index next to it '
                             '-- cannot tell the IDCODE; use the raw .bsd instead' % path)
        return dev
    return parse_bsdl(text)
