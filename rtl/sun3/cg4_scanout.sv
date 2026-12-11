`timescale 1ns / 1ps

`include "sun3_attr.vh"

//
// The cg4's picture on the board's HDMI output: the 3/60's P4 colour board's
// three planes, read out of DDR3 and mixed as its Bt458 mixes them.  Built
// like fb_scanout.sv (the bw2's), whose comments have the reasoning behind
// the clocking and the raster: VESA 1280x1024@60 with the 1152x900 screen
// centred (64 pixels either side, 62 lines above and below), the border
// black.
//
//   ui_clk     the memory controller's (MIG's ui_clk, mig_arb client 1)
//   clk_pixel  the raster's (108 MHz)
//
// **The planes** (CLAUDE.md, "The cg4"): overlay and enable, a bit a pixel,
// laid out as the bw2 (144 bytes a line); colour, a byte a pixel (1152 bytes
// a line).  The bridges put physical 0xFF000000 + n at DDR3 byte
// 0x0F000000 + n, so the overlay is at byte 0x0F400000, the enable plane at
// 0x0F600000 and colour at 0x0F800000.  Addresses here count MIG's 2-byte
// units, as fb_scanout's.
//
// **The mix**, per pixel, as the Bt458's overlay inputs see the planes:
//     OL0 = enable & command[0]
//     OL1 = overlay & enable & command[1]
// If OL = {OL1, OL0} is not 0 the pixel is overlay colour OL, otherwise
// colour-map entry (colour & read mask), or overlay colour 0 if the
// command's RAM enable (bit 6) is clear (Bt458 datasheet, table 1-4 and 2-1;
// the PROM and SunOS set it).  OL1 gated by the enable plane is the P4
// board's wiring, not the Bt458's, unconfirmed.  So the enable plane chooses
// between the overlay (1) and the colour plane (0): the PROM's console
// (enable all ones, overlay colours 1 white and 3 black) shows the overlay,
// and where software clears the enable plane the colour plane shows,
// whatever the overlay holds.  The whole screen is black while the P4
// register's video bit is off.
//
// **The fetch.**  A line is 90 beats of 16 bytes: 9 of enable, 9 of overlay,
// 72 of colour.  One transaction at a time would take longer than a line
// (about 21 ui_clk each), so the fetch asks mig_arb for bursts of up to
// BURST consecutive beats, which it issues back to back (MIG's user
// interface returns read data in request order).  As in fb_scanout, line
// n+1 is fetched while line n is shown, into the other half of a ping-pong
// buffer; the start of frame fetches line 0.
//
// **Bit and byte order** are the big-endian bus's, as the DDR3 adapters lay
// a line out (word k at [32k +: 32], byte 0 of a word in bits 31:24): pixel p
// of a 1-bit beat is bit {p[6:5], ~p[4:0]}, colour byte b of a beat is bits
// {b[3:2], ~b[1:0], 3'b000} +: 8.
//
// **Timing.**  rgb is for the pixel at cx, as fb_scanout's is: the planes
// are read LEAD clocks ahead (the colour map adds two clocks, the mix one).
//
module cg4_scanout #(
    parameter logic [27:0] OVL_APP_BASE = 28'h7A00000,   // byte 0x0F400000
    parameter logic [27:0] EN_APP_BASE  = 28'h7B00000,   // byte 0x0F600000
    parameter logic [27:0] COL_APP_BASE = 28'h7C00000,   // byte 0x0F800000
    parameter int FB_W     = 1152,
    parameter int FB_H     = 900,
    parameter int SCREEN_W = 1280,
    parameter int SCREEN_H = 1024,
    parameter int BURST    = 18
) (
    // ---- ui_clk: mig_arb client 1 -----------------------------------------
    input  wire         ui_clk,
    input  wire         ui_rst,
    output wire [27:0]  c_addr,         // the burst's first beat
    output wire [4:0]   c_len,          // beats in the burst
    output wire         c_req,          // held, with c_addr and c_len, until its last c_done
    input  wire         c_done,         // one beat, in order
    input  wire [127:0] c_rdata,

    // ---- clk_pixel ----------------------------------------------------------
    input  wire         clk_pixel,
    input  wire         pix_rst,
    input  wire [11:0]  cx,
    input  wire [10:0]  cy,
    output wire [23:0]  rgb,
    output wire         retrace,        // vertical retrace, for the P4 register

    // the Bt458's state (sun3_cg4_regs.sv: CPU clock levels, synchronised here)
    input  wire         video_on,
    input  wire [7:0]   read_mask,
    input  wire [7:0]   command,
    input  wire [23:0]  ovl0, ovl1, ovl2, ovl3,
    // its colour map, read on clk_pixel, the data a clock after the address
    output reg  [7:0]   cm_raddr = 8'h0,
    input  wire [23:0]  cm_rdata
);

   localparam int MBEATS = FB_W / 128;          // 9
   localparam int CBEATS = FB_W / 16;           // 72
   localparam int X0     = (SCREEN_W - FB_W) / 2;
   localparam int Y0     = (SCREEN_H - FB_H) / 2;
   localparam int LEAD   = 3;                   // clocks from the planes to rgb

   // Line buffers, two lines each, indexed {line[0], beat}.
   `SUN3_RAM_BLOCK reg [127:0] cbuf [0:255];    // {1, 7}: 72 of 128 used
   `SUN3_RAM_BLOCK reg [127:0] obuf [0:31];     // {1, 4}: 9 of 16 used
   `SUN3_RAM_BLOCK reg [127:0] ebuf [0:31];

   // ======================================================================
   // clk_pixel
   // ======================================================================
   wire [11:0] px     = cx + 12'(LEAD);         // the pixel being read out now
   wire        in_y   = (cy >= Y0) && (cy < Y0 + FB_H);
   wire        in_x   = (px >= X0) && (px < X0 + FB_W);
   wire [10:0] fb_row = cy - Y0[10:0];
   wire        rdbuf  = fb_row[0];

   assign retrace = (cy >= SCREEN_H);

   // The Bt458's state: quasi-static, two flops each.  A multi-bit value may
   // be torn for a clock while software changes it: a pixel's worth.
   `SUN3_ASYNC_REG reg        von_s1 = 1'b0, von_s2 = 1'b0;
   `SUN3_ASYNC_REG reg [7:0]  rm_s1 = 8'hFF, rm_s2 = 8'hFF;
   `SUN3_ASYNC_REG reg [7:0]  cmd_s1 = 8'h0, cmd_s2 = 8'h0;
   `SUN3_ASYNC_REG reg [23:0] o0_s1 = 24'h0, o0_s2 = 24'h0;
   `SUN3_ASYNC_REG reg [23:0] o1_s1 = 24'h0, o1_s2 = 24'h0;
   `SUN3_ASYNC_REG reg [23:0] o2_s1 = 24'h0, o2_s2 = 24'h0;
   `SUN3_ASYNC_REG reg [23:0] o3_s1 = 24'h0, o3_s2 = 24'h0;
   always @(posedge clk_pixel) begin
      von_s1 <= video_on;  von_s2 <= von_s1;
      rm_s1  <= read_mask; rm_s2  <= rm_s1;
      cmd_s1 <= command;   cmd_s2 <= cmd_s1;
      o0_s1  <= ovl0;      o0_s2  <= o0_s1;
      o1_s1  <= ovl1;      o1_s2  <= o1_s1;
      o2_s1  <= ovl2;      o2_s2  <= o2_s1;
      o3_s1  <= ovl3;      o3_s2  <= o3_s1;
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

   // Three shifters, each as fb_scanout's: `cur' is the beat being shown,
   // `nxt' the one after it, read from the line buffer through its single
   // read port, aimed two clocks before the line starts.
   reg [127:0] c_cur = '0, c_nxt = '0;
   reg [127:0] o_cur = '0, o_nxt = '0;
   reg [127:0] e_cur = '0, e_nxt = '0;
   reg [6:0]   cb  = 7'd0;      // the colour beat to read next
   reg [3:0]   mb  = 4'd0;      // the mono beat to read next
   reg [3:0]   cp  = 4'd0;      // pixel within the colour beat
   reg [6:0]   mp  = 7'd0;      // pixel within the mono beat

   always @(posedge clk_pixel) begin
      if (pix_rst) begin
         cb <= 7'd0; mb <= 4'd0; cp <= 4'd0; mp <= 7'd0;
      end else if (px == X0 - 3 && in_y) begin
         cb <= 7'd0; mb <= 4'd0;
      end else if (px == X0 - 1 && in_y) begin
         c_cur <= c_nxt; o_cur <= o_nxt; e_cur <= e_nxt;
         cb <= 7'd1; mb <= 4'd1; cp <= 4'd0; mp <= 7'd0;
      end else if (in_x && in_y) begin
         cp <= cp + 4'd1;
         mp <= mp + 7'd1;
         if (cp == 4'd15) begin c_cur <= c_nxt; cb <= cb + 7'd1; end
         if (mp == 7'd127) begin
            o_cur <= o_nxt; e_cur <= e_nxt; mb <= mb + 4'd1;
         end
      end
   end

   always @(posedge clk_pixel) begin
      c_nxt <= cbuf[{rdbuf, cb}];
      o_nxt <= obuf[{rdbuf, mb}];
      e_nxt <= ebuf[{rdbuf, mb}];
   end

   // The pixel, LEAD clocks ahead of cx.
   wire [7:0] colour = c_cur[{cp[3:2], ~cp[1:0], 3'b000} +: 8];
   wire       ovl    = o_cur[{mp[6:5], ~mp[4:0]}];
   wire       en     = e_cur[{mp[6:5], ~mp[4:0]}];
   wire [1:0] ol     = {ovl & en & cmd_s2[1], en & cmd_s2[0]};
   wire       vis    = in_x && in_y && von_s2;

   // Stage 1: the colour map's address.  Stage 2: its data.  Stage 3: rgb.
   reg [1:0]  ol_1 = 2'd0, ol_2 = 2'd0;
   reg        vis_1 = 1'b0, vis_2 = 1'b0;
   reg [23:0] rgb_q = 24'h0;
   always @(posedge clk_pixel) begin
      cm_raddr <= colour & rm_s2;
      ol_1  <= ol;   vis_1 <= vis;
      ol_2  <= ol_1; vis_2 <= vis_1;
      rgb_q <= !vis_2         ? 24'h000000 :
               (ol_2 == 2'd1) ? o1_s2 :
               (ol_2 == 2'd2) ? o2_s2 :
               (ol_2 == 2'd3) ? o3_s2 :
               !cmd_s2[6]     ? o0_s2 : cm_rdata;
   end
   assign rgb = rgb_q;

   // ======================================================================
   // ui_clk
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

   // A line's fetch is the enable plane's 9 beats, the overlay's 9, then the
   // colour plane's 72, in bursts of at most BURST, each within one plane.
   typedef enum logic [1:0] { P_EN, P_OVL, P_COL } plane_t;
   plane_t     plane = P_EN;
   reg [10:0]  row   = 11'd0;
   reg [6:0]   beat  = 7'd0;        // the burst's first beat, within the plane's line
   reg [4:0]   got   = 5'd0;        // beats of the burst back so far
   reg         fetching = 1'b0;

   wire [6:0]  pbeats = (plane == P_COL) ? 7'(CBEATS) : 7'(MBEATS);
   wire [6:0]  left   = pbeats - beat;
   wire [4:0]  len    = (left > 7'(BURST)) ? 5'(BURST) : left[4:0];

   wire [27:0] mono_row = 28'(row) * 28'(MBEATS * 8);
   wire [27:0] col_row  = 28'(row) * 28'(CBEATS * 8);
   wire [27:0] base     = (plane == P_EN)  ? EN_APP_BASE  + mono_row :
                          (plane == P_OVL) ? OVL_APP_BASE + mono_row :
                                             COL_APP_BASE + col_row;

   assign c_addr = base + 28'(beat) * 28'd8;
   assign c_len  = len;
   assign c_req  = fetching;

   wire [6:0] wbeat = beat + 7'(got);

   always @(posedge ui_clk) begin
      if (ui_rst) begin
         plane <= P_EN; row <= 11'd0; beat <= 7'd0; got <= 5'd0; fetching <= 1'b0;
      end else if (vs_pulse) begin
         plane <= P_EN; row <= 11'd0; beat <= 7'd0; got <= 5'd0; fetching <= 1'b1;
      end else if (ls_pulse) begin
         plane <= P_EN; row <= row + 11'd1; beat <= 7'd0; got <= 5'd0;
         fetching <= (row + 11'd1) < 11'(FB_H);
      end else if (fetching && c_done) begin
         if (got == len - 5'd1) begin
            // the burst is complete: the next one, the next plane, or done
            got <= 5'd0;
            if (beat + 7'(len) < pbeats) begin
               beat <= beat + 7'(len);
            end else begin
               beat <= 7'd0;
               case (plane)
                 P_EN:    plane <= P_OVL;
                 P_OVL:   plane <= P_COL;
                 default: fetching <= 1'b0;     // the line is in
               endcase
            end
         end else begin
            got <= got + 5'd1;
         end
      end
   end

   always @(posedge ui_clk)
     if (fetching && c_done)
       case (plane)
         P_EN:    ebuf[{row[0], wbeat[3:0]}] <= c_rdata;
         P_OVL:   obuf[{row[0], wbeat[3:0]}] <= c_rdata;
         default: cbuf[{row[0], wbeat}]      <= c_rdata;
       endcase

endmodule
