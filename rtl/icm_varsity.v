//
//
//   Description:
//   ============
//
//  Top level of the ICM Varsity.
//
//------------------------------------------------------------------------
//
// Modification History:
// =====================
//
// Revision 1.0 10/8/15
// Initial revision
//
//
//------------------------------------------------------------------------
//
// Copyright (c) 2020 Ted Fried
// Copyright (c) 2026 Interim Computer Museum (modifications)
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.
//
//------------------------------------------------------------------------

module icm_varsity
  (
    input               CORE_CLK,

    input               CLK,
    input               RESET,

    input               READY,
    input               INTR,
    input               NMI,


    output              A19,
    output              A18,
    output              A17,
    output              A16,
    output              A15,
    output              A14,
    output              A13,
    output              A12,
    output              A11,
    output              A10,
    output              A9,
    output              A8,
    inout               AD7,
    inout               AD6,
    inout               AD5,
    inout               AD4,
    inout               AD3,
    inout               AD2,
    inout               AD1,
    inout               AD0,

    output              ALE,
    output              INTA_n,
    output              RD_n,
    output              WR_n,
    output              IOM,
    output              DTR,
    output              DEN,
    output              SSO_n,

    output [18:0]       SRAM_A,
    inout  [7:0]        SRAM_D,
    output              SRAM_CE_n,
    output              SRAM_OE_n,
    output              SRAM_WE_n,

    output [7:0]        LED,

    output              BUF1_OE_n,
    output              BUF2_OE_n,
    output              BUF2_DIR,

    // SPI configuration-flash pins (dual-purpose config pins, post-config user
    // I/O) for DOWNLOAD MICROCODE. Bit-banged by spi_flash.v: see docs/multiboot.md.
    //   FLASH_CLK -> CCLK (P70)   FLASH_CS_N -> CSO_B (P38)
    //   FLASH_MOSI-> MOSI (P64)   FLASH_MISO <- DIN   (P65)
    output              FLASH_CLK,
    output              FLASH_CS_N,
    output              FLASH_MOSI,
    input               FLASH_MISO

  );

//------------------------------------------------------------------------


// Internal Signals

reg  t_reset_d1='h0;
reg  t_reset_d2='h0;
reg  t_reset_d3='h0;
reg  t_reset_d4='h0;
reg  t_eu_flag_i_d;
reg  t_biu_ad_oe_d1;
reg  t_biu_ad_oe_d2;
reg  t_biu_lock_n_d;
reg  prescaler_d;
reg  led_go_left;
// Explicit power-up value: without one, XST treats this set-only flag as a
// constant 1 and trims the power-on reset away (the core then started while
// the configuration logic was still clocking CCLK, and the slot probe's first
// flash command picked up its extra edges).
reg  fpga_config_done = 1'b0;
wire core_clk_int;
wire t_eu_prefix_lock;
wire t_eu_flag_i;
wire t_biu_lock_n;
wire t_pfq_empty;
wire t_biu_done;
wire t_biu_clk_counter_zero;
wire t_biu_ad_oe;
wire t_biu_nmi_caught;
wire t_biu_nmi_debounce;
wire t_sram_d_oe;
wire t_biu_intr;
reg  [26:0] prescaler = 27'd0;
reg  [7:0]  led_int;
reg  [19:0] trigger_address;
reg  [19:0] t_biu_ad_out_d;
wire [19:0] t_biu_ad_out;
wire [7:0]  t_biu_ad_in;
wire [2:0]  t_s2_s0_out;
wire [15:0] t_eu_biu_command;
wire [15:0] t_eu_biu_dataout;
wire [15:0] t_eu_register_r3;
wire [7:0]  t_pfq_top_byte;
wire [15:0] t_pfq_addr_out;
wire [15:0] t_biu_register_es;
wire [15:0] t_biu_register_ss;
wire [15:0] t_biu_register_cs;
wire [15:0] t_biu_register_ds;
wire [15:0] t_biu_register_rm;
wire [15:0] t_biu_register_reg;
wire [15:0] t_biu_return_data;
wire [7:0]  t_biu_feature_reg;
wire        t_eu_feature_reg_wr;      // WRMSR: EU -> BIU feature-register write strobe
wire [7:0]  t_eu_feature_reg_data;    // WRMSR: EU -> BIU feature byte
wire        t_eu_boot_reboot;         // WRMSR idx 1: EU warm-reboot strobe (core domain)
wire        t_eu_boot_slot;           // reboot target: 0=recovery, 1=update
reg         t_reboot_req  = 1'b0;     // sticky reboot request (held until reconfig)
reg         t_reboot_slot = 1'b0;
wire        t_eu_flash_cs_wr;         // WRMSR idx 2: EU -> SPI master, drive CS#
wire        t_eu_flash_cs;            // flash CS# value (= AX[0])
wire        t_eu_flash_xfer_wr;       // WRMSR idx 3: EU -> SPI master, shift one byte
wire [7:0]  t_eu_flash_tx;            // SPI byte to shift out (= AX[7:0])
wire [7:0]  t_flash_rx;               // SPI master -> EU, last byte shifted in
wire        t_flash_busy;             // SPI master -> EU, engine busy
wire        t_probe_done, t_probe_ok; // slot_probe: finished / update slot has a sync word
wire        t_probe_cs_wr, t_probe_cs, t_probe_xfer_wr;
wire [7:0]  t_probe_tx;
wire [415:0] t_probe_seen;            // slot_probe: bytes read per attempt (diagnostics)
wire [48:0]  t_probe_diag;            // slot_probe: flash status / ID after a failed attempt 1
wire [1:0]   t_probe_tries;
wire [79:0]  t_boot_dbg;              // icap_reboot diagnostics
wire [7:0] t_sram_d_out;



  spartan6_pll SPARTAN6PLL
  (
    .CLK_IN1    (CORE_CLK),
    .CLK_OUT1   (core_clk_int)
  );



