// Test-harness top wrapper for ICM Varsity.
// Models a 1 MB RAM mapped to the 8088 bus, drives clocks, exposes internal
// CPU registers as public signals so the C++ harness can inject initial state
// and read final state.

`timescale 1ns/1ps

module tb_top (
  input         core_clk,
  input         clk_8088,
  input         reset,
  // Trace controls
  input         halt_cpu,         // when high, force CPU into permanent reset (capture state)
  // Public state read-out (Verilator publics)
  output [15:0] dbg_ax,
  output [15:0] dbg_bx,
  output [15:0] dbg_cx,
  output [15:0] dbg_dx,
  output [15:0] dbg_sp,
  output [15:0] dbg_bp,
  output [15:0] dbg_si,
  output [15:0] dbg_di,
  output [15:0] dbg_flags,
  output [15:0] dbg_cs,
  output [15:0] dbg_ds,
  output [15:0] dbg_es,
  output [15:0] dbg_ss,
  output [15:0] dbg_pfq_addr_out,
  output [12:0] dbg_eu_pc,
  output        dbg_intr_in,
  output        dbg_biu_intr,
  output        dbg_biu_nmi_caught,
  output        dbg_intr_enable_delayed,
  output [7:0]  dbg_pfq_top_byte,
  output [7:0]  dbg_pfq_e0,
  output [7:0]  dbg_pfq_e1,
  output [7:0]  dbg_pfq_e2,
  output [7:0]  dbg_pfq_e3,
  output [19:0] dbg_latched_addr,
  output        dbg_ale,
  output [7:0]  dbg_ad_in,
  output [7:0]  dbg_ad_out,
  output [7:0]  dbg_biu_state,
  output [15:0] dbg_pfq_addr_in,
  output        dbg_pfq_write,
  output [7:0]  dbg_t_biu_ad_in,
  output [7:0]  dbg_latched_data_in,
  output [7:0]  dbg_ad_in_int,
  output        dbg_clk_falling_edge,
  output        dbg_clk_8088_in,
  output        dbg_sram_select,
  output        dbg_sram_oe_n,
  output [7:0]  dbg_sram_d_in,
  output [18:0] dbg_sram_a,
  // BIU internals (to diagnose word-write bus address mismatches)
  output [19:0] dbg_biu_addr_out_temp,
  output [2:0]  dbg_biu_s_bits,
  output        dbg_biu_byte_num,
  output        dbg_biu_word_cycle,
  output        dbg_biu_eu_req_caught,
  // Bus state (for cycle tracing)
  output        ALE_o,
  output        RD_n_o,
  output        WR_n_o,
  output        IOM_o,
  output        INTA_n_o,
  output [19:0] AD_addr,
  output [7:0]  AD_data
);

  // 1 MB RAM byte array; preloaded by C++ via DPI before reset.
  reg [7:0] ram [0:1048575];

  // Bus signals from ICM Varsity top
  wire        ALE, RD_n, WR_n, IOM, DTR, DEN, INTA_n, SSO_n;
  wire [11:0] addr_high; // A19..A8
  wire [7:0]  ad_in_to_dut;
  wire [7:0]  ad_out_from_dut;
  wire        ad_oe;

  // Reconstruct 20-bit address: A19..A8 from upper pins + AD7..AD0 latched at ALE
  reg [19:0] latched_addr;
  always @(posedge core_clk) begin
    if (ALE) begin
      latched_addr <= {dut.A19, dut.A18, dut.A17, dut.A16, dut.A15, dut.A14,
                       dut.A13, dut.A12, dut.A11, dut.A10, dut.A9, dut.A8,
                       ad_out_from_dut};
    end
  end

  // Bus model: drive AD bus with RAM contents during memory reads, and with
  // io_response (set via DPI by the harness) during I/O reads. Default
  // io_response = 8'hFF so legacy V2 tests that don't drive it see the
  // real-hardware "no device attached, bus floats high" behavior.
  reg [7:0] ad_in_reg;
  reg [7:0] io_response = 8'hFF;
  always @(*) begin
    if (RD_n == 1'b0 && IOM == 1'b0) begin
      ad_in_reg = ram[latched_addr];
    end else if (RD_n == 1'b0 && IOM == 1'b1) begin
      ad_in_reg = io_response;
    end else if (INTA_n == 1'b0) begin
      ad_in_reg = io_response;  // INTA cycle: harness supplies vector
    end else begin
      ad_in_reg = 8'hFF;
    end
  end
  assign ad_in_to_dut = ad_in_reg;

  // Capture writes to RAM
  reg WR_n_d;
  always @(posedge core_clk) begin
    WR_n_d <= WR_n;
    if (WR_n_d == 1'b1 && WR_n == 1'b0 && IOM == 1'b0) begin
      ram[latched_addr] <= ad_out_from_dut;
    end
  end

  // External "input" reset that we hold high via halt_cpu to freeze state
  wire effective_reset = reset | halt_cpu;

  // Stub SRAM bus (separate from main 8088 bus — ICM Varsity has internal SRAM).
  // The BIU redirects 8088 memory accesses with addr bits[19:16] in 0x2..0x9 to
  // SRAM. We mirror the same 1MB RAM array here so the test JSON's RAM blocks
  // (which can land anywhere in the address space) are visible to whichever
  // path the BIU takes.
  wire [18:0] sram_a;
  wire [7:0]  sram_d_in, sram_d_out;
  wire        sram_d_oe, sram_oe_n, sram_we_n, sram_ce_n;
  // The real FPGA's SRAM is only 512KB and the BIU drops bit[19] of the bus
  // address when forming SRAM_A — that creates aliasing for accesses in
  // 0x80000..0x9FFFF. The 8088 test suite assumes a flat 1MB space, so we
  // back the SRAM stub with the full latched 20-bit address from the bus. For
  // word reads, the second byte uses (latched_addr + 1) since the BIU
  // increments addr_out_temp without re-driving ALE for that path.
  //
  // Fast-SRAM (posted) accesses do NOT re-drive ALE, so latched_addr is stale
  // and neither match fires — recover bit[19] from the BIU's 20-bit physical
  // address register (SRAM_A = addr_out_temp[18:0]) instead of forcing it to 0,
  // which would alias 0x80000..0x9FFFF down onto 0x00000..0x1FFFF (e.g. high
  // conventional RAM onto PCjr video memory at 0x1C000).
  wire [19:0] sram_full_addr =
       (sram_a == latched_addr[18:0])      ? latched_addr :
       (sram_a == latched_addr[18:0] + 1) ? (latched_addr + 1) :
       { dut.BIU_CORE.addr_out_temp[19], sram_a };
  assign sram_d_in = ram[sram_full_addr];
  always @(posedge core_clk) begin
    if (sram_we_n == 1'b0 && sram_ce_n == 1'b0)
      ram[sram_full_addr] <= sram_d_out;
  end

  // INTR/NMI/TEST line state, drivable from C++ via DPI (set_intr_lines).
  // Defaults to all-zero so tests that don't touch them get the same
  // historical "interrupts disabled" behavior.
  reg intr_in   = 1'b0;
  reg nmi_in    = 1'b0;

  // Instantiate ICM Varsity
  icm_cpu_sim dut (
    .CORE_CLK   (core_clk),
    .CLK        (clk_8088),
    .RESET      (effective_reset),
    .READY      (1'b1),                  // always ready
    .INTR       (intr_in),
    .NMI        (nmi_in),

    .A19(), .A18(), .A17(), .A16(), .A15(), .A14(), .A13(), .A12(),
    .A11(), .A10(), .A9(),  .A8(),
    .AD7(ad_in_to_dut[7]), .AD6(ad_in_to_dut[6]), .AD5(ad_in_to_dut[5]),
    .AD4(ad_in_to_dut[4]), .AD3(ad_in_to_dut[3]), .AD2(ad_in_to_dut[2]),
    .AD1(ad_in_to_dut[1]), .AD0(ad_in_to_dut[0]),

    .ALE(ALE), .INTA_n(INTA_n), .RD_n(RD_n), .WR_n(WR_n),
    .IOM(IOM), .DTR(DTR), .DEN(DEN), .SSO_n(SSO_n),

    .SRAM_A(sram_a), .SRAM_D(sram_d_out), .SRAM_D_FROM_RAM(sram_d_in),
    .SRAM_CE_n(sram_ce_n), .SRAM_OE_n(sram_oe_n), .SRAM_WE_n(sram_we_n),

    .LED(),
    .BUF1_OE_n(), .BUF2_OE_n(), .BUF2_DIR()
  );

  // ad_out_from_dut: when ICM Varsity drives AD bus, capture; otherwise undefined.
  // The AD pins are inout — Verilator doesn't fully model bidirectional, so
  // we approximate by reading the dut's internal AD output via hierarchical
  // reference.
  assign ad_out_from_dut = dut.t_biu_ad_out_d[7:0];

  // Public debug signals from inside the design
  assign dbg_ax    = dut.EU_CORE.eu_register_ax;
  assign dbg_bx    = dut.EU_CORE.eu_register_bx;
  assign dbg_cx    = dut.EU_CORE.eu_register_cx;
  assign dbg_dx    = dut.EU_CORE.eu_register_dx;
  assign dbg_sp    = dut.EU_CORE.eu_register_sp;
  assign dbg_bp    = dut.EU_CORE.eu_register_bp;
  assign dbg_si    = dut.EU_CORE.eu_register_si;
  assign dbg_di    = dut.EU_CORE.eu_register_di;
  assign dbg_flags = dut.EU_CORE.eu_flags;
  assign dbg_cs    = dut.BIU_CORE.biu_register_cs;
  assign dbg_ds    = dut.BIU_CORE.biu_register_ds;
  assign dbg_es    = dut.BIU_CORE.biu_register_es;
  assign dbg_ss    = dut.BIU_CORE.biu_register_ss;
  assign dbg_pfq_addr_out = dut.BIU_CORE.pfq_addr_out;
  assign dbg_eu_pc = dut.EU_CORE.eu_rom_address;
  assign dbg_intr_in              = intr_in;
  assign dbg_biu_intr             = dut.BIU_CORE.BIU_INTR;
  assign dbg_biu_nmi_caught       = dut.BIU_CORE.BIU_NMI_CAUGHT;
  assign dbg_intr_enable_delayed  = dut.EU_CORE.intr_enable_delayed;
  assign dbg_pfq_top_byte = dut.BIU_CORE.pfq_top_byte_int;
  assign dbg_pfq_e0 = dut.BIU_CORE.pfq_entry0;
  assign dbg_pfq_e1 = dut.BIU_CORE.pfq_entry1;
  assign dbg_pfq_e2 = dut.BIU_CORE.pfq_entry2;
  assign dbg_pfq_e3 = dut.BIU_CORE.pfq_entry3;
  assign dbg_latched_addr = latched_addr;
  assign dbg_ale = ALE;
  assign dbg_ad_in = ad_in_to_dut;
  assign dbg_ad_out = ad_out_from_dut;
  assign dbg_biu_state = dut.BIU_CORE.biu_state;
  assign dbg_pfq_addr_in = dut.BIU_CORE.pfq_addr_in;
  assign dbg_pfq_write = dut.BIU_CORE.pfq_write;
  assign dbg_t_biu_ad_in = dut.t_biu_ad_in;
  assign dbg_latched_data_in = dut.BIU_CORE.latched_data_in;
  assign dbg_ad_in_int = dut.BIU_CORE.ad_in_int;
  assign dbg_clk_falling_edge = dut.BIU_CORE.clk_falling_edge;
  assign dbg_clk_8088_in = clk_8088;
  assign dbg_sram_select = dut.BIU_CORE.sram_select;
  assign dbg_sram_oe_n = sram_oe_n;
  assign dbg_sram_d_in = sram_d_in;
  assign dbg_sram_a = sram_a;

  assign ALE_o = ALE;
  assign RD_n_o = RD_n;
  assign WR_n_o = WR_n;
  assign IOM_o = IOM;
  assign INTA_n_o = INTA_n;
  assign AD_addr = latched_addr;
  assign AD_data = ad_out_from_dut;

  // BIU internals exposed for instrumentation. Lets the C harness compare
  // the BIU's intended address (addr_out_temp) against the actual latched
  // address visible on the bus.
  assign dbg_biu_addr_out_temp = dut.BIU_CORE.addr_out_temp;
  assign dbg_biu_s_bits        = dut.BIU_CORE.s_bits;
  assign dbg_biu_byte_num      = dut.BIU_CORE.byte_num;
  assign dbg_biu_word_cycle    = dut.BIU_CORE.word_cycle;
  assign dbg_biu_eu_req_caught = dut.BIU_CORE.eu_biu_req_caught;

  // DPI to load RAM from C++
  export "DPI-C" function ram_write;
  export "DPI-C" function ram_read;
  export "DPI-C" function set_io_response;
  export "DPI-C" function set_intr_lines;

  function void ram_write(input int unsigned addr, input byte unsigned data);
    ram[addr[19:0]] = data;
  endfunction

  function byte unsigned ram_read(input int unsigned addr);
    return ram[addr[19:0]];
  endfunction

  // A driver uses this to supply the data byte of each I/O read. Must be
  // called between RD_n falling-edge detection and the
  // BIU's data sample (state 0x08 / clk_falling_edge).
  function void set_io_response(input byte unsigned data);
    io_response = data;
  endfunction

  // Drive the INTR/NMI input lines. Bit 0 = INTR, bit 1 = NMI.
  function void set_intr_lines(input byte unsigned flags);
    intr_in = flags[0];
    nmi_in  = flags[1];
  endfunction

endmodule
