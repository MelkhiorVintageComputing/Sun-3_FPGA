`timescale 1ns / 1ps

//
// The GX (cg6) as a 3/60's P4 board: SunGXEngine's gxe_top
// (Inputs/SunGXEngine, doc/interface.md, doc/porting-sun3fpga.md) between
// the memory bridge's Wishbone master and memory, in the memory controller's
// clock.
//
// **The path.**  sun3_fpga sends the GX's three ranges through the memory
// bridge as MATCH_CG, which maps physical 0xFF000000 + n to Wishbone byte
// 0x0F000000 + n, uncached and in order with every other access (posted
// writes, tagged reads).  Here, on the bridge's ui_clk side, they are split
// off by address:
//
//   byte 0x0F200000-0x0F3FFFFF  card 0x200000  wbs_sys (DAC, FHC, THC)
//   byte 0x0F700000-0x0F701FFF  card 0x700000  wbs_fbc (FBC, TEC)
//   byte 0x0F800000-0x0F8FFFFF  card 0x800000  VRAM: on to memory, held (below)
//   anything else                              on to memory, unchanged
//
// The card's other offsets never get here: sun3_fpga answers them itself
// (read 0), so nothing else in this window can alias the bw2's at
// 0x0FE00000.  One queue keeps program order: a BLIT started by a register
// write cannot overtake the CPU's earlier pixel writes (porting 4.3).
//
// **Register reads** come back in all four words of the line: the bridge
// takes word PA[3:2] of it.
//
// **The VRAM hold** (porting 4.4, interface "Direct VRAM access"): software
// touches VRAM without waiting for the engine, so a CPU access to VRAM waits
// while busy_o is high, and for the clock after a register access is
// acknowledged (busy_o rises the clock after the access that queued the
// work).  Once let through it stays through until its ack.  Register
// accesses are never held: the engine answers them itself, and a FONT write
// behind a long command is what makes busy_o fall.
//
// **The engine's VRAM master** (128-bit beats, `v_adr' counting them) has
// its byte lanes little-endian, pixel x on lane x mod 16 (interface 2); the
// bridges pack a beat as word k in bits [32k +: 32], big-endian within the
// word.  Reversing the bytes within each 32-bit word makes the engine's pixel
// x the CPU's byte x (porting 5.2).  `v_sel' is active high, as the
// engine's.
//
module sun3_gx #(
    parameter bit         XFORM     = 1'b1,      // HAS_TEC_XFORM
    parameter int         UNIT_CLKS = 14,        // 16 pixels at 92.94 MHz, in ui_clk (83.33 MHz)
    parameter logic [31:0] VRAM_BASE = 32'h0F80_0000
) (
    input  wire          clk,
    input  wire          rst,

    // ---- from the memory bridge ------------------------------------------
    input  wire          s_cyc,
    input  wire          s_stb,
    input  wire [29:0]   s_adr,          // 32-bit word address
    input  wire [31:0]   s_dat_i,
    input  wire [3:0]    s_sel,
    input  wire          s_we,
    output wire [31:0]   s_dat_o,
    output wire          s_ack,
    output wire [127:0]  s_line,

    // ---- on to memory (as the bridge would have driven it) ----------------
    output wire          m_cyc,
    output wire          m_stb,
    output wire [29:0]   m_adr,
    output wire [31:0]   m_dat_o,
    output wire [3:0]    m_sel,
    output wire          m_we,
    input  wire [31:0]   m_dat_i,
    input  wire          m_ack,
    input  wire [127:0]  m_line,

    // ---- the engine's VRAM master, in the bridges' lane order ------------
    output wire          v_cyc,
    output wire          v_stb,
    output wire          v_we,
    output wire [27:0]   v_adr,          // 16-byte beats
    output wire [15:0]   v_sel,          // 1 = write this byte
    output wire [127:0]  v_dat_o,
    input  wire [127:0]  v_dat_i,
    input  wire          v_ack,

    // ---- to the machine and the scan-out ---------------------------------
    output wire          irq,            // HCMISC INT & INTEN, a level
    output wire          vid_we,
    output wire [1:0]    vid_sel,
    output wire [7:0]    vid_idx,
    output wire [31:0]   vid_data,
    output wire [31:0]   dac_ctrl,
    output wire [31:0]   cursor_xy,
    output wire [31:0]   hcmisc
);

   // ---- the split -----------------------------------------------------------
   wire req     = s_cyc & s_stb;
   wire in_win  = s_adr[29:22] == 8'h0F;
   wire sel_sys = in_win & (s_adr[21:19] == 3'b001);            // card 0x200000-0x3FFFFF
   wire sel_fbc = in_win & (s_adr[21:11] == 11'h380);           // card 0x700000-0x701FFF
   wire sel_vrm = in_win & (s_adr[21:18] == 4'h8);              // card 0x800000-0x8FFFFF
   wire sel_mem = ~sel_sys & ~sel_fbc;

   wire        sys_ack, fbc_ack, busy;
   wire [31:0] sys_dat, fbc_dat;
   wire        reg_ack = sys_ack | fbc_ack;

   reg  reg_ack_q = 1'b0;      // a register access was acknowledged last clock
   reg  vrm_go    = 1'b0;      // the VRAM access in hand has been let through
   wire hold      = busy | reg_ack_q;
   wire vrm_pass  = vrm_go | ~hold;

   always @(posedge clk)
     if (rst) begin
        reg_ack_q <= 1'b0;
        vrm_go    <= 1'b0;
     end else begin
        reg_ack_q <= reg_ack;
        if (m_ack)                                 vrm_go <= 1'b0;
        else if (req & sel_vrm & ~hold)            vrm_go <= 1'b1;
     end

   assign m_cyc   = s_cyc & sel_mem & (~sel_vrm | vrm_pass);
   assign m_stb   = s_stb & sel_mem & (~sel_vrm | vrm_pass);
   assign m_adr   = s_adr;
   assign m_dat_o = s_dat_i;
   assign m_sel   = s_sel;
   assign m_we    = s_we;

   wire [31:0] reg_dat = sys_ack ? sys_dat : fbc_dat;
   assign s_ack   = reg_ack | (m_ack & sel_mem);
   assign s_dat_o = reg_ack ? reg_dat : m_dat_i;
   assign s_line  = reg_ack ? {4{reg_dat}} : m_line;

   // ---- the engine's master: bytes reversed within each word -------------
   wire [127:0] e_dat_o, e_dat_i;
   wire [15:0]  e_sel;
   wire [27:0]  e_adr;
   wire         e_cyc, e_stb, e_we;
   wire [2:0]   e_cti;
   wire [1:0]   e_bte;

   for (genvar k = 0; k < 4; k++) begin : g_word
      for (genvar j = 0; j < 4; j++) begin : g_byte
         assign v_dat_o[32*k + 8*(3-j) +: 8] = e_dat_o[32*k + 8*j +: 8];
         assign e_dat_i[32*k + 8*j +: 8]     = v_dat_i[32*k + 8*(3-j) +: 8];
         assign v_sel[4*k + (3-j)]           = e_sel[4*k + j];
      end
   end
   assign v_cyc = e_cyc;
   assign v_stb = e_stb;
   assign v_we  = e_we;
   assign v_adr = e_adr;


   gxe_top #(
       .MEM_DW        (128),
       .LITEDRAM      (1'b0),
       .VRAM_LOG2     (20),
       .HAS_SYS_REGS  (1'b1),
       .HAS_TEC       (1'b1),
       .HAS_POLY      (1'b1),
       .DBUF          (1'b0),
       .HAS_TEC_XFORM (XFORM),
       .RTY_CLKS      (0),
       .FBID          (8'h60),
       .FBC_REV       (4'd1),
       .THC_REV       (4'd1),
       .UNIT_CLKS     (UNIT_CLKS)
   ) engine (
       .clk_i (clk), .rst_i (rst),

       .wbs_fbc_cyc_i (s_cyc & sel_fbc), .wbs_fbc_stb_i (s_stb & sel_fbc),
       .wbs_fbc_we_i  (s_we), .wbs_fbc_sel_i (s_sel), .wbs_fbc_adr_i (s_adr[10:0]),
       .wbs_fbc_dat_i (s_dat_i), .wbs_fbc_dat_o (fbc_dat), .wbs_fbc_ack_o (fbc_ack),
       .wbs_fbc_err_o (), .wbs_fbc_rty_o (),

       .wbs_sys_cyc_i (s_cyc & sel_sys), .wbs_sys_stb_i (s_stb & sel_sys),
       .wbs_sys_we_i  (s_we), .wbs_sys_sel_i (s_sel), .wbs_sys_adr_i (s_adr[18:0]),
       .wbs_sys_dat_i (s_dat_i), .wbs_sys_dat_o (sys_dat), .wbs_sys_ack_o (sys_ack),
       .wbs_sys_err_o (),

       .wbm_cyc_o (e_cyc), .wbm_stb_o (e_stb), .wbm_we_o (e_we), .wbm_sel_o (e_sel),
       .wbm_adr_o (e_adr), .wbm_dat_o (e_dat_o), .wbm_cti_o (e_cti), .wbm_bte_o (e_bte),
       .wbm_dat_i (e_dat_i), .wbm_ack_i (v_ack), .wbm_err_i (1'b0),

       .ldr_cmd_valid_o (), .ldr_cmd_ready_i (1'b0), .ldr_cmd_we_o (), .ldr_cmd_last_o (),
       .ldr_cmd_addr_o (), .ldr_wdata_valid_o (), .ldr_wdata_ready_i (1'b0),
       .ldr_wdata_data_o (), .ldr_wdata_we_o (), .ldr_rdata_valid_i (1'b0),
       .ldr_rdata_ready_o (), .ldr_rdata_data_i ('0),

       .fb_base_i (VRAM_BASE),
       .ext_config_i (32'h0), .ext_vblank_i (1'b0), .ext_line_i (11'h0), .ext_vds_i (32'h0),

       .irq_o (irq), .busy_o (busy), .bdisp_o (), .flip_o (), .vblank_o (), .vsync_o (),
       .vid_we_o (vid_we), .vid_sel_o (vid_sel), .vid_idx_o (vid_idx), .vid_data_o (vid_data),
       .dac_ctrl_o (dac_ctrl), .cursor_xy_o (cursor_xy), .hcmisc_o (hcmisc), .timing_o (),
       .qtiming_o ()
   );

   // gxe_top's remaining outputs (single-chip timing) are left open.

endmodule
