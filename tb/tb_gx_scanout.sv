`timescale 1ns / 1ps

//
// gx_scanout, behind the real three-client mig_arb, against a model of the
// GX's picture.
//
// VRAM is a function of the address (a hash), so every pixel is
// predictable.  The expected picture is computed here from the facts
// (Inputs/SunGXEngine/doc/porting-sun3fpga.md 6.3, doc/interface.md 1.2),
// not from gx_scanout:
//   * pixel (x, y) is VRAM byte y * 1152 + x, at DDR3 byte 0x0F800000; a
//     32-bit big-endian word at a time, word k of a beat in bits [32k +: 32],
//     its lowest byte in bits 31:24 (the bridges' order);
//   * the cursor is 32x32, its top-left corner at CURSOR_XY (X 31:16, Y 15:0,
//     signed) as it was at the start of the last vertical blank; row r is
//     cursor plane A's (vid_sel 2) or B's (3) word r, bit 31 its leftmost
//     pixel;
//   * OL = {B & command[1], A & command[0]}; OL != 0 is overlay colour OL,
//     else palette[P & read mask], or overlay colour 0 with the command's RAM
//     enable (bit 6) clear;
//   * black outside the 1152x900 screen (centred in 1280x1024 at (64, 62))
//     and everywhere while HCMISC.VIDEO (bit 10) is clear.
//
// The palette, overlay colours and cursor planes reach gx_scanout as vid_*
// events (one a clock, in ui_clk), as gxe_top makes them.
//
// The MIG model stalls app_rdy and app_wdf_rdy at random and returns reads
// in order after a latency.  Meanwhile client 0 (the CPU) reads and client 2
// (the engine) reads and writes with byte masks, outside VRAM, all checked
// against a shadow of memory, so the scan-out's bursts interleave with both.
//
// Frames checked, each also for 900 x 72 beats and no more:
//   command 0x43, read mask 0xff, the cursor at (100, 50);
//   command 0x73, read mask 0x0f, the cursor at (-10, -5) (clipped top left),
//     CURSOR_XY rewritten in the middle of the frame (must not move it);
//   command 0x40 (cursor off), the cursor at (1140, 890) (clipped);
//   command 0x03 (RAM enable off), the cursor at (1130, 3);
//   video off.
//
module tb_gx_scanout;

   localparam int FB_W = 1152, FB_H = 900;
   localparam int SCREEN_W = 1280, SCREEN_H = 1024;
   localparam int FRAME_W  = 1688, FRAME_H = 1066;
   localparam int X0 = 64, Y0 = 62;

   localparam logic [27:0] VRAM_BASE = 28'h7C00000;   // MIG units (2 bytes)

   logic ui_clk = 0;    always #6.0    ui_clk    = ~ui_clk;      // 83.33 MHz
   logic clk_pixel = 0; always #4.6243 clk_pixel = ~clk_pixel;   // 108.125 MHz
   logic ui_rst = 1, pix_rst = 1;

   // ------------------------------------------------------------------
   // Memory: a hash, overlaid with what client 2 has written
   // ------------------------------------------------------------------
   function automatic logic [31:0] hash_word(input logic [27:0] beat_addr, input int w);
      logic [31:0] k;
      begin
         k = {beat_addr[27:3], w[1:0], 5'b0};
         hash_word = (k * 32'h9E3779B1) ^ (k >> 13) ^ 32'h5A5AC3C3;
      end
   endfunction

   logic [127:0] written [logic [27:0]];

   function automatic logic [127:0] mem_beat(input logic [27:0] a);
      logic [27:0] b = {a[27:3], 3'b000};
      if (written.exists(b)) return written[b];
      for (int w = 0; w < 4; w++) mem_beat[32*w +: 32] = hash_word(b, w);
   endfunction

   // VRAM byte n (VRAM is never written here).
   function automatic logic [7:0] vram_byte(input int n);
      logic [27:0] beat;
      logic [31:0] word;
      begin
         beat = VRAM_BASE + 28'((n / 16) * 8);
         word = hash_word(beat, (n % 16) / 4);
         vram_byte = word[8*(3 - (n % 4)) +: 8];
      end
   endfunction

   // ------------------------------------------------------------------
   // The engine's video state, as gxe_top announces it
   // ------------------------------------------------------------------
   logic        vid_we = 0;
   logic [1:0]  vid_sel = 0;
   logic [7:0]  vid_idx = 0;
   logic [31:0] vid_data = 0;
   logic [7:0]  command = 8'h43, read_mask = 8'hff;
   logic        video = 1'b1;
   logic [31:0] cursor_xy = 32'hffe0ffe0;
   wire  [31:0] dac_ctrl = {8'h00, command, 8'h00, read_mask};
   wire  [31:0] hcmisc   = {21'h0, video, 10'h09f};

   // What the model believes.
   logic [23:0] pal [0:255];
   logic [23:0] ovl [0:3];
   logic [31:0] cur_a [0:31], cur_b [0:31];
   logic signed [15:0] cur_x = -32, cur_y = -32;   // as latched at the last vblank

   task automatic vid(input logic [1:0] sel, input logic [7:0] idx, input logic [31:0] data);
      @(posedge ui_clk);
      vid_we <= 1'b1; vid_sel <= sel; vid_idx <= idx; vid_data <= data;
      @(posedge ui_clk);
      vid_we <= 1'b0;
   endtask

   task automatic load_state(input int seed);
      for (int i = 0; i < 256; i++) begin
         pal[i] = 24'((i * 32'h010307 + seed * 32'h0B0D11) ^ 32'h00A05F);
         vid(2'd0, 8'(i), {8'h0, pal[i]});
      end
      for (int i = 0; i < 4; i++) begin
         ovl[i] = 24'(32'h00FF0000 >> (i * 4)) ^ 24'(seed);
         vid(2'd1, 8'(i), {8'h0, ovl[i]});
      end
      for (int r = 0; r < 32; r++) begin
         cur_a[r] = 32'h80000001 | (32'hF0F0F0F0 >> (r % 8)) ^ (32'(seed) << r);
         cur_b[r] = (32'h00FFFF00 ^ (32'h11111111 << (r % 4))) | (r == 0 ? 32'hC0000003 : 0);
         vid(2'd2, 8'(r), cur_a[r]);
         vid(2'd3, 8'(r), cur_b[r]);
      end
   endtask

   function automatic logic [23:0] want_pixel(input int x, input int y);
      int dx, dy;
      logic a, b;
      logic [7:0] p;
      logic [1:0] ol;
      begin
         if (!video) return 24'h0;
         p  = vram_byte(y * FB_W + x);
         dx = x - int'(cur_x);
         dy = y - int'(cur_y);
         a  = 1'b0; b = 1'b0;
         if (dx >= 0 && dx < 32 && dy >= 0 && dy < 32) begin
            a = cur_a[dy][31 - dx];
            b = cur_b[dy][31 - dx];
         end
         ol = {b & command[1], a & command[0]};
         if (ol != 0) return ovl[ol];
         return command[6] ? pal[p & read_mask] : ovl[0];
      end
   endfunction

   // ------------------------------------------------------------------
   // mig_arb and a MIG user interface
   // ------------------------------------------------------------------
   wire [27:0]  c1_addr;
   wire [4:0]   c1_len;
   wire         c1_req, c1_done;
   wire [127:0] c1_rdata;
   logic [27:0] c0_addr = 0, c2_addr = 0;
   logic        c0_req = 0, c2_req = 0, c2_we = 0;
   logic [127:0] c2_wdata = 0;
   logic [15:0] c2_wmask = '1;
   wire         c0_done, c2_done;
   wire [127:0] c0_rdata, c2_rdata;

   wire [27:0]  app_addr;
   wire [2:0]   app_cmd;
   wire         app_en, app_wdf_wren, app_wdf_end;
   wire [127:0] app_wdf_data;
   wire [15:0]  app_wdf_mask;
   logic        app_rdy = 0, app_wdf_rdy = 0;
   logic [127:0] app_rd_data = 0;
   logic        app_rd_data_valid = 0;

   mig_arb arb (
       .ui_clk (ui_clk), .ui_rst (ui_rst), .init_calib_complete (1'b1),
       .c0_addr (c0_addr), .c0_we (1'b0), .c0_wdata ('0), .c0_wmask ('1),
       .c0_req (c0_req), .c0_done (c0_done), .c0_rdata (c0_rdata),
       .c1_addr (c1_addr), .c1_len (c1_len), .c1_req (c1_req), .c1_done (c1_done),
       .c1_rdata (c1_rdata),
       .c2_addr (c2_addr), .c2_we (c2_we), .c2_wdata (c2_wdata), .c2_wmask (c2_wmask),
       .c2_req (c2_req), .c2_done (c2_done), .c2_rdata (c2_rdata),
       .app_addr (app_addr), .app_cmd (app_cmd), .app_en (app_en), .app_rdy (app_rdy),
       .app_wdf_data (app_wdf_data), .app_wdf_mask (app_wdf_mask),
       .app_wdf_wren (app_wdf_wren), .app_wdf_end (app_wdf_end), .app_wdf_rdy (app_wdf_rdy),
       .app_rd_data (app_rd_data), .app_rd_data_valid (app_rd_data_valid)
   );

   // Reads take their data when the command is accepted (MIG keeps its
   // commands in order); a write is applied once both its command and its
   // data are in.
   localparam int LAT = 20;
   typedef struct { longint t; logic [127:0] d; } rq_t;
   rq_t  rq [$];
   logic [27:0]  wq_a [$];
   logic [127:0] wq_d [$];
   logic [15:0]  wq_m [$];
   longint tick = 0;
   int   n_wr_cmds = 0, n_vram_wr = 0;

   always @(posedge ui_clk) begin
      tick <= tick + 1;
      app_rd_data_valid <= 1'b0;
      app_rdy     <= ($urandom % 100) < 75;
      app_wdf_rdy <= ($urandom % 100) < 75;
      if (app_wdf_wren && app_wdf_rdy) begin
         wq_d.push_back(app_wdf_data);
         wq_m.push_back(app_wdf_mask);
      end
      if (app_en && app_rdy) begin
         if (app_cmd == 3'b001) rq.push_back('{tick + LAT, mem_beat(app_addr)});
         else begin
            wq_a.push_back(app_addr);
            n_wr_cmds++;
         end
      end
      if (wq_a.size() != 0 && wq_d.size() != 0) begin
         automatic logic [27:0]  a = {wq_a[0][27:3], 3'b000};
         automatic logic [127:0] v = mem_beat(a);
         for (int j = 0; j < 16; j++)
           if (!wq_m[0][j]) v[8*j +: 8] = wq_d[0][8*j +: 8];
         if (a >= VRAM_BASE && a < VRAM_BASE + 28'h80000) n_vram_wr++;
         written[a] = v;
         void'(wq_a.pop_front()); void'(wq_d.pop_front()); void'(wq_m.pop_front());
      end
      if (rq.size() != 0 && rq[0].t <= tick && ($urandom % 100) < 80) begin
         app_rd_data       <= rq[0].d;
         app_rd_data_valid <= 1'b1;
         void'(rq.pop_front());
      end
   end

   // A shadow of what clients 0 and 2 have made of memory, for their reads.
   logic [127:0] shadow [logic [27:0]];
   function automatic logic [127:0] shadow_beat(input logic [27:0] a);
      logic [27:0] b = {a[27:3], 3'b000};
      if (shadow.exists(b)) return shadow[b];
      for (int w = 0; w < 4; w++) shadow_beat[32*w +: 32] = hash_word(b, w);
   endfunction

   // Clients 0 and 2 stay within a small range so they hit each other's beats.
   function automatic logic [27:0] rnd_addr();
      return 28'({$urandom % 28'h400, 3'b000});
   endfunction

   int c0_reads = 0, c0_bad = 0, c2_reads = 0, c2_writes = 0, c2_bad = 0;
   always @(posedge ui_clk) begin
      if (ui_rst) c0_req <= 1'b0;
      else if (c0_req && c0_done) begin
         if (c0_rdata !== shadow_beat(c0_addr)) c0_bad++;
         c0_reads++;
         c0_req <= 1'b0;
      end else if (!c0_req && ($urandom % 100) < 3) begin
         c0_addr <= rnd_addr();
         c0_req  <= 1'b1;
      end
   end
   always @(posedge ui_clk) begin
      if (ui_rst) c2_req <= 1'b0;
      else if (c2_req && c2_done) begin
         if (c2_we) begin
            automatic logic [127:0] v = shadow_beat(c2_addr);
            for (int j = 0; j < 16; j++)
              if (!c2_wmask[j]) v[8*j +: 8] = c2_wdata[8*j +: 8];
            shadow[{c2_addr[27:3], 3'b000}] = v;
            c2_writes++;
         end else begin
            if (c2_rdata !== shadow_beat(c2_addr)) c2_bad++;
            c2_reads++;
         end
         c2_req <= 1'b0;
      end else if (!c2_req && ($urandom % 100) < 8) begin
         c2_addr  <= rnd_addr();
         c2_we    <= $urandom % 2;
         c2_wdata <= {$urandom, $urandom, $urandom, $urandom};
         c2_wmask <= 16'($urandom);
         c2_req   <= 1'b1;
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

   // The model's cursor latch: the start of the vertical blank.
   always @(posedge clk_pixel)
     if (!pix_rst && cx == 0 && cy == SCREEN_H) begin
        cur_x <= cursor_xy[31:16];
        cur_y <= cursor_xy[15:0];
     end

   wire [23:0] rgb;

   gx_scanout dut (
       .ui_clk (ui_clk), .ui_rst (ui_rst),
       .c_addr (c1_addr), .c_len (c1_len), .c_req (c1_req), .c_done (c1_done),
       .c_rdata (c1_rdata),
       .vid_we (vid_we), .vid_sel (vid_sel), .vid_idx (vid_idx), .vid_data (vid_data),
       .dac_ctrl (dac_ctrl), .cursor_xy (cursor_xy), .hcmisc (hcmisc),
       .clk_pixel (clk_pixel), .pix_rst (pix_rst),
       .cx (cx), .cy (cy), .rgb (rgb)
   );

   // ------------------------------------------------------------------
   // Checks, one frame at a time
   // ------------------------------------------------------------------
   int bad_pixel = 0, bad_border = 0, checked = 0, n_cursor = 0;
   int first_bad_x = -1, first_bad_y = -1;
   logic [23:0] first_got, first_want, w;
   bit checking = 0;
   int n_beats = 0;
   int fails = 0;
   int fx, fy, cdx, cdy;

   always @(posedge ui_clk) if (c1_done) n_beats++;

   always @(posedge clk_pixel) if (checking && cx < SCREEN_W && cy < SCREEN_H) begin
      if (cx >= X0 && cx < X0 + FB_W && cy >= Y0 && cy < Y0 + FB_H) begin
         // (plain variables: xsim gives an `automatic' initialiser in an
         // always block its first value only)
         fx = int'(cx) - X0; fy = int'(cy) - Y0;
         w = want_pixel(fx, fy);
         checked++;
         cdx = fx - int'(cur_x); cdy = fy - int'(cur_y);
         if (cdx >= 0 && cdx < 32 && cdy >= 0 && cdy < 32) n_cursor++;
         if (rgb !== w) begin
            if (bad_pixel == 0) begin
               first_bad_x = fx; first_bad_y = fy;
               first_got = rgb; first_want = w;
            end
            bad_pixel++;
         end
      end else if (rgb !== 24'h0) bad_border++;
   end

   task automatic check_frame(input string what, input int want_cursor,
                              input bit move_mid = 0, input logic [31:0] mid_xy = 0);
      begin
         @(negedge clk_pixel);
         wait (cy == FRAME_H - 1);
         wait (cy == 0);
         bad_pixel = 0; bad_border = 0; checked = 0; n_beats = 0; n_cursor = 0;
         checking = 1;
         if (move_mid) begin
            wait (cy == 450);
            cursor_xy = mid_xy;       // for the next frame, not this one
         end
         wait (cy == SCREEN_H);
         checking = 0;
         wait (cy == 0);
         if (checked != FB_W * FB_H) begin
            $display("FAIL: %s: %0d pixels checked", what, checked); fails++;
         end else if (bad_pixel) begin
            $display("FAIL: %s: %0d wrong pixels, first at (%0d,%0d): %06x, want %06x",
                     what, bad_pixel, first_bad_x, first_bad_y, first_got, first_want);
            fails++;
         end else if (bad_border) begin
            $display("FAIL: %s: %0d border pixels not black", what, bad_border); fails++;
         end else if (n_beats != FB_H * 72) begin
            $display("FAIL: %s: %0d beats in the frame, want %0d", what, n_beats, FB_H * 72);
            fails++;
         end else if (n_cursor != want_cursor) begin
            $display("FAIL: %s: the cursor covered %0d pixels, want %0d", what, n_cursor, want_cursor);
            fails++;
         end else
           $display("ok: %s: %0d pixels (%0d under the cursor), %0d beats", what, checked,
                    n_cursor, n_beats);
      end
   endtask

   // Set the next frame's cursor: it is latched at the coming vblank, which
   // check_frame lets go by before the frame it checks.
   task automatic cursor_at(input int x, input int y);
      cursor_xy = {16'(x), 16'(y)};
   endtask

   initial begin
      $display("=== gx_scanout behind the three-client mig_arb: every pixel of five frames ===");
      repeat (20) @(posedge ui_clk);
      ui_rst = 0;
      load_state(0);
      repeat (20) @(posedge clk_pixel);
      pix_rst = 0;

      // The first frame primes the line buffers.
      wait (cy == 10);
      command = 8'h43; read_mask = 8'hff; cursor_at(100, 50);
      check_frame("command 43, read mask ff, cursor (100,50)", 1024);
      load_state(7);
      command = 8'h73; read_mask = 8'h0f; cursor_at(-10, -5);
      check_frame("command 73, read mask 0f, cursor (-10,-5), moved mid-frame", 22 * 27, 1,
                  {16'd600, 16'd400});
      // The mid-frame move takes effect now: check it lands where it was put.
      command = 8'h40; read_mask = 8'hff;
      check_frame("command 40 (cursor off), cursor (600,400)", 1024);
      cursor_at(1140, 890);
      check_frame("command 40, cursor (1140,890) clipped", 12 * 10);
      command = 8'h03; cursor_at(1130, 3);
      check_frame("command 03 (RAM enable off), cursor (1130,3)", 22 * 32);
      video = 1'b0;
      check_frame("video off", 22 * 32);

      if (c0_bad || c2_bad) begin
         $display("FAIL: wrong reads: client 0 %0d of %0d, client 2 %0d of %0d",
                  c0_bad, c0_reads, c2_bad, c2_reads);
         fails++;
      end else
         $display("ok: interleaved: client 0 %0d reads, client 2 %0d reads and %0d masked writes, all right",
                  c0_reads, c2_reads, c2_writes);
      if (c0_reads < 100 || c2_reads < 100 || c2_writes < 100) begin
         $display("FAIL: too little traffic from clients 0 and 2"); fails++;
      end
      if (n_vram_wr) begin
         $display("FAIL: %0d writes landed in VRAM", n_vram_wr); fails++;
      end
      if (fails == 0) $display("PASS: gx_scanout");
      $finish;
   end

   initial begin
      #250ms;
      $display("FAIL: timeout");
      $finish;
   end

endmodule
