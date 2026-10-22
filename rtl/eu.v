//
//
//   Description:
//   ============
//
//  Execution Unit of the i8088 processor - Microsequencer
//
//------------------------------------------------------------------------
//
// Modification History:
// =====================
//
// Revision 1.0 10/8/15
// Initial revision
//
// Revision 2.0 11/6/22
// Changed overflow flag calculation into rtl instead of microcode
//
// Revision 3.0 9/29/2025
// For DIV overflow AX and DX are restored to initial values
//
// Revision 4.0 (Interim Computer Museum) 5/11/2026
// IRET interrupt-recognition fix. Bypass intr_enable_delayed's
// new_instruction-edge gating when the microcode is at IRET's "OR r0
// into FLAGS" step (eu_rom_address == 0x0533), syncing it from ALU
// output bit 9 (the popped IF) in the same cycle. Real 8086 does not
// delay interrupt recognition after IRET. Pairs with microcode Rev 7.0.
// Submitted upstream as MicroCoreLabs/Projects PR #55 (unmerged).
//
//------------------------------------------------------------------------
//
// Copyright (c) 2020 Ted Fried, MicroCore Labs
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


// Build-stamped CPUID version leaves + max-leaf, generated at build time by
// scripts/gen_cpuid_data.py from `git describe` (git-ignored; the build scripts
// regenerate it before synthesis / verilation).
`include "eu_cpuid_data.vh"


module eu_core
  (
    input               CORE_CLK_INT,           // Core Clock
    input               RESET_INT,              // Pipelined 8088 RESET pin
    input               TEST_N_INT,             // Pipelined 8088 TEST_n pin


    output [15:0]       EU_BIU_COMMAND,         // EU to BIU Signals
    output [15:0]       EU_BIU_DATAOUT,
    output [15:0]       EU_REGISTER_R3,
    output              EU_PREFIX_LOCK,
    output              EU_FLAG_I,
    output              EU_FEATURE_WR,          // WRMSR: strobe to load feature_reg
    output [7:0]        EU_FEATURE_DATA,        // WRMSR: feature byte (= AX[7:0])
    output              EU_BOOT_REBOOT,         // WRMSR index 1: warm-reboot strobe
    output              EU_BOOT_SLOT,           // reboot target: 0=recovery, 1=update (= AX[0])
    output              EU_FLASH_CS_WR,         // WRMSR index 2: strobe to drive flash CS#
    output              EU_FLASH_CS,            // flash CS# value (= AX[0]); 0 = assert
    output              EU_FLASH_XFER_WR,       // WRMSR index 3: strobe to shift one SPI byte
    output [7:0]        EU_FLASH_TX,            // SPI byte to shift out (= AX[7:0])


    input               BIU_DONE,               // BIU to EU Signals
    input               BIU_CLK_COUNTER_ZERO,
    input               BIU_NMI_CAUGHT,
    output              BIU_NMI_DEBOUNCE,
    input               BIU_INTR,


    input [7:0]         PFQ_TOP_BYTE,
    input               PFQ_EMPTY,
    input[15:0]         PFQ_ADDR_OUT,


    input [15:0]        BIU_REGISTER_ES,
    input [15:0]        BIU_REGISTER_SS,
    input [15:0]        BIU_REGISTER_CS,
    input [15:0]        BIU_REGISTER_DS,
    input [15:0]        BIU_REGISTER_RM,
    input [15:0]        BIU_REGISTER_REG,
    input [15:0]        BIU_RETURN_DATA,

    input [7:0]         BIU_FEATURE,            // Feature bits (bit2 = "0F is extension prefix")

    input [7:0]         FLASH_RX,               // RDMSR index 3: last SPI byte shifted in
    input               FLASH_BUSY              // RDMSR index 3: SPI engine busy

  );

//------------------------------------------------------------------------


// Internal Signals

reg  eu_add_carry;
reg  eu_add_carry8;
reg  eu_add_aux_carry;
reg  eu_add_overflow16;
reg  eu_add_overflow8;
reg  eu_stall_pipeline;
reg  eu_flag_t_d;
reg  biu_done_d1;
reg  biu_done_d2;
reg  eu_tr_latched;
reg  biu_done_caught;
reg  eu_biu_req_d1;
reg  intr_enable_delayed;
reg  eu_overflow_override;
reg  eu_add_overflow8_fixed;
reg  eu_add_overflow16_fixed;
reg  idiv_opcode;
wire eu_prefix_rep;
wire eu_prefix_repnz;
wire eu_tf_debounce;
wire eu_prefix_lock;
wire eu_biu_req;
wire eu_parity;
wire eu_flag_o;
wire eu_flag_d;
wire eu_flag_i;
wire eu_flag_t;
wire eu_flag_s;
wire eu_flag_z;
wire eu_flag_a;
wire eu_flag_p;
wire eu_flag_c;
wire eu_opcode_jump_call;
wire eu_op_ext;                    // Microcode word bit 31 = extended micro-op
wire eu_op_ext_act;                // ...and the pipeline is not stalled (delay-slot guard)
wire intr_asserted;
wire eu_jump_boolean;
reg  [12:0] eu_rom_address;
reg  [51:0] eu_calling_address;
reg  [15:0] eu_register_ax;
reg  [15:0] initial_ax;
reg  [15:0] eu_register_bx;
reg  [15:0] eu_register_cx;
reg  [15:0] eu_register_dx;
reg  [15:0] initial_dx;
reg  [15:0] eu_register_sp;
reg  [15:0] eu_register_bp;
reg  [15:0] eu_register_si;
reg  [15:0] eu_register_di;
reg  [15:0] eu_flags;
reg  [15:0] eu_register_r0;
reg  [15:0] eu_register_r1;
reg  [15:0] eu_register_r2;
reg  [15:0] eu_register_r3;
reg  [15:0] eu_biu_command;
reg  [15:0] eu_biu_dataout;
reg  [15:0] eu_alu_last_result;
reg  [15:0] cpuid_ax;              // CPUID (0F A2) leaf ROM outputs
reg  [15:0] cpuid_bx;
reg  [15:0] cpuid_cx;
reg  [15:0] cpuid_dx;
wire [15:0] adder_out;
wire [16:0] carry;
wire [2:0]  eu_opcode_type;
wire [3:0]  eu_opcode_dst_sel;
wire [3:0]  eu_opcode_op0_sel;
wire [3:0]  eu_opcode_op1_sel;
wire [15:0] eu_opcode_immediate;
wire [2:0]  eu_opcode_jump_src;
wire [3:0]  eu_opcode_jump_cond;
wire [15:0] system_signals;
wire [15:0] eu_alu2;
wire [15:0] eu_alu3;
wire [15:0] eu_alu4;
wire [15:0] eu_alu5;
wire [15:0] eu_alu6;
wire [15:0] eu_alu7;
wire [15:0] eu_alu_out;
wire [15:0] eu_operand0;
wire [15:0] eu_operand1;
wire [31:0] eu_rom_data;
wire [15:0] add_total;
wire [15:0] sub_total;
wire [15:0] adc_total;
wire [15:0] sbb_total;




//------------------------------------------------------------------------
//
// EU Microcode RAM.  4Kx32 DPRAM
//
//------------------------------------------------------------------------

EU4Kx32      EU4Kx32_i (

  .clka     (CORE_CLK_INT),
  .addra    (eu_rom_address[11:0]),
  .douta    (eu_rom_data)

  );



//------------------------------------------------------------------------
//
// Combinationals
//
//------------------------------------------------------------------------

assign EU_BIU_COMMAND       = eu_biu_command;
assign EU_BIU_DATAOUT       = eu_biu_dataout;
assign EU_REGISTER_R3       = eu_register_r3;
assign EU_FLAG_I            = intr_enable_delayed;
assign EU_PREFIX_LOCK       = eu_prefix_lock;


// EU ROM opcode decoder
assign eu_opcode_type       = eu_rom_data[30:28];
assign eu_opcode_dst_sel    = eu_rom_data[27:24];
assign eu_opcode_op0_sel    = eu_rom_data[23:20];
assign eu_opcode_op1_sel    = eu_rom_data[19:16];
assign eu_opcode_immediate  = eu_rom_data[15:0];

assign eu_opcode_jump_call  = eu_rom_data[24];
assign eu_opcode_jump_src   = eu_rom_data[22:20];
assign eu_opcode_jump_cond  = eu_rom_data[19:16];

// Extended micro-op flag.  Microcode word bit 31 (above the 3-bit op-type
// field) marks an "extended" micro-op without disturbing op-type decode.
// The immediate field [15:0] then sub-selects which one:
//   0 = CPUID (0F A2)   1 = RDMSR (0F 32)   2 = WRMSR (0F 30)
assign eu_op_ext            = eu_rom_data[31];

// An extended micro-op only takes effect when the pipeline is not stalled.
// Otherwise the word sitting in a taken jump's delay slot (where
// eu_stall_pipeline=1) would leak its strobe/writeback -- e.g. a handler
// ending in a jump to the shared tail, whose sequential-next word is the
// next handler's extended op, would run that op too. The normal register
// writeback below is gated on eu_stall_pipeline==0 for the same reason;
// the extended ops must match.
assign eu_op_ext_act        = eu_op_ext & ~eu_stall_pipeline;

// WRMSR (0F 30): when the extended micro-op carries sub-op 2, strobe the
// feature byte (AX[7:0]) over to the BIU so it loads feature_reg -- a clean
// register write, distinct from the 0xFFFF0 memory-write snoop path.
assign EU_FEATURE_WR        = (eu_op_ext_act == 1'b1 && eu_opcode_immediate == 16'h0002) ? 1'b1 : 1'b0;
assign EU_FEATURE_DATA      = eu_register_ax[7:0];

// WRMSR index 1 (boot control): sub-op 3 pulses a warm-reboot request, with
// AX[0] selecting the slot (0 = recovery, 1 = update). The reconfiguration
// machinery lives at the top level (icap_reboot). No register writeback.
assign EU_BOOT_REBOOT       = (eu_op_ext_act == 1'b1 && eu_opcode_immediate == 16'h0003) ? 1'b1 : 1'b0;
assign EU_BOOT_SLOT         = eu_register_ax[0];

// DOWNLOAD MICROCODE -- SPI config-flash access (sub-ops 4/5/6, behind
// WRMSR/RDMSR indices 2/3). The flash holds the recovery + update bitstreams;
// software drives the in-fabric SPI master (spi_flash.v at the top level) to
// erase/program/read it, so the update slot can be rewritten (or corrupted to
// test the MultiBoot fallback). See docs/multiboot.md.
//   sub-op 4 (WRMSR idx 2): drive CS#  -- AX[0] frames each SPI transaction.
//   sub-op 5 (WRMSR idx 3): shift one byte -- AX[7:0] out (MOSI), in (MISO).
//   sub-op 6 (RDMSR idx 3): handled in the writeback block (reads FLASH_*).
assign EU_FLASH_CS_WR       = (eu_op_ext_act == 1'b1 && eu_opcode_immediate == 16'h0004) ? 1'b1 : 1'b0;
assign EU_FLASH_CS          = eu_register_ax[0];
assign EU_FLASH_XFER_WR     = (eu_op_ext_act == 1'b1 && eu_opcode_immediate == 16'h0005) ? 1'b1 : 1'b0;
assign EU_FLASH_TX          = eu_register_ax[7:0];



assign  eu_operand0 = (eu_opcode_op0_sel==4'h0) ? eu_register_ax  :
                      (eu_opcode_op0_sel==4'h1) ? eu_register_bx  :
                      (eu_opcode_op0_sel==4'h2) ? eu_register_cx  :
                      (eu_opcode_op0_sel==4'h3) ? eu_register_dx  :
                      (eu_opcode_op0_sel==4'h4) ? eu_register_sp  :
                      (eu_opcode_op0_sel==4'h5) ? eu_register_bp  :
                      (eu_opcode_op0_sel==4'h6) ? eu_register_si  :
                      (eu_opcode_op0_sel==4'h7) ? eu_register_di  :
                      (eu_opcode_op0_sel==4'h8) ? eu_flags        :
                      (eu_opcode_op0_sel==4'h9) ? eu_register_r0  :
                      (eu_opcode_op0_sel==4'hA) ? eu_register_r1  :
                      (eu_opcode_op0_sel==4'hB) ? eu_register_r2  :
                      (eu_opcode_op0_sel==4'hC) ? eu_register_r3  :
                      (eu_opcode_op0_sel==4'hD) ? eu_biu_command  :
                      (eu_opcode_op0_sel==4'hE) ? system_signals  :
                                                  16'h0           ;


assign  eu_operand1 = (eu_opcode_op1_sel==4'h0) ? BIU_REGISTER_ES     :
                      (eu_opcode_op1_sel==4'h1) ? BIU_REGISTER_SS     :
                      (eu_opcode_op1_sel==4'h2) ? BIU_REGISTER_CS     :
                      (eu_opcode_op1_sel==4'h3) ? BIU_REGISTER_DS     :
                      (eu_opcode_op1_sel==4'h4) ? { 8'h00 , PFQ_TOP_BYTE }  :
                      (eu_opcode_op1_sel==4'h5) ? BIU_REGISTER_RM     :
                      (eu_opcode_op1_sel==4'h6) ? BIU_REGISTER_REG    :
                      (eu_opcode_op1_sel==4'h7) ? BIU_RETURN_DATA     :
                      (eu_opcode_op1_sel==4'h8) ? PFQ_ADDR_OUT        :
                      (eu_opcode_op1_sel==4'h9) ? eu_register_r0      :
                      (eu_opcode_op1_sel==4'hA) ? eu_register_r1      :
                      (eu_opcode_op1_sel==4'hB) ? eu_register_r2      :
                      (eu_opcode_op1_sel==4'hC) ? eu_register_r3      :
                      (eu_opcode_op1_sel==4'hD) ? eu_alu_last_result  :
                      (eu_opcode_op1_sel==4'hE) ? system_signals      :
                                                  eu_opcode_immediate ;



// JUMP condition codes
assign eu_jump_boolean = ( (idiv_opcode=='h1) && (eu_rom_address == 'h0E76) && (eu_register_ax[15:7]!='h0)) ? 1'b1 :
                         ( (idiv_opcode=='h1) && (eu_rom_address == 'h0F02) && ( (eu_register_dx!='h0) || (eu_register_ax[15]!='h0) )) ? 1'b1 :
                         (eu_opcode_jump_cond==4'h0)                               ? 1'b1 : // unconditional jump
                         (eu_opcode_jump_cond==4'h1 && eu_alu_last_result!=16'h0)  ? 1'b1 :
                         (eu_opcode_jump_cond==4'h2 && eu_alu_last_result==16'h0)  ? 1'b1 :
                                                                                     1'b0 ;




// Consolidated system signals
assign system_signals[13]   = eu_add_carry8;
assign system_signals[12]   = BIU_CLK_COUNTER_ZERO;
assign system_signals[11]   = eu_add_overflow16;
assign system_signals[10]   = BIU_FEATURE[2];    // "0F is extension prefix" feature bit
assign system_signals[9]    = eu_add_overflow8;
assign system_signals[8]    = eu_tr_latched;
assign system_signals[7]    = ~PFQ_EMPTY;
assign system_signals[6]    = biu_done_caught;
assign system_signals[5]    = TEST_N_INT;
assign system_signals[4]    = eu_add_aux_carry;
assign system_signals[3]    = BIU_NMI_CAUGHT;
assign system_signals[2]    = eu_parity;
assign system_signals[1]    = intr_asserted;
assign system_signals[0]    = eu_add_carry;


assign eu_prefix_repnz      = eu_flags[15];
assign eu_prefix_rep        = eu_flags[14];
assign eu_prefix_lock       = eu_flags[13];
assign BIU_NMI_DEBOUNCE     = eu_flags[12];
assign eu_flag_o            = eu_flags[11];
assign eu_flag_d            = eu_flags[10];
assign eu_flag_i            = eu_flags[9];
assign eu_flag_t            = eu_flags[8];
assign eu_flag_s            = eu_flags[7];
assign eu_flag_z            = eu_flags[6];
assign eu_tf_debounce       = eu_flags[5];
assign eu_flag_a            = eu_flags[4];
assign eu_nmi_pending       = eu_flags[3];
assign eu_flag_p            = eu_flags[2];
assign eu_flag_temp         = eu_flags[1];
assign eu_flag_c            = eu_flags[0];



// EU ALU Operations
// ------------------------------------------
//     eu_alu0 = NOP
//     eu_alu1 = JUMP
assign eu_alu2 = adder_out;                                     // ADD
assign eu_alu3 = { eu_operand0[7:0] , eu_operand0[15:8] };      // BYTESWAP
assign eu_alu4 = eu_operand0 & eu_operand1;                     // AND
assign eu_alu5 = eu_operand0 | eu_operand1;                     // OR
assign eu_alu6 = eu_operand0 ^ eu_operand1;                     // XOR
assign eu_alu7 = { 1'b0 , eu_operand0[15:1] };                  // SHR




// Mux the ALU operations
assign eu_alu_out = (eu_opcode_type==3'h2) ? eu_alu2 :
                    (eu_opcode_type==3'h3) ? eu_alu3 :
                    (eu_opcode_type==3'h4) ? eu_alu4 :
                    (eu_opcode_type==3'h5) ? eu_alu5 :
                    (eu_opcode_type==3'h6) ? eu_alu6 :
                    (eu_opcode_type==3'h7) ? eu_alu7 :
                                             20'hEEEEE;





// 16-bit adder for the EU.  Written as a single straight addition so XST infers
// the Spartan-6 dedicated CARRY4 fast-carry chain instead of a LUT ripple-carry
// (the ripple adder was the 110 MHz critical path).  The intermediate carries
// the flag logic samples (carry[4]=AF, carry[7], carry[8]=byte CF, carry[15],
// carry[16]=word CF) are recovered algebraically from the full-adder identity
// carry-in[i] = sum[i] ^ a[i] ^ b[i]; carry[16] is the addition's carry-out.
// This is bit-for-bit identical to a ripple-carry adder but off the slow path.
wire [16:0] eu_add_sum16 = {1'b0, eu_operand0} + {1'b0, eu_operand1};
assign adder_out = eu_add_sum16[15:0];
assign carry[0]  = 1'b0;
assign carry[16] = eu_add_sum16[16];
genvar i;
generate
  for (i=1; i < 16; i=i+1)
    begin : GEN_CARRY
      assign carry[i] = adder_out[i] ^ eu_operand0[i] ^ eu_operand1[i];
    end
endgenerate

assign eu_parity = ~(eu_alu_last_result[0]^eu_alu_last_result[1]^eu_alu_last_result[2]^eu_alu_last_result[3]^eu_alu_last_result[4]^eu_alu_last_result[5]^eu_alu_last_result[6]^eu_alu_last_result[7]);


assign eu_biu_req                      = eu_biu_command[9];

assign intr_asserted = BIU_INTR & intr_enable_delayed;


assign new_instruction = (eu_rom_address[12:8]==5'h01) ? 1'b1 : 1'b0;


assign add_total = eu_register_r0 + eu_register_r1;
assign adc_total = eu_register_r0 + eu_register_r1 + eu_flag_c;
assign sub_total = eu_register_r0 - eu_register_r1;
assign sbb_total = eu_register_r0 - eu_register_r1 - eu_flag_c;


// CPUID (0F A2) leaf ROM -- 16-bit-adapted: AX selects the leaf, the leaf
// data comes back in AX:BX:CX:DX (bytes packed low-byte-first per register).
//   leaf 0  : AX = highest supported leaf, BX:CX:DX = vendor sig "SeeICM"
//   leaf 1  : AX = hw/ABI revision,        BX = feature flags (b0 fast-clock,
//             b1 fast-sram, b2 ext-prefix), CX = which MultiBoot image this
//             is: "UP" (0x5055) update slot, "RE" (0x4552) recovery.
`ifdef UPDATE_IMAGE
  `define CPUID_SLOT 16'h5055       // "UP"
`else
  `define CPUID_SLOT 16'h4552       // "RE"
`endif
//   leaf 2-4: model name "ICM Varsity" (8 bytes/leaf, NUL-padded)
//   leaf 5-8: the build's version string (rtl/eu_cpuid_data.vh, generated by
//             scripts/gen_cpuid_data.py; 8 bytes/leaf, NUL-padded)
always @(*)
  begin
    case (eu_register_ax)
      16'h0000 : begin cpuid_ax = `CPUID_MAXLEAF; cpuid_bx = 16'h6553; cpuid_cx = 16'h4965; cpuid_dx = 16'h4D43; end // maxleaf, "Se","eI","CM"
      16'h0001 : begin cpuid_ax = 16'h0001; cpuid_bx = 16'h0007; cpuid_cx = `CPUID_SLOT; cpuid_dx = 16'h0000; end // rev1, feat=clk|sram|ext, slot
      16'h0002 : begin cpuid_ax = 16'h4349; cpuid_bx = 16'h204D; cpuid_cx = 16'h6156; cpuid_dx = 16'h7372; end // "IC","M ","Va","rs"
      16'h0003 : begin cpuid_ax = 16'h7469; cpuid_bx = 16'h0079; cpuid_cx = 16'h0000; cpuid_dx = 16'h0000; end // "it","y",0,0
      16'h0004 : begin cpuid_ax = 16'h0000; cpuid_bx = 16'h0000; cpuid_cx = 16'h0000; cpuid_dx = 16'h0000; end // 0,0,0,0
      16'h0005 : begin cpuid_ax = `CPUID_VER_L5_AX; cpuid_bx = `CPUID_VER_L5_BX; cpuid_cx = `CPUID_VER_L5_CX; cpuid_dx = `CPUID_VER_L5_DX; end // git version bytes 0-7
      16'h0006 : begin cpuid_ax = `CPUID_VER_L6_AX; cpuid_bx = `CPUID_VER_L6_BX; cpuid_cx = `CPUID_VER_L6_CX; cpuid_dx = `CPUID_VER_L6_DX; end // git version bytes 8-15
      16'h0007 : begin cpuid_ax = `CPUID_VER_L7_AX; cpuid_bx = `CPUID_VER_L7_BX; cpuid_cx = `CPUID_VER_L7_CX; cpuid_dx = `CPUID_VER_L7_DX; end // git version bytes 16-23
      16'h0008 : begin cpuid_ax = `CPUID_VER_L8_AX; cpuid_bx = `CPUID_VER_L8_BX; cpuid_cx = `CPUID_VER_L8_CX; cpuid_dx = `CPUID_VER_L8_DX; end // git version bytes 24-31
      default  : begin cpuid_ax = 16'h0000; cpuid_bx = 16'h0000; cpuid_cx = 16'h0000; cpuid_dx = 16'h0000; end
    endcase
  end


