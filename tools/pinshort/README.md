# pinshort — find solder shorts on the FPGA pins

`pinshort` uses JTAG boundary scan (IEEE 1149.1 EXTEST) through **J1** to find
bridges between neighbouring pins of the XC6SLX9 TQG144 (0.5 mm pitch), and
shorts from FPGA pins to the power rails or to anything else on the board.

It needs **no bitstream**: EXTEST works on a blank FPGA and on one that will not
configure, which is usually what a shorted board looks like. The flash is never
written; the guards below keep it from ever seeing a clocked command.

## Hook-up

J1 (6-pin, from the MCL86jr netlist):

| J1 | signal | FPGA pin |
|---|---|---|
| 1 | +3V3 (VREF for the cable) | — |
| 2 | TDI | P110 |
| 3 | TCK | P109 |
| 4 | TMS | P107 |
| 5 | TDO | P106 |
| 6 | GND | — |

The order is **not** the Xilinx flying-lead order (VREF, GND, TCK, TDO, TDI,
TMS), so wire it lead by lead.

### Solderless probe for J1 (`probe/jtag_probe.scad`)

J1 is unpopulated. The 3D-printed probe holds six male dupont jumper pins on
the J1 hole pattern, offset alternately ±0.25 mm across the row. Pushed into
the plated holes, each pin is pressed against the opposite side of its hole
from its neighbours (the "locking header footprint" trick), so it grips and
makes contact without solder. Pin 1 (+3V3) feeds a DLP-2232M's VCCIOA. With
the FT232R cable, leave that jumper unconnected, or print with
`-D use_pin1=false` to make pin 1 solid.

```sh
openscad -o build/jtag_probe.stl tools/pinshort/probe/jtag_probe.scad
```

* Print it upright, bottom on the bed, in PLA or PETG with a 0.4 mm nozzle
  and 0.1–0.15 mm layers. There is one short bridge, over the pin cavity.
* Push the jumpers' male ends in from the top until each housing bottoms on
  the shelf. The side is engraved 3V3, TDI, TCK, TMS, TDO and GND, and the
  notch marks the pin-1 end. Once a fit works, a drop of glue along the top
  makes it a permanent cable.
* Press it onto J1 from the component side, with the notch at J1's square
  pad. The pins stick 0.5 mm out of the bottom of the board.
* Measure your jumpers first. The defaults assume a 2.54 mm housing and
  6.0 mm of exposed pin. Set `pin_exposed`, `housing_w`, `stagger` and
  `housing_clr` with `-D name=value`. If the probe falls out, raise
  `stagger` (try 0.3). If it needs real force, lower it (0.2). If the
  housings are loose in their cells, lower `housing_clr` (default 0.20, a
  light slip fit); if they bind, raise it.

### Wiring a DLP-2232M module (recommended)

The DLP-2232M (FT2232D) has a real JTAG engine (MPSSE), and it plugs into the
breadboard right next to the board. That keeps every wire a few centimetres
long, which matters: on a long jumper harness with one ground wire, each
rising TDO edge glitched TCK. `--dlp-2232m` uses the bundled
`dlp-2232m.cfg`. The same pins work on the DLP-2232ML and DLP-2232H.

