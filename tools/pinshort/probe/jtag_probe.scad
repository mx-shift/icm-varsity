// jtag_probe.scad -- solderless JTAG probe for the unpopulated J1 header
// (ICM Varsity).
//
// Holds six male dupont jumper pins (J1 pins 1..6: 3V3 TDI TCK TMS TDO GND) on
// the J1 hole pattern, offset alternately +/-stagger across the row. Pressed
// into the plated holes, each pin is pushed against the opposite side of its
// hole from its neighbours, the way a "locking" header footprint grips -- so
// the probe stays put and every pin makes contact without solder.
//
// Pin 1 (+3V3) has a pocket too: a DLP-2232M takes its VCCIO from it. With
// the FT232R cable, leave that jumper unconnected -- the cable's VCC is 5 V
// and must NOT go to the board (see README). use_pin1 = false makes it solid.
//
// Coordinates: z = 0 is the PCB top surface, J1 pin 1 at x = y = 0, the
// header row runs along +y (pin 6 at y = 12.7), stagger is along x.
//
// Render:  openscad -o jtag_probe.stl jtag_probe.scad
// Tune:    openscad -D stagger=0.3 -D pin_exposed=5.8 -o ... jtag_probe.scad
//
// Copyright (c) 2026 Interim Computer Museum
// SPDX-License-Identifier: MIT

/* [Board -- from MCL86jr.kicad_pcb, J1 = PinHeader_1x06_P2.54mm] */
pitch    = 2.54;
drill    = 1.0;     // J1 hole drill (plated: finished a little under)
pcb_t    = 1.6;
pad      = 1.7;     // J1 pad size; the skirt stays clear of the pads

/* [Dupont male jumper -- measure yours with calipers] */
housing_w   = 2.54; // plastic housing, square
pin_w       = 0.64; // square pin
pin_exposed = 6.0;  // housing bottom face to pin tip

/* [Fit] */
// Grip budget: a 0.64 pin in a plated 1.0 drill (~0.95 finished) has about
// 0.16 of play each way, plus whatever slop the housing has in its pocket.
// The stagger has to exceed both for the pin to press on the hole wall.
stagger      = 0.25; // each pin's offset from its hole centre (alternating sign)
protrude     = 0.5;  // pin tip below the PCB bottom
housing_clr  = 0.20; // housing-to-cell clearance (total): a light slip fit
pocket_depth = 7.0;  // how much of the housing the probe holds
wall         = 1.6;
shelf_t      = 1.2;  // the ledge the housings sit on
lead_in      = 0.5;  // chamfer at the pocket mouth
use_pin1     = true; // false: pin 1 (+3V3) solid, five pockets

/* [Labels] */
labels    = ["3V3", "TDI", "TCK", "TMS", "TDO", "GND"];
label_h   = 1.7;
engrave   = 0.4;

$fn = 32;
eps = 0.01;

first  = use_pin1 ? 1 : 2;
pins   = [first : 6];
cell_w = housing_w + housing_clr;            // across the row (x)
cell_l = pitch;                              // along the row (y); housings stack
shelf_z = pin_exposed - pcb_t - protrude;    // housing bottom height above the PCB
top_z   = shelf_z + pocket_depth;

function y_of(p)   = (p - 1) * pitch;
function off_of(p) = (p % 2 == 0 ? 1 : -1) * stagger;   // pin 2 +, 3 -, 4 +, ...

body_x = cell_w / 2 + stagger + wall;        // half width
body_y0 = y_of(1) - pitch / 2 - wall;
body_y1 = y_of(6) + pitch / 2 + wall;

assert(shelf_z > shelf_t + 0.5, "pin_exposed too short for this PCB/protrude");

module body() {
    translate([-body_x, body_y0, 0])
        cube([2 * body_x, body_y1 - body_y0, top_z]);
}

// One cell per pin: the housing pocket, offset by that pin's stagger.
// Adjacent cells abut along y with no wall between (housings are on a 2.54
// grid); the stagger leaves a small step that fixes each housing in x.
module pockets() {
    for (p = pins) {
        x = off_of(p);
        y0 = y_of(p) - cell_l / 2 - (p == first ? housing_clr / 2 : 0);
        y1 = y_of(p) + cell_l / 2 + (p == 6 ? housing_clr / 2 : 0);
        translate([x - cell_w / 2, y0, shelf_z])
            cube([cell_w, y1 - y0, pocket_depth + eps]);
        // lead-in chamfer at the mouth
        translate([x, (y0 + y1) / 2, top_z - lead_in + eps])
            linear_extrude(lead_in, scale = [(cell_w + 2 * lead_in) / cell_w,
                                             (y1 - y0 + 2 * lead_in) / (y1 - y0)])
                square([cell_w, y1 - y0], center = true);
    }
}

// Under the shelf: open space so the pins can flex into the staggered
// positions, ringed by a skirt that rests on the PCB clear of the pads.
module under_shelf() {
    cav_x = max(pad / 2 + 0.3, stagger + pin_w / 2 + 0.6);
    // (over pin 1's pad too, even with no pin there, so nothing rests on it)
    translate([-cav_x, y_of(1) - pad / 2 - 0.3, -eps])
        cube([2 * cav_x, y_of(6) - y_of(1) + pad + 0.6, shelf_z - shelf_t + eps]);
    // holes through the shelf, one per pin, roomy (the pins are located by
    // the housings above and the PCB holes below, not by the shelf)
    for (p = pins)
        translate([off_of(p), y_of(p), shelf_z - shelf_t - eps])
            linear_extrude(shelf_t + 2 * eps)
                square(pin_w + 0.5, center = true);
}

module markings() {
    // pin-1 end: notch in the top edge + "1" on the top face
    translate([0, body_y0 - eps, top_z + eps])
        rotate([-90, 0, 0])
            linear_extrude(0.6)     // shallow: pin 1's pocket mouth is just behind it
                polygon([[-1.2, 0], [1.2, 0], [0, 1.2]]);
    if (!use_pin1)
        translate([0, y_of(1), top_z - engrave])
            linear_extrude(engrave + eps)
                text("1", size = 1.8, halign = "center", valign = "center",
                     font = "Liberation Sans:style=Bold");
    // signal names on the +x face, one per pin, reading bottom to top
    for (p = pins)
        translate([body_x - engrave, y_of(p), shelf_z / 2 + top_z / 2])
            rotate([90, 0, 90])
                linear_extrude(engrave + eps)
                    rotate(90)
                        text(labels[p - 1], size = label_h, halign = "center", valign = "center",
                             font = "Liberation Sans:style=Bold");
}

difference() {
    body();
    pockets();
    under_shelf();
    markings();
}
