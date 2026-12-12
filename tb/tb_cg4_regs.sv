`timescale 1ns / 1ps

//
// sun3_cg4_regs (the cg4's P4 register and Bt458) driven with what the
// software that uses it actually does (CLAUDE.md, "The cg4"):
//
//   * the Rev 1.9 PROM (0xFEF6CF0): byte writes at +0 (address) and +8
//     (control) for registers 4-7 = ff 00 73 00, then address 0 and twelve
//     byte writes at +12, the overlay colours yellow, white, cyan, black;
//   * SunOS 4.1.1's p4probe: read the P4 register, write it back with bit 0
//     cleared and the ID inverted, read it again: the ID must not change;
//   * NetBSD's cg4: 0x04040404 to the address register (every lane the same
//     byte), colour-map loads and reads as packed longwords, D31:24 first;
//   * SunOS's retrace handler (cgfourintr_b): byte writes, one component each;
//   * the interrupt: pending set at the start of a retrace while enabled,
//     cleared by writing 1 to bit 2, interrupt = pending & enable.
//
// Bus cycles are presented as sun3_fpga presents them: a select level from
// C_S6 until the acknowledge, the lanes of a 32-bit port, a gap between.
//
module tb_cg4_regs;

   logic clk = 0;    always #25 clk = ~clk;       // 20 MHz
   logic pclk = 0;   always #4.6243 pclk = ~pclk;  // the scan-out's
   logic rst = 1;

   logic        sel_dac = 0, sel_p4 = 0, rw_n = 1;
   logic [3:2]  adr = 0;
   logic [3:0]  lanes = 0;
   logic [31:0] wdata = 0;
   wire  [31:0] rdata;
   wire         ack, irq;
   logic        retrace = 0;
   wire         video_on;
   wire [7:0]   read_mask, command;
   wire [23:0]  ovl0, ovl1, ovl2, ovl3, cm_rdata;
   logic [7:0]  cm_raddr = 0;

   sun3_cg4_regs dut (
       .clk (clk), .rst (rst),
       .sel_dac (sel_dac), .sel_p4 (sel_p4), .rw_n (rw_n), .adr (adr),
       .lanes (lanes), .wdata (wdata), .rdata (rdata), .ack (ack), .irq (irq),
       .retrace (retrace), .video_on (video_on), .read_mask (read_mask),
       .command (command), .ovl0 (ovl0), .ovl1 (ovl1), .ovl2 (ovl2), .ovl3 (ovl3),
       .cm_clk (pclk), .cm_raddr (cm_raddr), .cm_rdata (cm_rdata)
   );

   int fails = 0;
   task automatic check_eq(input string what, input logic [63:0] got, input logic [63:0] want);
      if (got !== want) begin
         $display("FAIL: %s: %0h, want %0h", what, got, want);
         fails++;
      end else
        $display("ok: %s = %0h", what, got);
   endtask

   // One bus cycle.  `off' is the byte offset in the device (0-15), `size'
   // 1, 2 or 4 bytes: the lanes are the 68020's for a 32-bit port.
   task automatic cyc(input bit p4, input bit rd, input int off, input int size,
                      input logic [31:0] wd, output logic [31:0] rd_o);
      int n;
      begin
         @(posedge clk);
         adr   <= off[3:2];
         rw_n  <= rd;
         wdata <= wd;
         lanes <= (size == 4) ? 4'b1111 :
                  (size == 2) ? (4'b1100 >> off[1:0]) :
                                (4'b1000 >> off[1:0]);
         if (p4) sel_p4 <= 1; else sel_dac <= 1;
         n = 0;
         do begin @(posedge clk); n++; end while (!ack && n < 50);
         if (n >= 50) begin $display("FAIL: no acknowledge"); fails++; end
         rd_o = rdata;
         sel_p4 <= 0; sel_dac <= 0; rw_n <= 1;
         @(posedge clk);
      end
   endtask

   logic [31:0] d;
   task automatic wb(input int off, input logic [7:0] v);   // byte write to the DAC
      cyc(0, 0, off, 1, {v, v, v, v}, d);
   endtask
   task automatic wl(input int off, input logic [31:0] v);  // longword write to the DAC
      cyc(0, 0, off, 4, v, d);
   endtask
   function automatic logic [7:0] lane_of(input logic [31:0] v, input int off);
      return v[8*(3 - off % 4) +: 8];
   endfunction

   // The colour map's pixel port, for entry i.
   task automatic px_read(input int i, output logic [23:0] v);
      @(posedge pclk) cm_raddr <= i[7:0];
      @(posedge pclk); @(posedge pclk);
      v = cm_rdata;
   endtask

   logic [7:0] prom_ctrl [4] = '{8'hff, 8'h00, 8'h73, 8'h00};
   logic [7:0] prom_omap [12] = '{8'hff, 8'hff, 8'h00,  8'hff, 8'hff, 8'hff,
                                  8'h00, 8'hff, 8'hff,  8'h00, 8'h00, 8'h00};
   logic [23:0] v24;
   logic [31:0] p4a, p4b;

   initial begin
      $display("=== sun3_cg4_regs: the PROM's, SunOS's and NetBSD's accesses ===");
      repeat (5) @(posedge clk);
      rst = 0;
      repeat (2) @(posedge clk);

      // ---- the P4 register ---------------------------------------------
      cyc(1, 1, 0, 4, 0, p4a);
      check_eq("P4 type byte (PROM: 0x41, 1152x900 colour)", p4a[31:24], 8'h41);
      check_eq("P4 low byte at reset (sync)", p4a[7:0], 8'h10);
      // p4probe: write back with bit 0 clear and the ID inverted
      cyc(1, 0, 0, 4, (p4a & ~32'h1) ^ 32'h7F000000, d);
      cyc(1, 1, 0, 4, 0, p4b);
      check_eq("p4probe: the ID survives an inverted write", p4b[31:24], p4a[31:24]);
      // the PROM's "orl #32": video on
      cyc(1, 0, 0, 4, p4b | 32'h20, d);
      check_eq("video on", video_on, 1);

      // ---- the PROM's DAC initialisation --------------------------------
      for (int i = 0; i < 4; i++) begin
         wb(0, 8'(4 + i));
         wb(8, prom_ctrl[i]);
      end
      check_eq("read mask", read_mask, 8'hff);
      check_eq("command",   command,   8'h73);
      wb(0, 0);
      for (int i = 0; i < 12; i++) wb(12, prom_omap[i]);
      check_eq("overlay colour 1 (white)", ovl1, 24'hffffff);
      check_eq("overlay colour 2 (cyan)",  ovl2, 24'h00ffff);
      check_eq("overlay colour 3 (black)", ovl3, 24'h000000);
      check_eq("overlay colour 0 (yellow)", ovl0, 24'hffff00);
      // control register read-back, a byte
      wb(0, 6);
      cyc(0, 1, 8, 1, 0, d);
      check_eq("command read back", lane_of(d, 8), 8'h73);

      // ---- NetBSD: packed longwords --------------------------------------
      // address 4 (written on every lane), then entries 4..7 as three longwords
      wl(0, 32'h04040404);
      wl(4, 32'h11223344);     // 4: 11 22 33, 5: 44 ...
      wl(4, 32'h55667788);     //    5: .. 55 66, 6: 77 88 ..
      wl(4, 32'h99aabbcc);     //    6: .. .. 99, 7: aa bb cc
      check_eq("address after 4 entries", dut.addr, 8'h08);
      px_read(4, v24); check_eq("pixel port, entry 4", v24, 24'h112233);
      px_read(5, v24); check_eq("pixel port, entry 5", v24, 24'h445566);
      px_read(6, v24); check_eq("pixel port, entry 6", v24, 24'h778899);
      px_read(7, v24); check_eq("pixel port, entry 7", v24, 24'haabbcc);
      // read back, packed the same way
      wl(0, 32'h04040404);
      cyc(0, 1, 4, 4, 0, d); check_eq("packed read 1", d, 32'h11223344);
      cyc(0, 1, 4, 4, 0, d); check_eq("packed read 2", d, 32'h55667788);
      cyc(0, 1, 4, 4, 0, d); check_eq("packed read 3", d, 32'h99aabbcc);

      // ---- SunOS's retrace handler: byte writes --------------------------
      wb(0, 8'd200);
      wb(4, 8'h0a); wb(4, 8'h0b); wb(4, 8'h0c);
      wb(4, 8'h1a); wb(4, 8'h1b);
      // a write to the address register in the middle restarts at red
      wb(0, 8'd202);
      wb(4, 8'h2a); wb(4, 8'h2b); wb(4, 8'h2c);
      px_read(200, v24); check_eq("byte-loaded entry 200", v24, 24'h0a0b0c);
      px_read(202, v24); check_eq("entry 202, after an address write", v24, 24'h2a2b2c);
      px_read(201, v24); check_eq("entry 201 untouched (unfinished)", v24, 24'h000000);
      // a READ of the address register restarts at red too (datasheet 1.3)
      wb(0, 8'd210);
      wb(4, 8'h3a);
      cyc(0, 1, 0, 1, 0, d); check_eq("address read back", lane_of(d, 0), 8'd210);
      wb(4, 8'h4a); wb(4, 8'h4b); wb(4, 8'h4c);
      px_read(210, v24); check_eq("entry 210, after an address read", v24, 24'h4a4b4c);
      // the test register keeps D[3:0] only
      wb(0, 7); wb(8, 8'hf5);
      cyc(0, 1, 8, 1, 0, d); check_eq("test register", lane_of(d, 8), 8'h05);
      wb(0, 8'd200);
      cyc(0, 1, 4, 1, 0, d); check_eq("byte read red",   lane_of(d, 4), 8'h0a);
      cyc(0, 1, 4, 1, 0, d); check_eq("byte read green", lane_of(d, 4), 8'h0b);
      cyc(0, 1, 4, 1, 0, d); check_eq("byte read blue",  lane_of(d, 4), 8'h0c);
      check_eq("address after one entry read", dut.addr, 8'd201);
      // overlay map, read back
      wb(0, 8'd2);
      cyc(0, 1, 12, 1, 0, d); check_eq("overlay 2 red", lane_of(d, 12), 8'h00);
      cyc(0, 1, 12, 1, 0, d); check_eq("overlay 2 green", lane_of(d, 12), 8'hff);

      // ---- the interrupt -------------------------------------------------
      @(posedge pclk) retrace <= 1; repeat (20) @(posedge clk); @(posedge pclk) retrace <= 0;
      repeat (5) @(posedge clk);
      cyc(1, 1, 0, 4, 0, d);
      check_eq("no pending while disabled", {irq, d[2]}, 2'b00);
      cyc(1, 0, 0, 4, 32'h22, d);                     // video, interrupt enable
      @(posedge pclk) retrace <= 1;
      repeat (5) @(posedge clk);
      cyc(1, 1, 0, 4, 0, d);
      check_eq("retrace bit during the retrace", d[3], 1);
      check_eq("pending and irq at the retrace", {irq, d[2]}, 2'b11);
      cyc(1, 0, 0, 4, 32'h26, d);                     // write 1 to pending: clear
      cyc(1, 1, 0, 4, 0, d);
      check_eq("cleared, retrace still on", {irq, d[2]}, 2'b00);
      @(posedge pclk) retrace <= 0;
      repeat (5) @(posedge clk);
      @(posedge pclk) retrace <= 1;
      repeat (5) @(posedge clk);
      check_eq("the next retrace sets it again", irq, 1);
      // SunOS's cgfourpoll when nothing is pending: P4 &= ~2
      cyc(1, 0, 0, 4, 32'h20, d);
      check_eq("disabled: no interrupt", irq, 0);
      cyc(1, 1, 0, 4, 0, d);
      check_eq("disabled: pending stays until cleared", d[2], 1);
      cyc(1, 0, 0, 4, 32'h24, d);
      cyc(1, 1, 0, 4, 0, d);
      check_eq("cleared", d[2], 0);
      @(posedge pclk) retrace <= 0;

      if (fails == 0) $display("PASS: sun3_cg4_regs");
      else $display("FAIL: %0d checks", fails);
      $finish;
   end

endmodule
