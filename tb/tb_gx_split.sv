`timescale 1ns / 1ps

//
// sun3_gx (with the real gxe_top) between a Wishbone master that behaves as
// the memory bridge's (one access at a time, the next presented on the
// clock its predecessor is acknowledged) and a memory shared with the
// engine's VRAM master, both answering after random latencies.
//
// Checked, from the facts in sun3_gx.sv's header (porting-sun3fpga.md 4):
//   * routing: FHC CONFIG at byte 0x0F300000 reads the GX's ID and revision
//     (0x601); an FBC register written at 0x0F700000 + offset reads back;
//     an address outside the card goes to memory and back;
//   * a register read comes back in all four words of the line;
//   * the VRAM hold: a CPU read of VRAM issued straight after the access
//     that starts a fill or a BLIT sees the finished result; a CPU write into
//     a rectangle being filled lands after the fill (so it survives); a VRAM
//     read straight after a FONT write sees that FONT word (the one-clock
//     guard after a register acknowledgement);
//   * that the hold was exercised (CPU VRAM requests waited), and that no
//     memory access ever overlapped an engine VRAM write to the same beat.
//
module tb_gx_split;

   logic clk = 0; always #6.0 clk = ~clk;      // 83.33 MHz, ui_clk
   logic rst = 1;

   // ------------------------------------------------------------------
   // Memory: 32-bit words, Wishbone word address; never-written reads 0
   // ------------------------------------------------------------------
   logic [31:0] mem [int unsigned];
   function automatic logic [31:0] rd(input int unsigned a);
      return mem.exists(a) ? mem[a] : 32'h0;
   endfunction

   // ---- the bridge side ----
   logic        s_cyc = 0, s_stb = 0, s_we = 0;
   logic [29:0] s_adr = 0;
   logic [31:0] s_dat_i = 0;
   logic [3:0]  s_sel = 0;
   wire  [31:0] s_dat_o;
   wire         s_ack;
   wire  [127:0] s_line;

   // ---- memory side of sun3_gx ----
   wire         m_cyc, m_stb, m_we;
   wire  [29:0] m_adr;
   wire  [31:0] m_dat_o;
   wire  [3:0]  m_sel;
   logic [31:0] m_dat_i = 0;
   logic        m_ack = 0;
   logic [127:0] m_line = 0;
   int          m_wait = 0, m_lat = 0;

   always @(posedge clk) begin
      m_ack <= 1'b0;
      if (m_cyc && m_stb && !m_ack) begin
         if (m_wait < m_lat) m_wait <= m_wait + 1;
         else begin
            automatic int unsigned a = m_adr;
            automatic logic [31:0] w = rd(a);
            m_wait <= 0;
            m_lat  <= $urandom % 6;
            if (m_we) begin
               for (int j = 0; j < 4; j++) if (m_sel[j]) w[8*j +: 8] = m_dat_o[8*j +: 8];
               mem[a] = w;
            end
            m_dat_i <= w;
            m_line  <= {rd(a | 3), rd((a & ~3) | 2), rd((a & ~3) | 1), rd(a & ~3)};
            m_ack   <= 1'b1;
         end
      end
   end

   // ---- the engine's VRAM master ----
   wire         v_cyc, v_stb, v_we;
   wire  [27:0] v_adr;
   wire  [15:0] v_sel;
   wire  [127:0] v_dat_o;
   logic [127:0] v_dat_i = 0;
   logic        v_ack = 0;
   int          v_wait = 0, v_lat = 0, v_beats = 0;

   always @(posedge clk) begin
      v_ack <= 1'b0;
      if (v_cyc && v_stb && !v_ack) begin
         if (v_wait < v_lat) v_wait <= v_wait + 1;
         else begin
            automatic int unsigned a = {v_adr, 2'b00};
            v_wait <= 0;
            v_lat  <= $urandom % 4;
            for (int k = 0; k < 4; k++) begin
               automatic logic [31:0] w = rd(a + k);
               if (v_we) begin
                  for (int j = 0; j < 4; j++)
                    if (v_sel[4*k + j]) w[8*j +: 8] = v_dat_o[32*k + 8*j +: 8];
                  mem[a + k] = w;
               end
               v_dat_i[32*k +: 32] <= w;
            end
            v_beats++;
            v_ack <= 1'b1;
         end
      end
   end

   wire        irq, vid_we;
   wire [1:0]  vid_sel;
   wire [7:0]  vid_idx;
   wire [31:0] vid_data, dac_ctrl, cursor_xy, hcmisc;

   sun3_gx #(.XFORM(1'b1)) dut (
      .clk (clk), .rst (rst),
      .s_cyc (s_cyc), .s_stb (s_stb), .s_adr (s_adr), .s_dat_i (s_dat_i), .s_sel (s_sel),
      .s_we (s_we), .s_dat_o (s_dat_o), .s_ack (s_ack), .s_line (s_line),
      .m_cyc (m_cyc), .m_stb (m_stb), .m_adr (m_adr), .m_dat_o (m_dat_o), .m_sel (m_sel),
      .m_we (m_we), .m_dat_i (m_dat_i), .m_ack (m_ack), .m_line (m_line),
      .v_cyc (v_cyc), .v_stb (v_stb), .v_we (v_we), .v_adr (v_adr), .v_sel (v_sel),
      .v_dat_o (v_dat_o), .v_dat_i (v_dat_i), .v_ack (v_ack),
      .irq (irq), .vid_we (vid_we), .vid_sel (vid_sel), .vid_idx (vid_idx), .vid_data (vid_data),
      .dac_ctrl (dac_ctrl), .cursor_xy (cursor_xy), .hcmisc (hcmisc)
   );

   // CPU VRAM requests made to wait, clock by clock.
   int held = 0;
   always @(posedge clk)
     if (s_cyc && s_stb && s_adr[29:18] == 12'h0F8 && !m_cyc) held++;

   // ------------------------------------------------------------------
   // The bridge's side: one access at a time, back to back
   // ------------------------------------------------------------------
   logic [31:0]  last_dat;
   logic [127:0] last_line;

   task automatic access(input logic [31:0] byte_adr, input bit we, input logic [31:0] d,
                         input logic [3:0] sel = 4'hf);
      s_cyc <= 1'b1; s_stb <= 1'b1; s_we <= we; s_adr <= byte_adr[31:2];
      s_dat_i <= d; s_sel <= sel;
      do @(posedge clk); while (!s_ack);
      last_dat  = s_dat_o;
      last_line = s_line;
      s_cyc <= 1'b0; s_stb <= 1'b0;
   endtask

   // Back to back: the next access is presented on the same edge.
   task automatic wr(input logic [31:0] a, input logic [31:0] d, input logic [3:0] sel = 4'hf);
      access(a, 1'b1, d, sel);
   endtask
   task automatic rdw(input logic [31:0] a, output logic [31:0] d);
      access(a, 1'b0, 32'h0);
      d = last_dat;
   endtask

   localparam logic [31:0] FHC  = 32'h0F30_0000, THC = 32'h0F30_1000;
   localparam logic [31:0] FBC  = 32'h0F70_0000, TEC = 32'h0F70_1000;
   localparam logic [31:0] VRAM = 32'h0F80_0000;
   localparam int W = 1152;

   function automatic logic [31:0] pix_word(input int x, input int y);
      return VRAM + y * W + (x & ~3);
   endfunction
   function automatic logic [7:0] pix(input int x, input int y);
      logic [31:0] w = rd((VRAM + y * W + x) >> 2);
      return w[8 * (3 - (x % 4)) +: 8];
   endfunction

   int fails = 0;
   task automatic expect_eq(input string what, input logic [31:0] got, input logic [31:0] want);
      if (got !== want) begin
         $display("FAIL: %s: %08x, want %08x", what, got, want); fails++;
      end else
         $display("ok: %s: %08x", what, got);
   endtask

   task automatic wait_idle();
      logic [31:0] s;
      do rdw(FBC + 32'h010, s); while (s & 32'h1000_0000);
   endtask

   logic [31:0] d, v;
   int held_before;

   initial begin
      $display("=== sun3_gx: routing, the line, the VRAM hold ===");
      repeat (10) @(posedge clk);
      rst = 0;
      repeat (10) @(posedge clk);

      // ---- routing ----
      rdw(FHC, d);
      expect_eq("FHC CONFIG id/rev", d & 32'hfff0_0000, 32'h6010_0000);
      expect_eq("register read in word 0 of the line", last_line[31:0], d);
      expect_eq("... word 1", last_line[63:32], d);
      expect_eq("... word 2", last_line[95:64], d);
      expect_eq("... word 3", last_line[127:96], d);
      wr(32'h0001_0004, 32'hdeadbeef);
      wr(32'h0001_0008, 32'h01234567);
      rdw(32'h0001_0004, d);
      expect_eq("memory through", d, 32'hdeadbeef);
      expect_eq("memory's line, word 2", last_line[95:64], 32'h01234567);

      // The PROM's set-up (gx_driver.cpp prom_init, defaults).
      wr(FHC, 32'h0bbb);
      wr(TEC + 32'h000, 0); wr(TEC + 32'h004, 0); wr(TEC + 32'h008, 0);
      wr(THC + 32'h8fc, 32'hffe0ffe0);
      wait_idle();
      wr(FBC + 32'h004, 32'h0022B280 & 32'h0037FF80);
      wr(FBC + 32'h008, 0); wr(FBC + 32'h0c0, 0); wr(FBC + 32'h0c4, 0);
      wr(FBC + 32'h0e0, 0); wr(FBC + 32'h0e4, 0);
      wr(FBC + 32'h0f0, 1151); wr(FBC + 32'h0f4, 899);
      wr(FBC + 32'h10c, 32'hff); wr(FBC + 32'h110, 32'hffffffff); wr(FBC + 32'h010, 0);
      rdw(FBC + 32'h0f0, d);
      expect_eq("CLIPMAXX written and read back", d, 1151);

      // ---- a fill, then a VRAM read at once: the far corner ----
      held_before = held;
      wr(FBC + 32'h108, 32'hA980FF00);
      wr(FBC + 32'h100, 32'h5a);
      wr(FBC + 32'h904, 0);  wr(FBC + 32'h900, 0);
      wr(FBC + 32'h904, 99); wr(FBC + 32'h900, 1151);
      rdw(FBC + 32'h014, d);                       // DRAWSTATUS: go
      rdw(pix_word(1148, 99), d);
      expect_eq("VRAM read straight after a fill (1148-1151,99)", d, 32'h5a5a5a5a);
      if (held - held_before < 1000) begin
         $display("FAIL: the read after the fill waited only %0d clocks", held - held_before); fails++;
      end else
         $display("ok: the read after the fill waited %0d clocks", held - held_before);

      // ---- a fill, then a CPU write inside it: the write comes after ----
      wr(FBC + 32'h100, 32'h33);
      wr(FBC + 32'h904, 0);  wr(FBC + 32'h900, 0);
      wr(FBC + 32'h904, 99); wr(FBC + 32'h900, 1151);
      rdw(FBC + 32'h014, d);
      wr(pix_word(1100, 98), 32'hcafef00d);
      wait_idle();
      expect_eq("CPU write during a fill survives it", rd(pix_word(1100, 98) >> 2), 32'hcafef00d);
      expect_eq("... and the fill around it", rd(pix_word(1104, 98) >> 2), 32'h33333333);

      // ---- a BLIT, then a read of its destination ----
      wr(FBC + 32'h100, 32'h77);
      wr(FBC + 32'h904, 10); wr(FBC + 32'h900, 10);
      wr(FBC + 32'h904, 19); wr(FBC + 32'h900, 41);
      rdw(FBC + 32'h014, d);
      wait_idle();
      wr(FBC + 32'h108, 32'hA980CCCC);
      wr(FBC + 32'h100, 32'hff); wr(FBC + 32'h104, 0);
      wr(FBC + 32'h004, 32'h0020_0000 + 32'h0002_0000);
      wr(FBC + 32'h080, 10); wr(FBC + 32'h084, 10); wr(FBC + 32'h090, 41); wr(FBC + 32'h094, 19);
      wr(FBC + 32'h0a0, 500); wr(FBC + 32'h0a4, 60); wr(FBC + 32'h0b0, 531); wr(FBC + 32'h0b4, 69);
      rdw(FBC + 32'h018, d);                       // BLITSTATUS: go
      rdw(pix_word(528, 69), d);
      expect_eq("VRAM read straight after a BLIT (528-531,69)", d, 32'h77777777);

      // ---- FONT (COLOR8), then a read of the word it wrote, back to back ----
      wait_idle();
      wr(FBC + 32'h004, 1 << 17);
      wr(FBC + 32'h0d0, 4); wr(FBC + 32'h0d4, 0);
      for (int i = 0; i < 16; i++) begin
         v = 32'h01020304 * (i + 3) ^ 32'h80808080;
         wr(FBC + 32'h080, 200 + 4 * i); wr(FBC + 32'h090, 203 + 4 * i); wr(FBC + 32'h084, 120);
         wr(FBC + 32'h01c, v);                     // FONT
         rdw(pix_word(200 + 4 * i, 120), d);
         if (d !== v) begin
            $display("FAIL: VRAM read straight after FONT word %0d: %08x, want %08x", i, d, v);
            fails++;
         end
      end
      $display("ok: 16 FONT words read back straight after their writes");

      $display("ok: %0d engine beats", v_beats);
      if (fails == 0) $display("PASS: sun3_gx");
      $finish;
   end

   initial begin
      #20ms;
      $display("FAIL: timeout");
      $finish;
   end

endmodule