| module pin | signal | to |
|---|---|---|
| 40 (ADBUS0) | TCK | J1 pin 3 |
| 39 (ADBUS1) | TDI | J1 pin 2 |
| 38 (ADBUS2) | TDO | J1 pin 5 |
| 37 (ADBUS3) | TMS | J1 pin 4 |
| 14, 15 | GND | J1 pin 6 **and** the breadboard ground next to the board |
| 18 (VCCIOA) | I/O supply | **+3.3 V**: J1 pin 1 (the probe's 3V3 pin) |
| 19 – 20 | EXT5V – PORTVCC | jumpered together, for USB bus power |

* VCCIOA sets the module's I/O level and has no internal supply on the -M.
  Taking it from the board's own +3V3 matches the FPGA's JTAG level exactly.
  Never connect it to 5 V.
* Keep TCK, TMS, TDI and TDO short, with ground close by.

```sh
tools/pinshort/pinshort.py --bench --dlp-2232m
```

### Wiring the FTDI USB-serial cable

The SparkFun FTDI cable (DEV-09717, an FTDI TTL-232R-3V3) has no JTAG engine.
openocd bit-bangs its four signal lines (`--ft232r-cable` sets this up):

| J1 pin (probe label) | signal | cable wire |
|---|---|---|
| 2 | TDI | **yellow** (RXD) |
| 3 | TCK | **orange** (TXD) |
| 4 | TMS | **brown** (CTS) |
| 5 | TDO | **green** (RTS) |
| 6 | GND | **black** (GND) |
| — | — | **red (VCC, +5 V): leave unconnected** |

* The cable's **I/O must be 3.3 V**. That is the "-3V3" / "3.3V I/O" version,
  which DEV-09717 is. A 5 V-I/O cable would overdrive the FPGA's JTAG pins.
* **Never connect the red wire** to anything on the board.
* Bit-banged JTAG is slow and the jumpers are unterminated. If the chain
  check fails, try `--speed 250`.

```sh
tools/pinshort/pinshort.py --bench --ft232r-cable
```

The board has to be powered. Its +3V3 and +1V2 LDOs run off the 8088
socket's +5 V. The intended setup is **on a breadboard**, run with `--bench`:

| 8088 socket (U9) pin | signal | connect to |
|---|---|---|
| 40 | +5V | +5 V supply |
| 1, 20 | GND | ground |
| 31 | HOLD | GND |
| 17 | NMI | +5 V |
| 18 | INTR | GND |
| 19 | CLK | +5 V |
| 21 | RESET | GND |
| 22 | READY | +5 V |

Direct wires or ~10 kΩ resistors both work. U4 (an LVC245) is 5 V tolerant
and wired permanently enabled, so these six straps are what it drives onto
FPGA pins P43–P48. Those pins can only be read, never driven. Strapping them
to alternating levels means every neighbouring pair from P42 (+3V3) to P49
(GND) sits at different levels, so a bridge anywhere in that block reads
wrong. Without the straps U4's inputs float and that block is mostly
untestable.

A bridge pulls one pin off its strap, and its two neighbours are both at the
level it reads, so the report names the pin and both candidates ("bridged to
one of P42 / P44"). When two U4 outputs fight each other and read identical
changing samples, the pair is named exactly.

Nothing else needs connecting: the other socket pins are outputs from the
board or unused.

It also works **in a powered PCjr** (leave off `--bench`). Both translator
enables stay off, so RD/WR/IO/M never reach the PCjr bus. A8–A19 and SSO
toggle with no strobes. Each enable is switched on for about 1 ms while it is
the pin under test, so the PCjr may see a stray cycle. Power-cycle it
afterwards.

## Running it

You need the Xilinx BSDL for `XC6SLX9_TQG144`. It is not committed here because
of its proprietary notice. Any of these works:

* `sudo dnf install urjtag`: installs `/usr/share/urjtag/xilinx/xc6slx9/xc6slx9_tqg144`,
  which pinshort finds automatically;
* the ISE copy `ISE_DS/ISE/spartan6/data/xc6slx9_tqg144.bsd` (also found
  automatically at `/opt/Xilinx/14.7/...`), or AMD's Spartan-6 BSDL download;
  pass `--bsdl PATH`.

Then pick an adapter.

**OpenOCD** (`dnf install openocd`) works with any adapter it supports. Pass your
interface config; pinshort starts openocd, declares the TAP, and talks to it
over the TCL port:

```sh
tools/pinshort/pinshort.py --bench --openocd-config interface/ftdi/digilent-hs2.cfg
tools/pinshort/pinshort.py --bench --openocd-config interface/ftdi/um232h.cfg   # FT232H module
tools/pinshort/pinshort.py --bench --openocd-config interface/jlink.cfg
```

Add `--openocd-command "..."` for extra `-c` lines (serial number, layout) and
`--openocd-log FILE` if openocd will not start. `--openocd-connect HOST:PORT`
uses an openocd you started yourself; the chain must hold just the FPGA.

**urjtag** (`dnf install urjtag python3-urjtag`) covers the **Xilinx Platform
Cable USB / USB II**, which openocd does not drive:

```sh
tools/pinshort/pinshort.py --bench --urjtag-cable xpc_ext
```

`--speed` sets TCK in kHz (default 1000). A full run is about 3,500 scans,
which takes seconds. The exit status is 0 when the board is clean, 1 when there
are findings, and 2 when the JTAG chain itself failed. `--json FILE` keeps the
raw readings and `-v` also lists the pairs that passed.

### When the chain check fails

An IDCODE of `0xFFFFFFFF` means TDO never moved. The FPGA only drives TDO
while it is shifting; otherwise the line floats and the cable's pull-up reads
1. Either no TCK/TMS edges are reaching the FPGA, or the TDO wire is not
connected. JTAG works whether or not the FPGA is configured, so a board that
runs its bitstream should always answer. Work from the cable inwards:

1. **Cable and openocd alone.** Take the probe off the board and jumper the
   yellow (TDI) wire straight to the green (TDO) wire. Then run
   `pinshort.py --ft232r-cable --loopback`. It should print `LOOPBACK PASSED:
   cable OK`. If it doesn't, the fault is in the cable, the openocd install or
   USB permissions, not the board. Then move the green wire's jumper to orange
   and run `--loopback tck` (it should read all 0), and to brown and run
   `--loopback tms` (it should read 0…01). Together these prove every signal
   wire of the cable. Underneath openocd, `python3 tools/pinshort/cable_check.py`
   drives each FT232R line directly through libftdi1. It reports any pin that
   doesn't follow its drive, which line is jumpered to green, and whether the
   EEPROM inverts any pins.
2. **Probe orientation.** The notch and "1" go at J1's square pad (pin 1,
   +3V3). Reversed, the black GND wire lands on +3V3 and the signals land on
   the wrong pins.
3. **Probe contact.** With the board powered and the jumpers unplugged from
   the cable, measure each jumper's free end against board GND. TDI (yellow)
   and TMS (brown) have pull-ups inside the FPGA, so they should read about
   3.3 V. About 0 V or a floating reading means that pin is not touching its
   hole: raise `stagger` and reprint, or push the probe fully home. Also
   check continuity from the black jumper to the board's GND (8088 socket
   pin 1 or 20). The most direct check is with the board **unpowered**: on the
   bottom of the board, put one meter probe on a pin tip sticking out of a J1
   hole and the other on that hole's copper ring. A pin that grips its hole
   reads about 0 Ω.
