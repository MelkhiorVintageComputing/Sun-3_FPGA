`timescale 1ns / 1ps

// The 3/60's level-4 video interrupt, V.INT-, as its PALs make it.
//
// Two PALs, decoded from their fuse maps (sun3arc.org PALs/Sun3_60/, read
// from a 501-1205-03 board; tools/pal_decode.py), pins as the production
// schematic (Jul87, rev 13) names them:
//
//   VIDEO4, U1004 (1588-01, PAL20R6, sheet 10), the on-board video's:
//       /V.INTX- := /V.VRES- & /V.HRES-
//   a register clocked by V.CLK: low for one pixel clock where the line
//   counter's vertical reset meets a horizontal reset, once a frame, at the
//   start of vertical blanking.  EN.VIDEO (its pin 23) gates only V.BLK-,
//   not this.
//
//   DSACK, U805 (1590-01, PAL16L8, sheet 8A), which also makes the memory
//   DSACKs; its inputs here are V.INTY- (the P4 connector's interrupt,
//   P1/P2 pin 54, sheet 12), V.INTX- and INIT-:
//       /SEEN-  = (/SEEN- & INIT-) | (/V.INTY- & INIT-)      (pin 13, fed back)
//       /V.INT- = (/V.INTY- & /SEEN-) | (SEEN- & /V.INTX-)   (pin 12, to sheet 3)
//
// Active high below.  SEEN is set by the first P4 interrupt and held until
// INIT-, so V.INT follows the on-board pulse until a P4 board (the cg4)
// first interrupts, and the P4 board alone from then on.  The interrupt PAL
// (sun3_irq_priority.v) latches V.INT while EN_IRQ4 is set, until software
// clears it.
//
// What changes here from the PALs: the clocks.  V.INTX is made from VBLANK
// (the board's vertical blanking, already synchronised into CLK): one CLK
// on its rising edge.  SEEN is a register on CLK rather than a combinational
// loop, and V.INTY reaches V.INT directly, so the interrupt that sets it is
// not lost.
module sun3_video_int (
    input  wire CLK,
    input  wire INIT,       // INIT-: the board reset (sys_reset)
    input  wire VBLANK,     // the on-board video's vertical blanking, CLK's domain
    input  wire V_INTY,     // the P4 board's interrupt (0 without one)
    output wire V_INT       // to sun3_irq_priority's level-4 term
);
   reg vblank_q = 1'b0;
   reg seen     = 1'b0;

   always @(posedge CLK) begin
      vblank_q <= VBLANK;
      if (INIT)        seen <= 1'b0;
      else if (V_INTY) seen <= 1'b1;
   end

   wire v_intx = VBLANK & ~vblank_q;

   // SEEN as the PAL feeds it back is (seen | V_INTY), so its first term is
   // V_INTY itself.
   assign V_INT = V_INTY | (~seen & v_intx);

endmodule
