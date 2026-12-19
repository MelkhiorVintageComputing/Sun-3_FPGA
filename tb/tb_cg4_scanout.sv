`timescale 1ns / 1ps

//
// cg4_scanout, behind the real mig_arb, against a model of the cg4's picture.
//
// The memory is a function of the address (a hash), so every pixel of every
// plane is predictable; the expected picture is computed here from the facts
// (CLAUDE.md, "The cg4"), not from cg4_scanout:
//   * byte A of a plane is in DDR3 at plane base + A, a 32-bit big-endian
//     word at a time (word k of a beat in bits [32k +: 32], its lowest byte
//     in bits 31:24);
//   * overlay and enable: 144 bytes a line, the MSB of a byte the leftmost
//     pixel; colour: 1152 bytes a line, a byte a pixel;
//   * the Bt458: OL0 = enable & command[0], OL1 = overlay & enable &
//     command[1]; OL != 0 is overlay colour OL, else cmap[colour & read mask],
//     or overlay colour 0 with the command's RAM enable (bit 6) clear;
//   * black outside the 1152x900 screen (centred in 1280x1024 at (64, 62))
//     and everywhere while the P4 register's video bit is off.
//
// The MIG model stalls app_rdy at random, returns reads in order after a
// latency, at most one a clock and with random gaps, and client 0 (the CPU)
// reads at random meanwhile, its answers checked, so bursts and the CPU's
// single reads interleave as on the board.
//
// Frames checked: command 0x43 with read mask 0xFF, command 0x73 with read
// mask 0x0F, command 0x40 (no overlay at all), command 0x03 (no colour map),
// then video off.  Also counted:
// 900 x 90 beats a frame, no more.
//
module tb_cg4_scanout;

   localparam int FB_W = 1152, FB_H = 900;
   localparam int SCREEN_W = 1280, SCREEN_H = 1024;
   localparam int FRAME_W  = 1688, FRAME_H = 1066;
   localparam int X0 = 64, Y0 = 62;

   localparam logic [27:0] OVL_BASE = 28'h7A00000;   // MIG units (2 bytes)
   localparam logic [27:0] EN_BASE  = 28'h7B00000;
   localparam logic [27:0] COL_BASE = 28'h7C00000;

   logic ui_clk = 0;    always #6.0    ui_clk    = ~ui_clk;      // 83.33 MHz
   logic clk_pixel = 0; always #4.6243 clk_pixel = ~clk_pixel;   // 108.125 MHz
   logic ui_rst = 1, pix_rst = 1;

   // ------------------------------------------------------------------
   // Memory: word w (32 bits) at MIG unit address a (a beat is 8 units)
   // ------------------------------------------------------------------
   function automatic logic [31:0] mem_word(input logic [27:0] beat_addr, input int w);
      logic [31:0] k;
      begin
         k = {beat_addr[27:3], w[1:0], 5'b0};
         mem_word = (k * 32'h9E3779B1) ^ (k >> 13) ^ 32'h5A5AC3C3;
      end
   endfunction

   function automatic logic [127:0] mem_beat(input logic [27:0] a);
      for (int w = 0; w < 4; w++) mem_beat[32*w +: 32] = mem_word(a, w);
   endfunction

   // Byte n of a plane whose base is `base' (MIG units).
   function automatic logic [7:0] plane_byte(input logic [27:0] base, input int n);
      logic [27:0] beat;
      logic [31:0] word;
      int          k;
      begin
         beat = base + 28'((n / 16) * 8);
         k    = (n % 16) / 4;                         // word within the beat
         word = mem_word(beat, k);
         plane_byte = word[8*(3 - (n % 4)) +: 8];
      end
   endfunction

   // ------------------------------------------------------------------
   // The Bt458's state
   // ------------------------------------------------------------------
   logic        video_on = 1'b1;
   logic [7:0]  read_mask = 8'hFF, command = 8'h43;
   logic [23:0] ovl0 = 24'hFFFF00, ovl1 = 24'hFFFFFF, ovl2 = 24'h00FFFF, ovl3 = 24'h000000;
   logic [23:0] cmap [0:255];
   initial for (int i = 0; i < 256; i++) cmap[i] = 24'((i * 32'h010307) ^ 32'h00A05F);
   wire  [7:0]  cm_raddr;
   logic [23:0] cm_rdata = 0;
   always @(posedge clk_pixel) cm_rdata <= cmap[cm_raddr];

   function automatic logic [23:0] want_pixel(input int x, input int y);
      logic e, o;
      logic [7:0] c, eb, ob;
      logic [1:0] ol;
      begin
         if (!video_on) return 24'h0;
         eb = plane_byte(EN_BASE,  y * 144 + x / 8);
         ob = plane_byte(OVL_BASE, y * 144 + x / 8);
         e  = eb[7 - x % 8];
         o  = ob[7 - x % 8];
         c  = plane_byte(COL_BASE, y * 1152 + x);
         ol = {o & e & command[1], e & command[0]};
         case (ol)
           2'd1: want_pixel = ovl1;
           2'd2: want_pixel = ovl2;
           2'd3: want_pixel = ovl3;
           default: want_pixel = command[6] ? cmap[c & read_mask] : ovl0;
         endcase
      end
   endfunction

   // ------------------------------------------------------------------
   // mig_arb and a MIG user interface
   // ------------------------------------------------------------------
   wire [27:0]  c1_addr;
   wire [4:0]   c1_len;
   wire         c1_req, c1_done;
   wire [127:0] c1_rdata;
   logic [27:0] c0_addr = 0;
   logic        c0_req = 0;
   wire         c0_done;
   wire [127:0] c0_rdata;

   wire [27:0]  app_addr;
   wire [2:0]   app_cmd;
   wire         app_en, app_wdf_wren, app_wdf_end;
   wire [127:0] app_wdf_data;
   wire [15:0]  app_wdf_mask;
   logic        app_rdy = 0;
   logic [127:0] app_rd_data = 0;
   logic        app_rd_data_valid = 0;

   mig_arb arb (
       .ui_clk (ui_clk), .ui_rst (ui_rst), .init_calib_complete (1'b1),
       .c0_addr (c0_addr), .c0_we (1'b0), .c0_wdata ('0), .c0_wmask ('0),
       .c0_req (c0_req), .c0_done (c0_done), .c0_rdata (c0_rdata),
       .c1_addr (c1_addr), .c1_len (c1_len), .c1_req (c1_req), .c1_done (c1_done),
       .c1_rdata (c1_rdata),
       .c2_addr ('0), .c2_we (1'b0), .c2_wdata ('0), .c2_wmask ('0),
       .c2_req (1'b0), .c2_done (), .c2_rdata (),
       .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en), .app_rdy (app_rdy),
       .app_wdf_data (app_wdf_data), .app_wdf_mask (app_wdf_mask),
       .app_wdf_wren (app_wdf_wren), .app_wdf_end (app_wdf_end), .app_wdf_rdy (1'b1),
       .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid)
   );

   localparam int LAT = 20;
   typedef struct { longint t; logic [27:0] a; } rq_t;
   rq_t  rq [$];
   longint tick = 0;
   int   n_cmds = 0;

   always @(posedge ui_clk) begin
      tick <= tick + 1;
      app_rd_data_valid <= 1'b0;
      app_rdy <= ($urandom % 100) < 75;
      if (app_en && app_rdy) begin
         if (app_cmd != 3'b001) $display("FAIL: a write command from a read-only test");
         rq.push_back('{tick + LAT, app_addr});
         n_cmds <= n_cmds + 1;
      end
      if (rq.size() != 0 && rq[0].t <= tick && ($urandom % 100) < 80) begin
         app_rd_data       <= mem_beat(rq[0].a);
         app_rd_data_valid <= 1'b1;
         void'(rq.pop_front());
      end
   end

   // Client 0: a read now and then, its answer checked.
   int c0_reads = 0, c0_bad = 0;
   always @(posedge ui_clk) begin
      if (ui_rst) c0_req <= 1'b0;
      else if (c0_req && c0_done) begin
         if (c0_rdata !== mem_beat(c0_addr)) c0_bad++;
         c0_reads++;
         c0_req <= 1'b0;
      end else if (!c0_req && ($urandom % 100) < 3) begin
         c0_addr <= 28'({$urandom % 28'h100000, 3'b000});
         c0_req  <= 1'b1;
      end
   end

   // ------------------------------------------------------------------
   // The raster and the device
   // ------------------------------------------------------------------
   logic [11:0] cx = 0;
   logic [10:0] cy = 0;
   always @(posedge clk_pixel)
     if (pix_rst) begin cx <= 0; cy <= 0; end
     else if (cx == FRAME_W-1) begin
        cx <= 0;
        cy <= (cy == FRAME_H-1) ? 11'd0 : cy + 11'd1;
     end else cx <= cx + 12'd1;

   wire [23:0] rgb;
   wire        retrace;

   cg4_scanout dut (
       .ui_clk (ui_clk), .ui_rst (ui_rst),
       .c_addr (c1_addr), .c_len (c1_len), .c_req (c1_req), .c_done (c1_done),
       .c_rdata (c1_rdata),
       .clk_pixel (clk_pixel), .pix_rst (pix_rst),
       .cx (cx), .cy (cy), .rgb (rgb), .retrace (retrace),
       .video_on (video_on), .read_mask (read_mask), .command (command),
       .ovl0 (ovl0), .ovl1 (ovl1), .ovl2 (ovl2), .ovl3 (ovl3),
       .cm_raddr (cm_raddr), .cm_rdata (cm_rdata)
   );

   // ------------------------------------------------------------------
   // Checks, one frame at a time
   // ------------------------------------------------------------------
   int bad_pixel = 0, bad_border = 0, checked = 0, n_ovl = 0, n_cmap = 0, bad_retrace = 0;
   int first_bad_x = -1, first_bad_y = -1;
   logic [23:0] first_got, first_want, w;
   bit checking = 0;
   int n_beats = 0;
   int fails = 0;

   always @(posedge ui_clk) if (c1_done) n_beats++;

   always @(posedge clk_pixel) if (checking && cx < SCREEN_W && cy < SCREEN_H) begin
      if (retrace) bad_retrace++;
      if (cx >= X0 && cx < X0 + FB_W && cy >= Y0 && cy < Y0 + FB_H) begin
         // (a plain variable: xsim gives an `automatic' initialiser in an
         // always block its first value only)
         w = want_pixel(int'(cx) - X0, int'(cy) - Y0);
         checked++;
         if (rgb !== w) begin
            if (bad_pixel == 0) begin
               first_bad_x = int'(cx) - X0; first_bad_y = int'(cy) - Y0;
               first_got = rgb; first_want = w;
            end
            bad_pixel++;
         end
      end else if (rgb !== 24'h0) bad_border++;
   end

   task automatic check_frame(input string what);
      begin
         @(negedge clk_pixel);
         wait (cy == FRAME_H - 1);
         wait (cy == 0);
         bad_pixel = 0; bad_border = 0; checked = 0; n_beats = 0; bad_retrace = 0;
         checking = 1;
         wait (cy == SCREEN_H);
         checking = 0;
         if (retrace !== 1'b1) begin
            $display("FAIL: %s: no retrace below line %0d", what, SCREEN_H);
            fails++;
         end
         wait (cy == 0);
         if (checked != FB_W * FB_H) begin
            $display("FAIL: %s: %0d pixels checked", what, checked); fails++;
         end else if (bad_pixel) begin
            $display("FAIL: %s: %0d wrong pixels, first at (%0d,%0d): %06x, want %06x",
                     what, bad_pixel, first_bad_x, first_bad_y, first_got, first_want);
            fails++;
         end else if (bad_border) begin
            $display("FAIL: %s: %0d border pixels not black", what, bad_border); fails++;
         end else if (bad_retrace) begin
            $display("FAIL: %s: retrace during the picture", what); fails++;
         end else if (n_beats != FB_H * 90) begin
            $display("FAIL: %s: %0d beats in the frame, want %0d", what, n_beats, FB_H * 90);
            fails++;
         end else
           $display("ok: %s: %0d pixels, %0d beats", what, checked, n_beats);
      end
   endtask

   // Of the pixels of the model, how many come from each source (so that a
   // pattern which never exercises one cannot pass by accident).
   initial begin
      int src [4];
      src = '{0, 0, 0, 0};
      for (int y = 0; y < FB_H; y += 7)
        for (int x = 0; x < FB_W; x += 3) begin
           automatic logic [7:0] eb = plane_byte(EN_BASE,  y * 144 + x / 8);
           automatic logic [7:0] ob = plane_byte(OVL_BASE, y * 144 + x / 8);
           automatic logic e = eb[7 - x % 8];
           automatic logic o = ob[7 - x % 8];
           src[{o & e, e}]++;
        end
      $display("pattern sample: enable off %0d, enable on with overlay 0 %0d, with overlay 1 %0d",
               src[0], src[1], src[3]);
   end

   initial begin
      $display("=== cg4_scanout behind mig_arb: every pixel of five frames ===");
      repeat (20) @(posedge ui_clk);
      ui_rst = 0;
      repeat (20) @(posedge clk_pixel);
      pix_rst = 0;

      // The first frame primes the line buffers.
      wait (cy == 10);
      command = 8'h43; read_mask = 8'hFF;
      check_frame("command 43, read mask ff");
      command = 8'h73; read_mask = 8'h0F;
      check_frame("command 73, read mask 0f");
      command = 8'h40; read_mask = 8'hFF;
      check_frame("command 40 (overlay off)");
      command = 8'h03;
      check_frame("command 03 (RAM enable off: overlay colour 0)");
      video_on = 1'b0;
      check_frame("video off");

      if (c0_bad) begin
         $display("FAIL: %0d of %0d client-0 reads answered wrong", c0_bad, c0_reads); fails++;
      end else
         $display("ok: %0d client-0 reads interleaved, all right", c0_reads);
      if (c0_reads < 100) begin
         $display("FAIL: only %0d client-0 reads", c0_reads); fails++;
      end
      if (fails == 0) $display("PASS: cg4_scanout");
      $finish;
   end

   initial begin
      #200ms;
      $display("FAIL: timeout");
      $finish;
   end

endmodule