4. **Slower clock.** Try `--speed 100`. The jumpers are long and
   unterminated.
5. **The board itself.** If steps 1–4 pass, look at P105–P111 on the FPGA.
   P107 (TMS) and P109 (TCK) sit either side of P108 (GND), and a bridge there
   stops the TAP dead. These are among the pairs the scan cannot test, so
   check them under magnification, or measure J1 pins 3 and 4 to pin 6 with
   the board unpowered (it should not read near 0 Ω).

### Self-test without hardware

```sh
tools/pinshort/pinshort.py --sim                       # clean board -> "no shorts found"
tools/pinshort/pinshort.py --sim --sim-short 22,23 --sim-short 2,3
PINSHORT_BSDL=/path/to/xc6slx9_tqg144.bsd python3 tools/pinshort/test_pinshort.py
```

`sim.py` models the board's rails, U4 outputs, oscillator, strap resistors,
LEDs, floating-node charge and driver contention. The tests inject every class
of fault the tool claims to find. Set `PINSHORT_OPENOCD=/usr/bin/openocd` to
also run the end-to-end test through a real openocd: `sim_tap.py` puts the
simulated board behind a TAP state machine on the `remote_bitbang` protocol.
It is slow, because every TCK edge is a socket round-trip. You can also point
pinshort at it by hand:

