"""
OpenOCD link for bootjtag: starts openocd with an adapter config and drives
the one-device chain over its Tcl port.

  ir(opcode)            shift `opcode` into the instruction register
  dr(nbits, value)      shift `nbits` bits through the selected data register
                        and return what came out of TDO

Bit t of `value` is the t-th bit shifted in; bit t of the result is the t-th
bit seen on TDO.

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

    def __init__(self, ir_len, idcode, configs, speed_khz=1000, openocd='openocd'):
        self.proc = None
        self.sock = None
        port = _free_port()
        args = [openocd]
        for f in configs:
            args += ['-f', f]
        args += ['-c', 'adapter speed %d' % speed_khz,
                 '-c', 'gdb_port disabled', '-c', 'telnet_port disabled',
                 '-c', 'tcl_port %d' % port,
                 '-c', 'jtag newtap xc6s tap -irlen %d -expected-id 0x%08x -ignore-version'
                       % (ir_len, idcode),
                 '-c', 'init']
        self.proc = subprocess.Popen(args, stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT)
        deadline = time.time() + 15
        while True:
            if self.proc.poll() is not None:
                raise JtagError('openocd exited (status %d) before it was ready:\n  %s'
                                % (self.proc.returncode, ' '.join(shlex.quote(a) for a in args)))
            try:
                self.sock = socket.create_connection(('localhost', port), timeout=10)
                break
            except OSError:
                if time.time() > deadline:
                    self.close()
                    raise JtagError('timed out waiting for openocd on tcl port %d' % port)
                time.sleep(0.1)
        self.buf = b''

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

    def dr(self, nbits, value):
        out = self.cmd('drscan %s %d 0x%x' % (self.TAP, nbits, value))
        return int(out.split()[0], 16)

    def close(self):
        try:
            if self.sock:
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


def _free_port():
    s = socket.socket()
    s.bind(('localhost', 0))
    port = s.getsockname()[1]
    s.close()
    return port
