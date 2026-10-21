"""
Raw JTAG scan backends for pinshort.

A backend does exactly two things, for a chain that holds one device:

  ir(opcode)            shift `opcode` into the instruction register
  dr(nbits, value)      shift `nbits` bits through the selected data register
                        (Capture-DR -> Shift-DR -> Update-DR) and return what
                        came out of TDO

Bit t of `value` is the t-th bit shifted in; bit t of the result is the t-th
bit seen on TDO. With the boundary register, bit k is therefore cell k
(cell 0 sits next to TDO).

Backends:
  OpenOCD  -- any adapter OpenOCD drives (FTDI FT2232H/FT232H incl. Digilent
              HS2, J-Link, CMSIS-DAP, ...). pinshort launches openocd with
              your interface config, or connects to one already running.
  urjtag   -- urjtag's Python binding; covers the Xilinx Platform Cable USB
              (cable "xpc_ext", firmware loaded by the udev rule urjtag ships)
              plus the usual FTDI / parallel cables.

Copyright (c) 2026 Interim Computer Museum
SPDX-License-Identifier: MIT
"""
import shlex
import socket
import subprocess
import time


class JtagError(Exception):
    pass


class OpenOCD(object):
    TAP = 'xc6s.tap'
    SEP = b'\x1a'

    def __init__(self, ir_len, idcode=None, configs=(), commands=(), speed_khz=1000,
                 connect=None, openocd='openocd', log_path=None):
        self.ir_len = ir_len
        self.proc = None
        self._log = None
        if connect:
            host, _, port = connect.rpartition(':')
            self._open(host or 'localhost', int(port))
            self.TAP = self._find_tap()
            return
        port = _free_port()
        args = [openocd]
        for f in configs:
            args += ['-f', f]
        for c in commands:
            args += ['-c', c]
        expected = (' -expected-id 0x%08x -ignore-version' % idcode) if idcode is not None else ''
        args += ['-c', 'adapter speed %d' % speed_khz,
                 '-c', 'gdb_port disabled', '-c', 'telnet_port disabled',
                 '-c', 'tcl_port %d' % port,
                 '-c', 'jtag newtap xc6s tap -irlen %d%s' % (ir_len, expected),
                 '-c', 'init']
        self._log = open(log_path, 'w') if log_path else subprocess.DEVNULL
        self.proc = subprocess.Popen(args, stdout=self._log, stderr=subprocess.STDOUT)
        self.cmdline = ' '.join(shlex.quote(a) for a in args)
        deadline = time.time() + 15
        while True:
            if self.proc.poll() is not None:
                raise JtagError('openocd exited (status %d) before it was ready.\n  %s%s'
                                % (self.proc.returncode, self.cmdline,
                                   ('\n  log: ' + log_path) if log_path else
                                   '\n  (re-run with --openocd-log FILE to see why)'))
            try:
                self._open('localhost', port)
                break
            except OSError:
                if time.time() > deadline:
                    self.close()
                    raise JtagError('timed out waiting for openocd on tcl port %d' % port)
                time.sleep(0.1)

    def _open(self, host, port):
        self.sock = socket.create_connection((host, port), timeout=10)
        self.buf = b''

    def _find_tap(self):
        names = self.cmd('jtag names').split()
        if len(names) != 1:
            raise JtagError('expected exactly one TAP in the running openocd, found: %r' % names)
        return names[0]

    def cmd(self, tcl):
        wrapped = 'if {[catch {%s} _r]} {set _r "ERR $_r"} else {set _r "OK $_r"}' % tcl
        self.sock.sendall(wrapped.encode() + self.SEP)
        while self.SEP not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise JtagError('openocd closed the connection')
            self.buf += chunk
        resp, _, self.buf = self.buf.partition(self.SEP)
        resp = resp.decode(errors='replace').strip()
        if resp.startswith('ERR'):
            raise JtagError('openocd: %s -> %s' % (tcl, resp[3:].strip()))
        return resp[2:].strip()

    def ir(self, opcode):
        self.cmd('irscan %s 0x%x' % (self.TAP, opcode))

    def reset(self):
        # TMS-only Test-Logic-Reset (does not depend on TDI being intact)
        self.cmd('jtag arp_init')

    def dr(self, nbits, value):
        out = self.cmd('drscan %s %d 0x%x' % (self.TAP, nbits, value))
        return int(out.split()[0], 16)

    def close(self):
        try:
            if getattr(self, 'sock', None):
                self.sock.close()
        finally:
            if self.proc:
                if self.proc.poll() is None:
                    self.proc.terminate()
                    try:
                        self.proc.wait(5)
                    except subprocess.TimeoutExpired:
                        self.proc.kill()
                self.proc = None
            if self._log not in (None, subprocess.DEVNULL):
                self._log.close()


class UrJtag(object):
    def __init__(self, ir_len, cable, cable_params=(), freq_hz=1000000):
        try:
            import urjtag
        except ImportError:
            raise JtagError('python urjtag binding not found (Fedora: dnf install urjtag python3-urjtag)')
        self.ir_len = ir_len
        self.c = urjtag.chain()
        self.c.cable(cable, *cable_params)
        if freq_hz:
            self.c.set_frequency(freq_hz)
        self.c.tap_detect()
        n = self.c.len()
        if n != 1:
            raise JtagError('expected exactly one device on the chain, urjtag found %d' % n)
        self.c.part(0)
        self.op = None
        self.known = set()
        self.cur = None

    def ir(self, opcode):
        self.op = opcode
        self.cur = None

    def reset(self):
        self.c.reset()          # TMS-only Test-Logic-Reset
        self.cur = None

    def dr(self, nbits, value):
        key = (self.op, nbits)
        name = 'PS%02X_%d' % key
        if key not in self.known:
            reg = 'PSR%d' % nbits
            try:
                self.c.add_register(reg, nbits)
            except Exception:
                pass                                    # already defined
            self.c.add_instruction(name, format(self.op, '0%db' % self.ir_len), reg)
            self.known.add(key)
        if self.cur != key:
            self.c.set_instruction(name)
            self.c.shift_ir()
            self.cur = key
        self.c.set_dr_in(format(value, '0%db' % nbits))
        self.c.shift_dr()
        return int(self.c.get_dr_out_string(), 2)

    def close(self):
        try:
            self.c.disconnect()
        except Exception:
            pass


def _free_port():
    s = socket.socket()
    s.bind(('localhost', 0))
    port = s.getsockname()[1]
    s.close()
    return port
