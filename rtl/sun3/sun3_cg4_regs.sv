`timescale 1ns / 1ps

`include "sun3_attr.vh"

// The cg4's registers: the P4 register and the Brooktree Bt458 RAMDAC of the
// 3/60's P4 colour board (501-1210, "cg4 type B").  Its three planes are
// memory and go through the memory bridge (sun3_fpga.v, MATCH_CG); the
// picture is cg4_scanout.sv's.  CLAUDE.md ("The cg4") has the sources of
// every fact used here; in short:
//
//   0xFF200000  the Bt458: +0 address, +4 colour map, +8 control, +12
//               overlay map (NetBSD btreg.h, cg4reg.h CG4B_OFF_CMAP; the
//               Rev 1.9 PROM maps page 0x7F900)
//   0xFF300000  the P4 register (p4reg.h; the PROM maps page 0x7F980)
//
// **The Bt458 is a byte port, one byte per register access, the most
// significant lane first.**  That is the one rule that fits everything that
// drives it:
//   * the PROM writes the address, control and overlay registers a byte at a
//     time (0xFEF6CF0);
//   * SunOS 4.1.1's retrace handler (cgfourintr_b) loads the colour map a
//     byte -- one component -- at a time;
//   * NetBSD writes 0x04040404 to the address and ~0 to the control register
//     (the same byte four times: harmless), and moves the colour map as
//     longwords, four components each, "packed" (cg4.c), the first in D31:24.
// Here a cycle is one 32-bit port access (DEVICE_8BITS_ON_32BITS_BUS); it is
// played out one enabled lane at a time, D31:24 first, as a 68020 would split
// it for an 8-bit port.
//
// The Bt458 (its datasheet, Inputs/doc/BT458.pdf, 1.3 and 2): the colour map
// and the overlay map take red, green, blue in turn, the entry written (and
// the address advanced) on blue; reads go the same way.  Reading or writing
// the address register restarts at red.  Control registers 4-7 are the read
// mask, blink mask, command and test registers; only D[3:0] of the test
// register are writable.  Its C1:C0 are A3:A2 here.  Not modelled: blinking
// (the command's blink enables and the blink mask: the PROM and SunOS leave
// them off) and the test register's view of the DAC inputs.
//
// **The P4 register** reads the board's type, 0x41 (P4_ID_COLOR8P1 with
// P4_SIZE_1152X900), in bits 31:24 -- the PROM compares that whole byte,
// SunOS's p4probe writes it inverted and expects it back unchanged.  The low
// byte: 0x20 video on (read/write), 0x10 sync (reads 1), 0x08 vertical
// retrace (live), 0x04 interrupt pending (write 1: clear), 0x02 interrupt
// enable.  Pending is set at the start of each vertical retrace while the
// enable is set, and the interrupt (V.INTY-) is pending & enable.
//
// The display side reads a second copy of the colour map in its own clock
// (two RAMs written together: one write and one read port each, which is a
// block RAM) and takes the other state as levels it synchronises itself.
module sun3_cg4_regs (
    input  wire        clk,
    input  wire        rst,            // INIT-

    // ---- the CPU's side, on clk -----------------------------------------
    input  wire        sel_dac,        // a cycle for the Bt458 (a level for the cycle)
    input  wire        sel_p4,         // ... for the P4 register
    input  wire        rw_n,
    input  wire [3:2]  adr,            // which Bt458 register
    input  wire [3:0]  lanes,          // enabled byte lanes: [3] D31:24 .. [0] D7:0
    input  wire [31:0] wdata,
    output reg  [31:0] rdata = 32'h0,
    output reg         ack   = 1'b0,   // one clock
    output wire        irq,            // V.INTY-, active high

    // ---- for the scan-out ----------------------------------------------
    input  wire        retrace,        // vertical retrace, in the scan-out's clock
    output reg         video_on  = 1'b0,
    output reg  [7:0]  read_mask = 8'hFF,
    output reg  [7:0]  command   = 8'h00,
    output reg  [23:0] ovl0 = 24'h0,
    output reg  [23:0] ovl1 = 24'h0,
    output reg  [23:0] ovl2 = 24'h0,
    output reg  [23:0] ovl3 = 24'h0,
    input  wire        cm_clk,
    input  wire [7:0]  cm_raddr,
    output reg  [23:0] cm_rdata = 24'h0
);

   localparam [7:0] P4_TYPE = 8'h41;

   // ---- the Bt458 ------------------------------------------------------
   reg  [7:0]  addr  = 8'h00;
   reg  [1:0]  comp  = 2'd0;            // 0 red, 1 green, 2 blue
   reg  [15:0] held  = 16'h0;           // red and green of the entry being written
   reg  [7:0]  blink = 8'h00;
   reg  [3:0]  test  = 4'h0;

   `SUN3_RAM_BLOCK reg [23:0] cmap    [0:255];   // read by the CPU
   `SUN3_RAM_BLOCK reg [23:0] cmap_px [0:255];   // read by the scan-out
   integer i;
   initial for (i = 0; i < 256; i = i + 1) begin
      cmap[i]    = 24'h0;
      cmap_px[i] = 24'h0;
   end

   reg  [23:0] cm_q = 24'h0;            // cmap[addr], a clock behind addr
   reg         cm_we = 1'b0;
   reg  [7:0]  cm_wa = 8'h0;
   reg  [23:0] cm_wd = 24'h0;

   always @(posedge clk) begin
      if (cm_we) begin
         cmap[cm_wa]    <= cm_wd;
         cmap_px[cm_wa] <= cm_wd;
      end
      cm_q <= cmap[addr];
   end

   always @(posedge cm_clk)
     cm_rdata <= cmap_px[cm_raddr];

   function [7:0] component(input [23:0] rgb, input [1:0] c);
      case (c)
        2'd0:    component = rgb[23:16];
        2'd1:    component = rgb[15:8];
        default: component = rgb[7:0];
      endcase
   endfunction

   wire [23:0] ovl_sel = (addr[1:0] == 2'd0) ? ovl0 :
                         (addr[1:0] == 2'd1) ? ovl1 :
                         (addr[1:0] == 2'd2) ? ovl2 : ovl3;

   // ---- the P4 register -------------------------------------------------
   `SUN3_ASYNC_REG reg [1:0] rt_s = 2'b00;
   reg rt_q = 1'b0;
   always @(posedge clk) begin
      rt_s <= {rt_s[0], retrace};
      rt_q <= rt_s[1];
   end
   wire vtrace    = rt_s[1];
   wire rt_start  = rt_s[1] & ~rt_q;

   reg  pending = 1'b0, inten = 1'b0;
   assign irq = pending & inten;

   wire [31:0] p4_rd = {1'b0, P4_TYPE[6:0], 16'h0000,
                        1'b0, 1'b0, video_on, 1'b1, vtrace, pending, inten, 1'b0};

   // ---- one cycle -------------------------------------------------------
   // A Bt458 cycle steps through its lanes, two clocks a byte (the CPU's copy
   // of the colour map answers a clock after the address moves).  The P4
   // register answers in one.
   reg        busy  = 1'b0;
   reg        sel_q = 1'b0;
   reg        c_rw  = 1'b1;
   reg [3:2]  c_adr = 2'd0;
   reg [3:0]  c_lanes = 4'h0;
   reg [31:0] c_wd  = 32'h0;
   reg [1:0]  lane  = 2'd3;
   reg        phase = 1'b0;

   wire go = (sel_dac | sel_p4) & ~sel_q & ~busy;
   wire [7:0] wbyte = c_wd[{lane, 3'b000} +: 8];

   // The byte a read of this register gives now.
   reg [7:0] rbyte;
   always @* begin
      case (c_adr)
        2'd0: rbyte = addr;
        2'd1: rbyte = component(cm_q, comp);
        2'd2: case (addr)
                8'd4:    rbyte = read_mask;
                8'd5:    rbyte = blink;
                8'd6:    rbyte = command;
                8'd7:    rbyte = {4'h0, test};
                default: rbyte = 8'h00;
              endcase
        default: rbyte = component(ovl_sel, comp);
      endcase
   end

   // After a red or green, or a blue that moves the address.
   wire [1:0] comp_next = (comp == 2'd2) ? 2'd0 : comp + 2'd1;

   always @(posedge clk) begin
      cm_we <= 1'b0;
      ack   <= 1'b0;
      sel_q <= sel_dac | sel_p4;

      if (rst) begin
         busy      <= 1'b0;
         video_on  <= 1'b0;
         pending   <= 1'b0;
         inten     <= 1'b0;
         addr      <= 8'h00;
         comp      <= 2'd0;
         read_mask <= 8'hFF;
         command   <= 8'h00;
         blink     <= 8'h00;
         test      <= 4'h0;
      end else begin
         if (rt_start & inten) pending <= 1'b1;

         if (go && sel_p4) begin
            rdata <= p4_rd;
            if (~rw_n && lanes[0]) begin
               video_on <= wdata[5];
               inten    <= wdata[1];
               if (wdata[2]) pending <= rt_start & wdata[1];
            end
            ack <= 1'b1;
         end else if (go) begin
            busy    <= 1'b1;
            c_rw    <= rw_n;
            c_adr   <= adr;
            c_lanes <= lanes;
            c_wd    <= wdata;
            lane    <= 2'd3;
            phase   <= 1'b0;
            rdata   <= 32'h0;
         end else if (busy) begin
            if (!c_lanes[lane]) begin
               // not this lane: on to the next, or done
               if (lane == 2'd0) begin busy <= 1'b0; ack <= 1'b1; end
               lane <= lane - 2'd1;
            end else if (!phase) begin
               phase <= 1'b1;                    // let cm_q follow addr
            end else begin
               phase <= 1'b0;
               if (c_rw) begin
                  rdata[{lane, 3'b000} +: 8] <= rbyte;
                  if (c_adr == 2'd0) comp <= 2'd0;
                  if (c_adr == 2'd1 || c_adr == 2'd3) begin
                     comp <= comp_next;
                     if (comp == 2'd2) addr <= addr + 8'd1;
                  end
               end else begin
                  case (c_adr)
                    2'd0: begin addr <= wbyte; comp <= 2'd0; end
                    2'd2: case (addr)
                            8'd4: read_mask <= wbyte;
                            8'd5: blink     <= wbyte;
                            8'd6: command   <= wbyte;
                            8'd7: test      <= wbyte[3:0];
                            default: ;
                          endcase
                    default: begin              // colour map (1) or overlay map (3)
                       comp <= comp_next;
                       if (comp == 2'd0) held[15:8] <= wbyte;
                       if (comp == 2'd1) held[7:0]  <= wbyte;
                       if (comp == 2'd2) begin
                          addr <= addr + 8'd1;
                          if (c_adr == 2'd1) begin
                             cm_we <= 1'b1;
                             cm_wa <= addr;
                             cm_wd <= {held, wbyte};
                          end else begin
                             case (addr[1:0])
                               2'd0: ovl0 <= {held, wbyte};
                               2'd1: ovl1 <= {held, wbyte};
                               2'd2: ovl2 <= {held, wbyte};
                               2'd3: ovl3 <= {held, wbyte};
                             endcase
                          end
                       end
                    end
                  endcase
               end
               if (lane == 2'd0) begin busy <= 1'b0; ack <= 1'b1; end
               lane <= lane - 2'd1;
            end
         end
      end
   end

endmodule