```sh
python3 tools/pinshort/sim_tap.py --bsdl BSDL --port 4444 --short 22,23 &
tools/pinshort/pinshort.py --openocd-command "adapter driver remote_bitbang" \
    --openocd-command "remote_bitbang host localhost" --openocd-command "remote_bitbang port 4444"
```

## What it does

0. **Chain check.** It reads IDCODE (0x?4001093), runs a 65-bit BYPASS
   loop-through and checks that the boundary register is 612 bits. If this
   fails, nothing else runs; the message names the pins to look at
   (P105–P111 for the JTAG pins).
1. **Baseline.** It samples every observe-only pin 32 times with nothing
   driven.
2. **Stuck test.** Each of the 93 drivable pins is driven 0 then 1 on its own
   (everything else tri-stated) and read back. A pin that cannot reach both
   levels is shorted to a rail or to something driving it. The report lists
   the adjacent candidates: GND / +3V3 / +1V2 pins, HSWAPEN (tied to +3V3),
   SUSPEND (tied to GND), and observe-only neighbours at the stuck level.
3. **Adjacent pairs.** All 144 neighbouring pin pairs, including the 4 corner
   pairs:
   * **Both drivable — opposite drive.** A solder bridge makes the two pins
     one node, and both input buffers read that same node, so at least one
     pin reads back wrong. This is definitive for hard bridges.
   * **Both drivable — float test (both directions).** One pin is precharged
     to ¬v and tri-stated, then its neighbour is driven to v. A control scan
     does the same with the neighbour left at ¬v. If the floating pin follows
     its neighbour only when the neighbour moves, it is reported as **LEAK**:
     a resistive bridge that the drivers overpower (flux, a whisker, a
     partial bridge). It must follow both up and down, and a third control
     must rule it out: a distant pin on the same kind of net moving instead.
     On a real board the floating SRAM nets drift one way, with leakage that
     depends on the overall pin state, and only these two rules reject that.
     A positive result is re-run 8× before it is reported.
   * **Drivable next to observe-only** (oscillator, M0/M1 straps): the
     drivable pin is toggled 16×. A short is reported if the observe-only pin
     follows it, or if the drivable pin is overpowered towards the
     neighbour's level.
   * **Two observe-only pins** (the U4 outputs P43–P48): neither can be
     driven. With `--bench` each must read its strap. Without it, a pair is
     cleared only if it was ever seen reading differently; otherwise it is
     listed for a manual check.
   * **Rail / JTAG / PROGRAM_B neighbours** have no boundary cell. They are
     inferred from the stuck test and the per-scan integrity check, or listed
     for a meter check (rail-to-rail pairs and PROGRAM_B).
4. **Non-adjacent sweep.** Every drivable non-guard pin gets a unique 7-bit
   code; the code and its complement are driven across all pins at once.
   Any misread pin is then paired off against every other pin to find the
   partner. This catches shorts away from the FPGA, at a via or at the SRAM or
   translator pins.

5. **SRAM test.** U8 is written and read entirely through boundary scan. That
   proves each SRAM line end to end (FPGA joint, trace, SRAM joint), which the
   pin tests can't: an open joint on an SRAM pin passes all of them.
   * **Data lines:** walking 1s and 0s at address 0. Before each read the bus
     is precharged to the inverse of the expected value, so an open line can't
     read back its own leftover charge.
   * **Control lines:** with CE# or OE# high the SRAM must not put its data on
     the bus, and a write with WE# high must not change memory.
   * **Address lines:** the power-of-two aliasing test. A line that never
     reaches the SRAM, while its FPGA pin drives fine, is reported as an
     **open**, naming both ends (FPGA pin and U8 pin) to meter between.
   * Address lines the pin tests already found shorted are left out, since a
     fought-over line scatters writes across the chip.

   `--no-sram` skips it.

