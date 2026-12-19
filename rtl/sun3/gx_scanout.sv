`timescale 1ns / 1ps

`include "sun3_attr.vh"

//
// The GX's picture on the board's HDMI output: its 8-bit VRAM read out of
// DDR3 and shown through its Bt458 and the THC's cursor.  The engine
// (Inputs/SunGXEngine, sun3_gx.sv) has no scan-out of its own; it announces
// what a scan-out needs (doc/interface.md 1.2, porting-sun3fpga.md 6).  Built
// like cg4_scanout.sv, whose fetch this is with the colour plane alone, and
// fb_scanout.sv, which has the reasoning behind the clocking and the raster:
// VESA 1280x1024@60 with the 1152x900 screen centred, the border black.
//
//   ui_clk     the memory controller's and the engine's (mig_arb client 1)
//   clk_pixel  the raster's (108 MHz)
//
// **VRAM**: a byte a pixel, 1152 bytes a line, at DDR3 byte 0x0F800000 (the
// P4 window's 0x800000, sun3_gx.sv).  Pixel x of a line is the CPU's byte x,
// so in its beat it is bits {x[3:2], ~x[1:0], 3'b000} +: 8, as the cg4's
// colour plane.
//
// **The mix** (porting-sun3fpga.md 6.3, gx-spec 7.4 and 6.3): with P the
// VRAM byte, A and B the cursor planes' bits there (0 outside the cursor),
// CR the Bt458's command register and RM its read mask,
//     OL  = {B & CR[1], A & CR[0]}      (plane A, CURSORA at 0x900, is OL0)
//     rgb = OL != 0 ? overlay[OL] : CR[6] ? palette[P & RM] : overlay[0]
// and black where HCMISC.VIDEO is clear and in the border.  Blinking is not
// modelled (no Sun software turns it on).
//
// **The cursor**: 32x32, top-left corner at CURSOR_XY (X in 31:16, Y in 15:0,
// signed, in screen pixels; -32,-32 is off), latched at the start of the
// vertical blank as the THC does.  Row r's bit 31 is its leftmost pixel.
//
// **State from the engine**, in ui_clk:
// - the palette (256 x 24) is a RAM written by the vid_* events and read on
//   clk_pixel, as the cg4's colour map;
// - the cursor planes (2 x 32 rows of 32 bits) likewise, read once a line;
// - the overlay colours, dac_ctrl, cursor_xy and hcmisc change rarely: they
//   cross as words, sampled through two flops and taken only when two
//   samples in a row agree, so a word caught while it changed is never used.
//
// **Timing**: rgb is for the pixel at cx, as fb_scanout's is: VRAM is read
// LEAD clocks ahead (the palette adds two clocks, the mix one).
//
module gx_scanout #(
    parameter logic [27:0] VRAM_APP_BASE = 28'h7C00000,   // byte 0x0F800000
    parameter int FB_W     = 1152,
    parameter int FB_H     = 900,
    parameter int SCREEN_W = 1280,
    parameter int SCREEN_H = 1024,
    parameter int BURST    = 18
) (
    // ---- ui_clk: mig_arb client 1, and the engine's video state -----------
    input  wire         ui_clk,
    input  wire         ui_rst,
    output wire [27:0]  c_addr,         // the burst's first beat
    output wire [4:0]   c_len,          // beats in the burst
    output wire         c_req,          // held, with c_addr and c_len, until its last c_done
    input  wire         c_done,         // one beat, in order
    input  wire [127:0] c_rdata,

    input  wire         vid_we,         // gxe_top's vid_* events
    input  wire [1:0]   vid_sel,        // 0 palette, 1 overlay, 2 cursor A, 3 cursor B
    input  wire [7:0]   vid_idx,
    input  wire [31:0]  vid_data,       // {8'h0, R, G, B} or a cursor row
    input  wire [31:0]  dac_ctrl,       // {test, command, blink mask, read mask}
    input  wire [31:0]  cursor_xy,
    input  wire [31:0]  hcmisc,

    // ---- clk_pixel ----------------------------------------------------------
    input  wire         clk_pixel,
    input  wire         pix_rst,
    input  wire [11:0]  cx,
    input  wire [10:0]  cy,
    output wire [23:0]  rgb
);

   localparam int CBEATS = FB_W / 16;           // 72
   localparam int X0     = (SCREEN_W - FB_W) / 2;
   localparam int Y0     = (SCREEN_H - FB_H) / 2;
   localparam int LEAD   = 3;                   // clocks from VRAM to rgb
   localparam int HCMISC_VIDEO = 10;            // gxe_pkg::HCMISC_VIDEO

   // Line buffer, two lines, indexed {line[0], beat}: 72 of 128 used.
   `SUN3_RAM_BLOCK reg [127:0] cbuf [0:255];

   // The palette and the cursor planes: written in ui_clk, read on clk_pixel.
   `SUN3_RAM_BLOCK reg [23:0] pal [0:255];
   reg [31:0] cur_a [0:31];
   reg [31:0] cur_b [0:31];
   // The overlay colours, held in ui_clk.
   reg [23:0] ovl_u [0:3];

   always @(posedge ui_clk)
     if (vid_we)
       case (vid_sel)
         2'd0:    pal[vid_idx]        <= vid_data[23:0];
         2'd1:    ovl_u[vid_idx[1:0]] <= vid_data[23:0];
         2'd2:    cur_a[vid_idx[4:0]] <= vid_data;
         default: cur_b[vid_idx[4:0]] <= vid_data;
       endcase

   initial begin
      for (int i = 0; i < 4; i++)  ovl_u[i] = 24'h0;
      for (int i = 0; i < 32; i++) begin cur_a[i] = 32'h0; cur_b[i] = 32'h0; end
   end

   // ======================================================================
   // clk_pixel
   // ======================================================================
   wire [11:0] px     = cx + 12'(LEAD);         // the pixel being read out now
   wire        in_y   = (cy >= Y0) && (cy < Y0 + FB_H);
   wire        in_x   = (px >= X0) && (px < X0 + FB_W);
   wire [10:0] fb_row = cy - Y0[10:0];
   wire        rdbuf  = fb_row[0];

   // Quasi-static words from ui_clk: two flops, then taken only when two
   // samples in a row agree.
   wire [159:0] w_u = {ovl_u[3], ovl_u[2], ovl_u[1], ovl_u[0],
                       dac_ctrl[23:16], dac_ctrl[7:0], hcmisc[HCMISC_VIDEO], 15'h0, cursor_xy};
   `SUN3_ASYNC_REG reg [159:0] w_s1 = '0, w_s2 = '0;
   reg [159:0] w_s3 = '0, w_q = '0;
   always @(posedge clk_pixel) begin
      w_s1 <= w_u; w_s2 <= w_s1; w_s3 <= w_s2;
      if (w_s2 == w_s3) w_q <= w_s3;
   end
   // {ovl3, ovl2, ovl1, ovl0, command, read mask, VIDEO, 15'h0, cursor_xy}
   wire [23:0] ovl0    = w_q[87:64];
   wire [23:0] ovl1    = w_q[111:88];
   wire [23:0] ovl2    = w_q[135:112];
   wire [23:0] ovl3    = w_q[159:136];
   wire [7:0]  cmd     = w_q[63:56];
   wire [7:0]  rmask   = w_q[55:48];
   wire        video   = w_q[47];
   wire [31:0] cxy_now = w_q[31:0];

   // The cursor's position, latched at the start of the vertical blank.
   reg signed [15:0] cur_x = -16'sd32, cur_y = -16'sd32;
   always @(posedge clk_pixel)
     if (pix_rst) begin
        cur_x <= -16'sd32; cur_y <= -16'sd32;
     end else if (cx == 0 && cy == 11'(SCREEN_H)) begin
        cur_x <= cxy_now[31:16];
        cur_y <= cxy_now[15:0];
     end

   // Start of frame and start of line, as toggles for ui_clk (fb_scanout's).
   reg vs_tgl = 1'b0, ls_tgl = 1'b0;
   always @(posedge clk_pixel)
     if (pix_rst) begin
        vs_tgl <= 1'b0;
        ls_tgl <= 1'b0;
     end else begin
        if (cx == 0 && cy == 0) vs_tgl <= ~vs_tgl;
        if (cx == 0 && in_y)    ls_tgl <= ~ls_tgl;
     end

   // The VRAM shifter, as cg4_scanout's colour one: `cur' the beat being
   // shown, `nxt' the one after it, aimed two clocks before the line starts.
   reg [127:0] c_cur = '0, c_nxt = '0;
   reg [6:0]   cb  = 7'd0;      // the beat to read next
   reg [3:0]   cp  = 4'd0;      // pixel within the beat
   always @(posedge clk_pixel) begin
      if (pix_rst) begin
         cb <= 7'd0; cp <= 4'd0;
      end else if (px == X0 - 3 && in_y) begin
         cb <= 7'd0;
      end else if (px == X0 - 1 && in_y) begin
         c_cur <= c_nxt;
         cb <= 7'd1; cp <= 4'd0;
      end else if (in_x && in_y) begin
         cp <= cp + 4'd1;
         if (cp == 4'd15) begin c_cur <= c_nxt; cb <= cb + 7'd1; end
      end
   end
   always @(posedge clk_pixel) c_nxt <= cbuf[{rdbuf, cb}];

   // The cursor's rows for this line, read at its start (outside the window,
   // long before the cursor can be reached).
   wire signed [16:0] dy = $signed({6'd0, fb_row}) - 17'(cur_y);
   wire               row_in = (dy >= 0) && (dy < 32);
   reg  [31:0]        row_a = 32'h0, row_b = 32'h0;
   always @(posedge clk_pixel)
     if (cx == 0) begin
        row_a <= row_in ? cur_a[dy[4:0]] : 32'h0;
        row_b <= row_in ? cur_b[dy[4:0]] : 32'h0;
     end

   // The pixel, LEAD clocks ahead of cx.
   wire        [11:0] fbx    = px - 12'(X0);
   wire signed [16:0] dx     = $signed({5'd0, fbx}) - 17'(cur_x);
   wire               col_in = (dx >= 0) && (dx < 32);
   wire        [4:0]  bit_i  = 5'd31 - dx[4:0];
   wire               a      = col_in & row_a[bit_i];
   wire               b      = col_in & row_b[bit_i];
   wire        [7:0]  colour = c_cur[{cp[3:2], ~cp[1:0], 3'b000} +: 8];
   wire        [1:0]  ol     = {b & cmd[1], a & cmd[0]};
   wire               vis    = in_x && in_y && video;

   // Stage 1: the palette's address.  Stage 2: its data.  Stage 3: rgb.
   reg [7:0]  pal_a = 8'h0;
   reg [23:0] pal_q = 24'h0;
   reg [1:0]  ol_1 = 2'd0, ol_2 = 2'd0;
   reg        vis_1 = 1'b0, vis_2 = 1'b0;
   reg [23:0] rgb_q = 24'h0;
   always @(posedge clk_pixel) begin
      pal_a <= colour & rmask;
      pal_q <= pal[pal_a];
      ol_1  <= ol;   vis_1 <= vis;
      ol_2  <= ol_1; vis_2 <= vis_1;
      rgb_q <= !vis_2         ? 24'h000000 :
               (ol_2 == 2'd1) ? ovl1 :
               (ol_2 == 2'd2) ? ovl2 :
               (ol_2 == 2'd3) ? ovl3 :
               !cmd[6]        ? ovl0 : pal_q;
   end
   assign rgb = rgb_q;

   // ======================================================================
   // ui_clk: the fetch, cg4_scanout's with the colour plane alone
   // ======================================================================
   `SUN3_ASYNC_REG reg vs_s1 = 1'b0, vs_s2 = 1'b0;
   `SUN3_ASYNC_REG reg ls_s1 = 1'b0, ls_s2 = 1'b0;
   reg vs_s3 = 1'b0, ls_s3 = 1'b0;
   always @(posedge ui_clk) begin
      vs_s1 <= vs_tgl; vs_s2 <= vs_s1; vs_s3 <= vs_s2;
      ls_s1 <= ls_tgl; ls_s2 <= ls_s1; ls_s3 <= ls_s2;
   end
   wire vs_pulse = vs_s2 ^ vs_s3;
   wire ls_pulse = ls_s2 ^ ls_s3;

   reg [10:0]  row   = 11'd0;
   reg [6:0]   beat  = 7'd0;        // the burst's first beat, within the line
   reg [4:0]   got   = 5'd0;        // beats of the burst back so far
   reg         fetching = 1'b0;

   wire [6:0]  left = 7'(CBEATS) - beat;
   wire [4:0]  len  = (left > 7'(BURST)) ? 5'(BURST) : left[4:0];

   assign c_addr = VRAM_APP_BASE + 28'(row) * 28'(CBEATS * 8) + 28'(beat) * 28'd8;
   assign c_len  = len;
   assign c_req  = fetching;

   wire [6:0] wbeat = beat + 7'(got);

   always @(posedge ui_clk) begin
      if (ui_rst) begin
         row <= 11'd0; beat <= 7'd0; got <= 5'd0; fetching <= 1'b0;
      end else if (vs_pulse) begin
         row <= 11'd0; beat <= 7'd0; got <= 5'd0; fetching <= 1'b1;
      end else if (ls_pulse) begin
         row <= row + 11'd1; beat <= 7'd0; got <= 5'd0;
         fetching <= (row + 11'd1) < 11'(FB_H);
      end else if (fetching && c_done) begin
         if (got == len - 5'd1) begin
            got <= 5'd0;
            if (beat + 7'(len) < 7'(CBEATS)) beat <= beat + 7'(len);
            else begin beat <= 7'd0; fetching <= 1'b0; end   // the line is in
         end else begin
            got <= got + 5'd1;
         end
      end
   end

   always @(posedge ui_clk)
     if (fetching && c_done) cbuf[{row[0], wbeat}] <= c_rdata;

endmodule