//------------------------------------------------------------------------------------------
//
// EU Microsequencer
//
//------------------------------------------------------------------------------------------

always @(posedge CORE_CLK_INT)
begin : EU_MICROSEQUENCER

  if (RESET_INT==1'b1)
    begin
      biu_done_d1 <= 'h0;
      biu_done_d2 <= 'h0;
      eu_biu_req_d1 <= 'h0;
      biu_done_caught <= 'h0;
      eu_flag_t_d <= 'h0;
      eu_tr_latched <= 'h0;
      eu_add_carry <= 'h0;
      eu_add_carry8 <= 'h0;
      eu_add_aux_carry <= 'h0;
      eu_add_overflow16 <= 'h0;
      eu_add_overflow8 <= 'h0;
      eu_alu_last_result <= 'h0;
      eu_register_ax  <= 'h0;
      eu_register_bx  <= 'h0;
      eu_register_cx  <= 'h0;
      eu_register_dx  <= 'h0;
      eu_register_sp  <= 'h0;
      eu_register_bp  <= 'h0;
      eu_register_si  <= 'h0;
      eu_register_di  <= 'h0;
      eu_flags <= 'h0;
      eu_register_r0 <= 'h0;
      eu_register_r1 <= 'h0;
      eu_register_r2 <= 'h0;
      eu_register_r3 <= 'h0;
      eu_biu_command <= 'h0;
      eu_biu_dataout <= 'h0;
      eu_stall_pipeline <= 'h0;
      eu_rom_address <= 13'h0020;
      eu_calling_address <= 'h0;
      intr_enable_delayed <= 1'b0;
      idiv_opcode <= 'h0;
    end

else
  begin

    // Delay the INTR enable flag until after the next instruction begins.
    // No delay when it is disabled.
    // Exception: when the microcode is executing IRET's "OR r0 into
    // FLAGS" step, update intr_enable_delayed in the same cycle
    // directly from bit 9 of the ALU output (= the new popped IF).
    // The microcode word is at ROM address 0x0532; ROM has 1-cycle
    // synchronous read, so eu_rom_data shows that word when
    // eu_rom_address has advanced to 0x0533. Must come BEFORE the
    // eu_flag_i==0 short-circuit because eu_flag_i is still the OLD
    // value at this point (typically 0 — we're returning from an ISR
    // that ran with CLI). Real 8086 only delays interrupt recognition
    // after STI / MOV SS / POP SS — not after IRET.
    if (eu_stall_pipeline==1'b0 && eu_opcode_type!=3'h0 && eu_opcode_type!=3'h1
        && eu_rom_address==13'h0533)
      begin
        intr_enable_delayed <= eu_alu_out[9];
      end
    else if (eu_flag_i==1'b0)
      begin
        intr_enable_delayed <= 1'b0;
      end
    else
    if (new_instruction==1'b1)
      begin
        intr_enable_delayed <= eu_flag_i;
      end

    // Latch the TF flag on its rising edge.
    eu_flag_t_d <= eu_flag_t;
    if (eu_flag_t_d==1'b0 && eu_flag_t==1'b1)
      begin
        eu_tr_latched <= 1'b1;
      end
    else if (eu_tf_debounce==1'b1)
      begin
        eu_tr_latched <= 1'b0;
      end



    // Latch the done bit from the biu.
    // Debounce it when the request is released.
    biu_done_d1 <= BIU_DONE;
    biu_done_d2 <= biu_done_d1;
    eu_biu_req_d1 <= eu_biu_req;
    if (biu_done_d2==1'b0 && biu_done_d1==1'b1)
      biu_done_caught <= 1'b1;
    else if (eu_biu_req_d1==1'b1 && eu_biu_req==1'b0)
      biu_done_caught <= 1'b0;


    // ADD - Byte
    //
    if (eu_rom_address == 16'h09C9)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[7]==1'b0) && (eu_register_r1[7]==1'b0) && (add_total[7]==1'b1) ) ||
            ( (eu_register_r0[7]==1'b1) && (eu_register_r1[7]==1'b1) && (add_total[7]==1'b0) ) )
         begin
           eu_add_overflow8_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow8_fixed <= 1'b0;
         end
      end

    // ADC - Byte
    //
    if (eu_rom_address == 16'h0A03)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[7]==1'b0) && (eu_register_r1[7]==1'b0) && (adc_total[7]==1'b1) ) ||
            ( (eu_register_r0[7]==1'b1) && (eu_register_r1[7]==1'b1) && (adc_total[7]==1'b0) ) )
         begin
           eu_add_overflow8_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow8_fixed <= 1'b0;
         end
      end

    // SUB - Byte
    //
    if (eu_rom_address == 16'h0A46)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[7]==1'b0) && (eu_register_r1[7]==1'b1) && (sub_total[7]==1'b1) ) ||
            ( (eu_register_r0[7]==1'b1) && (eu_register_r1[7]==1'b0) && (sub_total[7]==1'b0) ) )
          begin
           eu_add_overflow8_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow8_fixed <= 1'b0;
         end
      end

    // SBB - Byte
    //
    if (eu_rom_address == 16'h0AAE)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[7]==1'b0) && (eu_register_r1[7]==1'b1) && (sbb_total[7]==1'b1) ) ||
            ( (eu_register_r0[7]==1'b1) && (eu_register_r1[7]==1'b0) && (sbb_total[7]==1'b0) ) )
          begin
           eu_add_overflow8_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow8_fixed <= 1'b0;
         end
      end

    // ADD - Word
    //
    if (eu_rom_address == 16'h09CC)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[15]==1'b0) && (eu_register_r1[15]==1'b0) && (add_total[15]==1'b1) ) ||
            ( (eu_register_r0[15]==1'b1) && (eu_register_r1[15]==1'b1) && (add_total[15]==1'b0) ) )
         begin
           eu_add_overflow16_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow16_fixed <= 1'b0;
         end
      end

    // ADC - Word
    //
    if (eu_rom_address == 16'h0A12)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[15]==1'b0) && (eu_register_r1[15]==1'b0) && (adc_total[15]==1'b1) ) ||
            ( (eu_register_r0[15]==1'b1) && (eu_register_r1[15]==1'b1) && (adc_total[15]==1'b0) ) )
         begin
           eu_add_overflow16_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow16_fixed <= 1'b0;
         end
      end

    // SUB - Word
    //
    if (eu_rom_address == 16'h0A52)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[15]==1'b0) && (eu_register_r1[15]==1'b1) && (sub_total[15]==1'b1) ) ||
            ( (eu_register_r0[15]==1'b1) && (eu_register_r1[15]==1'b0) && (sub_total[15]==1'b0) ) )
          begin
           eu_add_overflow16_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow16_fixed <= 1'b0;
         end
      end

    // SBB - Word
    //
    if (eu_rom_address == 16'h0ABA)
      begin
        eu_overflow_override <= 1'b1;

       if ( ( (eu_register_r0[15]==1'b0) && (eu_register_r1[15]==1'b1) && (sbb_total[15]==1'b1) ) ||
            ( (eu_register_r0[15]==1'b1) && (eu_register_r1[15]==1'b0) && (sbb_total[15]==1'b0) ) )
          begin
           eu_add_overflow16_fixed <= 1'b1;
         end
       else
          begin
           eu_add_overflow16_fixed <= 1'b0;
         end
      end


    // Debounce the overflow flag override when microcode returns to the main loop
    // Store initial values of AX and DX
    //
    if (eu_rom_address == 'h0011)
      begin
        eu_overflow_override <= 1'b0;
        initial_ax <= eu_register_ax;
        initial_dx <= eu_register_dx;
        idiv_opcode <= 'h0;
      end

    if ( (eu_rom_address=='h0E54) || (eu_rom_address=='h0ED0) )
      begin
        idiv_opcode <= 'h1;
      end


    // Generate and store flags for addition
    if (eu_stall_pipeline==1'b0 && eu_opcode_type==3'h2)
      begin
        eu_add_carry       <= carry[16];
        eu_add_carry8      <= carry[8];
        eu_add_aux_carry   <= carry[4];
        eu_add_overflow16  <= (eu_overflow_override==1'b1) ? eu_add_overflow16_fixed : (carry[16] ^ carry[15]);
        eu_add_overflow8   <= (eu_overflow_override==1'b1) ? eu_add_overflow8_fixed  : (carry[8]  ^ carry[7] );
      end


    // Register writeback
    if (eu_stall_pipeline==1'b0 && eu_opcode_type!=3'h0 && eu_opcode_type!=3'h1)
      begin
        eu_alu_last_result <= eu_alu_out[15:0];
        case (eu_opcode_dst_sel)  // synthesis parallel_case
          4'h0 : eu_register_ax   <= eu_alu_out[15:0];
          4'h1 : eu_register_bx   <= eu_alu_out[15:0];
          4'h2 : eu_register_cx   <= eu_alu_out[15:0];
          4'h3 : eu_register_dx   <= eu_alu_out[15:0];
          4'h4 : eu_register_sp   <= eu_alu_out[15:0];
          4'h5 : eu_register_bp   <= eu_alu_out[15:0];
          4'h6 : eu_register_si   <= eu_alu_out[15:0];
          4'h7 : eu_register_di   <= eu_alu_out[15:0];
          4'h8 : eu_flags         <= eu_alu_out[15:0];
          4'h9 : eu_register_r0   <= eu_alu_out[15:0];
          4'hA : eu_register_r1   <= eu_alu_out[15:0];
          4'hB : eu_register_r2   <= eu_alu_out[15:0];
          4'hC : eu_register_r3   <= eu_alu_out[15:0];
          4'hD : eu_biu_command   <= eu_alu_out[15:0];
          //4'hE : ;
          4'hF : eu_biu_dataout   <= eu_alu_out[15:0];
          default :  ;
        endcase
    end

    // Extended micro-ops (microcode word bit 31).  The immediate field
    // sub-selects.  All use op-type 0 so the gated dst_sel writeback above
    // does not also fire.
    //   imm 0 = CPUID (0F A2): read AX as the leaf selector, write the leaf
    //           ROM data to AX:BX:CX:DX (non-blocking: RHS sees old AX).
    //   imm 1 = RDMSR (0F 32), index 0: read the feature_reg register into
    //           AX[7:0], zero the rest of DX:AX.
    //   imm 2 = WRMSR (0F 30), index 0: feature-register write, handled
    //           combinationally via EU_FEATURE_WR (no GP-reg writeback).
    //   imm 3 = WRMSR (0F 30), index 1: warm-reboot, handled combinationally
    //           via EU_BOOT_REBOOT (no GP-reg writeback).
    //   imm 4 = WRMSR (0F 30), index 2: flash CS#, combinational (EU_FLASH_CS_WR).
    //   imm 5 = WRMSR (0F 30), index 3: flash byte shift, comb (EU_FLASH_XFER_WR).
    //   imm 6 = RDMSR (0F 32), index 3: flash status -> AX (busy|rx), DX=0.
    if (eu_op_ext_act == 1'b1)
      begin
        if (eu_opcode_immediate == 16'h0000)
          begin
            eu_register_ax <= cpuid_ax;
            eu_register_bx <= cpuid_bx;
            eu_register_cx <= cpuid_cx;
            eu_register_dx <= cpuid_dx;
          end
        else if (eu_opcode_immediate == 16'h0001)
          begin
            eu_register_ax <= { 8'h00, BIU_FEATURE };
            eu_register_dx <= 16'h0000;
          end
        else if (eu_opcode_immediate == 16'h0006)
          begin
            // RDMSR index 3 (flash status): AX[15] = SPI engine busy,
            // AX[7:0] = last byte shifted in (the read-data of the prior xfer).
            eu_register_ax <= { FLASH_BUSY, 7'h00, FLASH_RX };
            eu_register_dx <= 16'h0000;
          end
      end

    // Restore initial values of AX and DX upon entering overflow DIV0 microcode
    //
    if (eu_rom_address == 'h0F11)
      begin
        eu_register_ax <= initial_ax;
        eu_register_dx <= initial_dx;
      end


    // JUMP Opcode
    if (eu_stall_pipeline==1'b0 && eu_opcode_type==3'h1 && eu_jump_boolean==1'b1)
      begin
        eu_stall_pipeline <= 1'b1;

         // For subroutine CALLs, store next opcode address
        if (eu_opcode_jump_call==1'b1)
          begin
            eu_calling_address[51:0] <= {eu_calling_address[38:0] , eu_rom_address[12:0] };  // 4 deep calling addresses
          end

        case (eu_opcode_jump_src)  // synthesis parallel_case
          3'h0 : eu_rom_address <= eu_opcode_immediate[12:0];
          3'h1 : eu_rom_address <= { 4'b0 , 1'b1 , PFQ_TOP_BYTE }; // If only used for primary opcode jump, maybe make fixed prepend rather than immediate value prepend?
          3'h2 : eu_rom_address <= { eu_opcode_immediate[4:0], PFQ_TOP_BYTE[7:6] , PFQ_TOP_BYTE[2:0] , 3'b000 }; // Rearranged mod_reg_rm byte - imm,MOD,RM,000
          3'h3 : begin
                   eu_rom_address <= eu_calling_address[12:0];
                   eu_calling_address[38:0] <= eu_calling_address[51:13];
                 end
          3'h4 : eu_rom_address <= { eu_opcode_immediate[7:0],  eu_biu_dataout[3:0] , 1'b0 };  // Jump table for EA register fetch decoding.  Jump Addresses decoded from biu_dataout.
          3'h5 : eu_rom_address <= { eu_opcode_immediate[6:0],  eu_biu_dataout[3:0] , 2'b00 }; // Jump table for EA register writeback decoding.  Jump Addresses decoded from biu_dataout.
          3'h6 : eu_rom_address <= { eu_opcode_immediate[12:3], eu_biu_dataout[5:3] };         // Jump table for instructions that share same opcode and decode using the REG field.

          default :  ;
        endcase
      end

    else
      begin
        eu_stall_pipeline <= 1'b0; // Debounce the pipeline stall
        eu_rom_address <= eu_rom_address + 1'b1;
      end

end
end // EU Microsequencer




endmodule // eu.v