**Integrity on every scan.** A random 32-bit marker is shifted through behind
the 612 bits and must come back out of TDO, and every output/control cell must
read back what was shifted in last time. A bad cable, or a bridge onto
TDI/TDO/TCK/TMS, therefore cannot produce a clean-looking report. If a marker
failure happens, the TAP is reset with TMS only (which does not depend on
TDI), so the pins are released.

## Guards (board-specific)

Some pins are held at a fixed level in every vector unless they are under
test. A guard is released while one of its neighbours is under test, so that
a bridge to the guard shows up as a short instead of as a stuck neighbour.

| pin | net | held | why |
|---|---|---|---|
| P38 | SPI_CS_n | 1 | flash deselected |
| P70 | SPI_CCLK | 0 | no flash clock edges (only CS **or** CCLK ever moves) |
| P87 | SRAM_CE_n | 1 | SRAM never drives D[7:0] and never writes |
| P92 | SRAM_OE_n | 1 | |
| P98 | SRAM_WE_n | 1 | |
| P59 | BUF1_OE_n | 1 | U5 (RD/WR/IOM/DTR/DEN/INTA → PCjr) off |
| P21 | BUF2_OE_n | 1 | U6 (AD bus) off |
| P16 | BUF2_DIR | 0 | U6 never drives the FPGA-side AD pins |

Never driven, only observed:
* P43–P48: U4 outputs. U4 is wired with OE=GND and DIR=3V3, so it always
  drives these pins.
* P84: the oscillator.
* P60, P69: M1/M0. The BSDL says they can be captured but not updated.
* P72, P73, P144: CMPCS_B, SUSPEND and HSWAPEN, which are input-only.

## Reading the report

* **SHORT**: proven bridge. Inspect and rework the named pair.
* **SUSPECT**: something is wrong, but the cause is confounded (for example
  one of the two pins also fails the stuck test on its own) or depends on the
  JTAG integrity check.
* **LEAK**: resistive path. Clean off the flux, then re-test.
* **"no neighbour explains it"** on a stuck pin: the short is elsewhere on that
  net. Check the via and the SRAM/translator/socket end, or the FPGA pin is not
  soldered and something else is holding the net.
* **Adjacent pairs boundary scan cannot test**: the rail-to-rail neighbours
  (P3/P4 GND–3V3, P18/P19 3V3–1V2, …), PROGRAM_B (P37) and its neighbours, and
  (without `--bench`) U4-output pairs that never read differently. Check these with a meter
  (rail-to-rail ohms) or under magnification.

## Limitations

* **Pins next to VCCINT (+1V2):** P27, P29, P51, P88 and P127. If one of
  these is bridged to the 1.2 V rail, driving it high for the ~1 ms of a scan
  pushes current into VCCINT, which the LDO cannot sink. That is the same thing
  the normal design does all the time on such a board. It reads as a stuck or
  unstable pin.
* **1.2 V is between the logic thresholds**, so a bridge to +1V2 shows up as
  "stuck" or "unstable" with the +1V2 pin as the candidate. It is not a clean
  stuck-0.
* **PROGRAM_B (P37)** has no observable boundary cell in the Spartan-6 BSDL,
  so a P37–P38 bridge is invisible. Its symptom is that DONE never goes high.
* The board table (`board.py`) was transcribed from the upstream MCL86jr
  netlist, and every pin was checked against `constraints/icm_varsity.ucf`
  (`test_pinshort.py`). If the board is re-spun, update it.
* The OpenOCD backend has been run on boards with both the DLP-2232M and the
  FT232R cable, and is tested end to end in simulation: openocd 0.12 walks a
  real TAP state machine (`sim_tap.py`, served over `remote_bitbang`) in front
  of the simulated board, and finds injected shorts with every scan intact.
  The urjtag backend has only been checked against the binding's source. In
  both cases the chain check (IDCODE, BYPASS, BSR length) runs first, so a
  mis-wired cable or a wrong setup fails loudly instead of reporting a clean
  board.
