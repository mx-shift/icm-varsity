#######################################################################
# ICM Varsity  --  ISE 14.7 project-create + bitstream build (xtclsh)
#
# Run from inside the build working directory (scripts/build.sh does this):
#     cd build && xtclsh ../scripts/build.tcl
#
# Recreates the ISE project from the committed sources, regenerates the
# CORE Generator IP from the .xco files, and runs the full flow through
# Generate Programming File. Nothing here is committed -- the .xise and
# all flow outputs are produced fresh each run.
#######################################################################

set proj "icm_varsity"

# Fresh project (build.sh has already cleaned the working dir).
project new "${proj}.xise"

# ---- Target device: xc6slx9-3-tqg144 (Spartan-6) ----
project set family  "Spartan6"
project set device  "xc6slx9"
project set package  "tqg144"
project set speed    "-3"

project set "Preferred Language" "Verilog"
project set top_level_module_type "HDL"

# ---- Sources (paths relative to the build/ working dir) ----
xfile add "../rtl/icm_varsity.v"
xfile add "../rtl/eu.v"
xfile add "../rtl/biu_min.v"
xfile add "../constraints/icm_varsity.ucf"

# CORE Generator IP. Added as project sources so ISE regenerates the
# netlists in-flow; the EU4Kx32 ROM init .coe was assembled next to the
# .xco by build.sh (relative coe_file= in the .xco).
xfile add "ipcore/EU4Kx32.xco"
xfile add "ipcore/spartan6_pll.xco"

project set top "$proj"

# ---- Non-default properties carried from the original project ----
# Bitgen
project set "Other Bitgen Command Line Options" "-g INIT_9K:Yes" -process "Generate Programming File"
project set "Configuration Rate" "10"        -process "Generate Programming File"
project set "Enable Internal Done Pipe" "true" -process "Generate Programming File"
project set "Create Binary Configuration File" "false" -process "Generate Programming File"
# Map
project set "Pack I/O Registers/Latches into IOBs" "For Inputs and Outputs" -process "Map"
project set "Register Duplication" "On" -process "Map"
# Placer cost table 10 (not the original 2): a cost-table sweep showed table 2
# misses the 110 MHz CLKFX constraint by ~0.45 ns (34 setup errors) purely from
# a poor placement seed on the route-dominated microcode-ROM -> ALU -> EU-reg
# path, while table 10 meets it with ~+0.32 ns margin (achieved 8.770 ns, ~114
# MHz). No RTL change. If a netlist change reopens timing, re-sweep.
project set "Starting Placer Cost Table (1-100)" "10" -process "Map"
# Synthesis
project set "Optimization Goal" "Speed" -process "Synthesize - XST"

# ---- Run the full flow ----
puts "==> Generating programming file for $proj ..."
if {[catch {process run "Generate Programming File" -force rerun_all} result]} {
    puts "ERROR: process run failed: $result"
    project close
    exit 1
}

# Report per-process status.
foreach p {"Synthesize - XST" "Translate" "Map" "Place & Route" "Generate Programming File"} {
    puts [format "%-32s %s" $p [process get $p status]]
}

project close