//------------------------------------------------------------------------
//
// CPU Bus Combinationals
//
//------------------------------------------------------------------------

assign A19      = t_biu_ad_out_d[19];
assign A18      = t_biu_ad_out_d[18];
assign A17      = t_biu_ad_out_d[17];
assign A16      = t_biu_ad_out_d[16];
assign A15      = t_biu_ad_out_d[15];
assign A14      = t_biu_ad_out_d[14];
assign A13      = t_biu_ad_out_d[13];
assign A12      = t_biu_ad_out_d[12];
assign A11      = t_biu_ad_out_d[11];
assign A10      = t_biu_ad_out_d[10];
assign A9       = t_biu_ad_out_d[9];
assign A8       = t_biu_ad_out_d[8];

assign AD7      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[7] : 'hZ;
assign AD6      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[6] : 'hZ;
assign AD5      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[5] : 'hZ;
assign AD4      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[4] : 'hZ;
assign AD3      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[3] : 'hZ;
assign AD2      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[2] : 'hZ;
assign AD1      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[1] : 'hZ;
assign AD0      = (t_biu_ad_oe_d2==1'b1) ?  t_biu_ad_out_d[0] : 'hZ;

assign t_biu_ad_in[7:0] = { AD7, AD6, AD5, AD4, AD3, AD2, AD1, AD0 };


assign BUF1_OE_n =  1'b0; // Always enabled (no HLD/HLDA support)
assign BUF2_OE_n =  1'b0; // ~ t_biu_ad_oe_d2;
assign BUF2_DIR =   ~ t_biu_ad_oe_d2;

assign SRAM_CE_n = 1'b0;
assign SRAM_D = (t_sram_d_oe==1'b1) ? t_sram_d_out : 8'hZ;

assign LED[7] = ~led_int[7];
assign LED[6] = ~led_int[6];
assign LED[5] = ~led_int[5];
assign LED[4] = ~led_int[4];
assign LED[3] = ~led_int[3];
assign LED[2] = ~led_int[2];
assign LED[1] = ~led_int[1];
assign LED[0] = ~led_int[0];


//------------------------------------------------------------------------

always @(posedge core_clk_int)
begin : REGISTER_IOS

    t_biu_ad_oe_d1 <= t_biu_ad_oe;
    t_biu_ad_oe_d2 <= t_biu_ad_oe_d1;

    t_biu_ad_out_d <= t_biu_ad_out;

    t_eu_flag_i_d <= t_eu_flag_i;

    t_biu_lock_n_d <= t_biu_lock_n;

    t_reset_d1 <= RESET;
    t_reset_d2 <= t_reset_d1;
    t_reset_d3 <= t_reset_d2;

    // Use either the PCjr board reset or an internal timer for a reset
    if ( (t_reset_d3==1'b1 && t_reset_d2==1'b1) || (fpga_config_done==1'b0) )
      begin
        t_reset_d4 <= 1'b1;
`ifdef UPDATE_IMAGE
        led_int <= 8'b10000001;
`else
        led_int <= 8'b10000000;
`endif
      end
    else
      begin
        t_reset_d4 <= t_reset_d3;
      end


    prescaler <= prescaler + 1'b1;
    prescaler_d <= prescaler[21];

    if (prescaler[26]==1'b1) fpga_config_done <= 1'b1;


    // Blink the sweeping LEDs -- the pattern tells the images apart at a glance:
    //   recovery: one light sweeping end to end
    //   update:   two mirrored lights, ends to middle and back
    if (prescaler_d==1'b0 && prescaler[21]==1'b1)
      begin
`ifdef UPDATE_IMAGE
        // led_go_left here: 0 = moving to the middle, 1 = moving to the ends
        if (led_go_left==1'b0)
          led_int[7:0] <= { led_int[4], led_int[7:5], led_int[2:0], led_int[3] };   // to the middle
        else
          led_int[7:0] <= { led_int[6:4], led_int[7], led_int[0], led_int[3:1] };   // to the ends

        if (led_int[5]==1'b1)  led_go_left <= 1'b1;   // next step reaches the middle: turn
        if (led_int[6]==1'b1)  led_go_left <= 1'b0;   // next step reaches the ends: turn
`else
        if (led_go_left==1'b0)
          led_int[7:0] <= {led_int[0] , led_int[7:1] };
        else
          led_int[7:0] <= {led_int[6:0] , led_int[7] };

        if (led_int[6]==1'b1)  led_go_left <= 1'b0;
        if (led_int[1]==1'b1)  led_go_left <= 1'b1;
`endif
      end


end


//------------------------------------------------------------------------
// BIU Core
//------------------------------------------------------------------------

biu_min                     BIU_CORE
  (
    .CORE_CLK_INT           (core_clk_int),
    .RESET_INT              (t_reset_d4),
    .CLK                    (CLK),
    .READY_IN               (READY),
    .NMI                    (NMI),
    .INTR                   (INTR),
    .INTA_n                 (INTA_n),
    .ALE                    (ALE),
    .RD_n                   (RD_n),
    .WR_n                   (WR_n),
    .SSO_n                  (SSO_n),
    .IOM                    (IOM),
    .DTR                    (DTR),
    .DEN                    (DEN),
    .AD_OE                  (t_biu_ad_oe),
    .AD_OUT                 (t_biu_ad_out),
    .AD_IN                  (t_biu_ad_in),
    .EU_BIU_COMMAND         (t_eu_biu_command),
    .EU_BIU_DATAOUT         (t_eu_biu_dataout),
    .EU_FEATURE_WR          (t_eu_feature_reg_wr),
    .EU_FEATURE_DATA        (t_eu_feature_reg_data),
    .EU_REGISTER_R3         (t_eu_register_r3),
    .EU_PREFIX_LOCK         (t_eu_prefix_lock),
    .BIU_DONE               (t_biu_done),
    .BIU_CLK_COUNTER_ZERO   (t_biu_clk_counter_zero),
    .BIU_SEGMENT            ( ),
    .BIU_NMI_CAUGHT         (t_biu_nmi_caught),
    .BIU_NMI_DEBOUNCE       (t_biu_nmi_debounce),
    .BIU_INTR               (t_biu_intr),
    .PFQ_TOP_BYTE           (t_pfq_top_byte),
    .PFQ_EMPTY              (t_pfq_empty),
    .PFQ_ADDR_OUT           (t_pfq_addr_out),
    .BIU_REGISTER_ES        (t_biu_register_es),
    .BIU_REGISTER_SS        (t_biu_register_ss),
    .BIU_REGISTER_CS        (t_biu_register_cs),
    .BIU_REGISTER_DS        (t_biu_register_ds),
    .BIU_REGISTER_RM        (t_biu_register_rm),
    .BIU_REGISTER_REG       (t_biu_register_reg),
    .BIU_RETURN_DATA        (t_biu_return_data),
    .BIU_FEATURE            (t_biu_feature_reg),
    .SRAM_A                 (SRAM_A),
    .SRAM_D_OE              (t_sram_d_oe),
    .SRAM_D_OUT             (t_sram_d_out),
    .SRAM_D_IN              (SRAM_D),
    .SRAM_OE_n              (SRAM_OE_n),
    .SRAM_WE_n              (SRAM_WE_n)

  );


//------------------------------------------------------------------------
// EU Core
//------------------------------------------------------------------------

eu_core               EU_CORE
  (
    .CORE_CLK_INT           (core_clk_int),
    .RESET_INT              (t_reset_d4),
    .TEST_N_INT             (1'b1),
    .EU_BIU_COMMAND         (t_eu_biu_command),
    .EU_BIU_DATAOUT         (t_eu_biu_dataout),
    .EU_FEATURE_WR          (t_eu_feature_reg_wr),
    .EU_FEATURE_DATA        (t_eu_feature_reg_data),
    .EU_BOOT_REBOOT         (t_eu_boot_reboot),
    .EU_BOOT_SLOT           (t_eu_boot_slot),
    .EU_FLASH_CS_WR         (t_eu_flash_cs_wr),
    .EU_FLASH_CS            (t_eu_flash_cs),
    .EU_FLASH_XFER_WR       (t_eu_flash_xfer_wr),
    .EU_FLASH_TX            (t_eu_flash_tx),
    .FLASH_RX               (t_flash_rx),
    .FLASH_BUSY             (t_flash_busy),
    .EU_REGISTER_R3         (t_eu_register_r3),
    .EU_PREFIX_LOCK         (t_eu_prefix_lock),
    .EU_FLAG_I              (t_eu_flag_i),
    .BIU_DONE               (t_biu_done),
    .BIU_CLK_COUNTER_ZERO   (t_biu_clk_counter_zero),
    .BIU_NMI_CAUGHT         (t_biu_nmi_caught),
    .BIU_NMI_DEBOUNCE       (t_biu_nmi_debounce),
    .BIU_INTR               (t_biu_intr),
    .PFQ_TOP_BYTE           (t_pfq_top_byte),
    .PFQ_EMPTY              (t_pfq_empty),
    .PFQ_ADDR_OUT           (t_pfq_addr_out),
    .BIU_REGISTER_ES        (t_biu_register_es),
    .BIU_REGISTER_SS        (t_biu_register_ss),
    .BIU_REGISTER_CS        (t_biu_register_cs),
    .BIU_REGISTER_DS        (t_biu_register_ds),
    .BIU_REGISTER_RM        (t_biu_register_rm),
    .BIU_REGISTER_REG       (t_biu_register_reg),
    .BIU_RETURN_DATA        (t_biu_return_data),
    .BIU_FEATURE            (t_biu_feature_reg)
  );

//------------------------------------------------------------------------
// MultiBoot warm-reboot via ICAP  (boot-control MSR: WRMSR index 1)
//------------------------------------------------------------------------
// Latch the EU's one-cycle reboot strobe into a sticky request, held until
// the device reconfigures (or reset). icap_reboot then clocks the IPROG
// sequence into ICAP_SPARTAN6 on CLK (the 8088 bus clock, < 20 MHz).
//   slot 0 -> recovery image @ 0x000000   slot 1 -> update image @ 0x400000
always @(posedge core_clk_int)
  begin
    if (t_reset_d4==1'b1)
      begin
        t_reboot_req  <= 1'b0;
        t_reboot_slot <= 1'b0;
      end
    else if (t_eu_boot_reboot==1'b1)
      begin
        t_reboot_req  <= 1'b1;
        t_reboot_slot <= t_eu_boot_slot;
      end
  end

// Slot identity: the recovery build is the default; the update build is
// produced with `-define UPDATE_IMAGE` (XST), which flips this to 0 so the
// boot manager only auto-jumps in the recovery image.
`ifdef UPDATE_IMAGE
  localparam IMG_IS_RECOVERY = 0;
`else
  localparam IMG_IS_RECOVERY = 1;
`endif

icap_reboot
  #( .IS_RECOVERY   (IMG_IS_RECOVERY),
     .RECOVERY_ADDR (24'h000000),
     .UPDATE_ADDR   (24'h400000),
     .SPI_OPCODE    (8'h03) )   // plain READ, as in Xilinx's MultiBoot examples (XTP038)
  ICAP_REBOOT
  (
    .clk_in        (core_clk_int),
    .reset         (t_reset_d4),
    .reboot_req    (t_reboot_req),
    .slot          (t_reboot_slot),
    .slot_ok       (t_probe_ok),
    .slot_ok_valid (t_probe_done),
    .busy          (),
    .dbg           (t_boot_dbg)
  );

//------------------------------------------------------------------------
// Update-slot probe: right after reset, borrow the SPI engine to check the
// update slot for a sync word before the boot manager will jump to it.
//------------------------------------------------------------------------
slot_probe
  #( .ADDR (24'h400000), .NBYTE (8'd64) )
  SLOT_PROBE
  (
    .clk        (core_clk_int),
    .reset      (t_reset_d4),
    .cs_set_wr  (t_probe_cs_wr),
    .cs_val     (t_probe_cs),
    .xfer_wr    (t_probe_xfer_wr),
    .tx_data    (t_probe_tx),
    .rx_data    (t_flash_rx),
    .busy       (t_flash_busy),
    .miso       (FLASH_MISO),
    .done       (t_probe_done),
    .ok         (t_probe_ok),
    .seen       (t_probe_seen),
    .diag       (t_probe_diag),
    .tries      (t_probe_tries)
  );

// Boot diagnostics over JTAG USER1 (bench: tools/bootjtag, status)
//   [79:0] icap_reboot dbg   [495:80] probe bytes (slot_probe.v `seen`)
//   [544:496] probe diag   [545] probe done  [546] probe ok  [548:547] attempts
jtag_dbg
  #( .W (560) )
  JTAG_DBG
  (
    .data ({ 11'h0, t_probe_tries, t_probe_ok, t_probe_done, t_probe_diag, t_probe_seen, t_boot_dbg })
  );
// the probe owns the SPI engine until it is done, then the EU (MSRs 2/3) does
wire       t_spi_cs_wr   = t_probe_done ? t_eu_flash_cs_wr   : t_probe_cs_wr;
wire       t_spi_cs      = t_probe_done ? t_eu_flash_cs      : t_probe_cs;
wire       t_spi_xfer_wr = t_probe_done ? t_eu_flash_xfer_wr : t_probe_xfer_wr;
wire [7:0] t_spi_tx      = t_probe_done ? t_eu_flash_tx      : t_probe_tx;


//------------------------------------------------------------------------
// DOWNLOAD MICROCODE -- in-fabric SPI master for the config flash
//------------------------------------------------------------------------
// Software drives this via WRMSR/RDMSR indices 2 (CS#) and 3 (byte shift /
// status) to erase/program/read the SPI configuration flash at run time. The
// flash sits on the dual-purpose config pins (now user I/O). See spi_flash.v.
spi_flash
  SPI_FLASH
  (
    .clk        (core_clk_int),
    .reset      (t_reset_d4),
    .cs_set_wr  (t_spi_cs_wr),
    .cs_val     (t_spi_cs),
    .xfer_wr    (t_spi_xfer_wr),
    .tx_data    (t_spi_tx),
    .rx_data    (t_flash_rx),
    .busy       (t_flash_busy),
    .spi_sck    (FLASH_CLK),
    .spi_cs_n   (FLASH_CS_N),
    .spi_mosi   (FLASH_MOSI),
    .spi_miso   (FLASH_MISO)
  );




endmodule


//------------------------------------------------------------------------
