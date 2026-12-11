`timescale 1ns / 1ps

//
// sun3_video_int: the 3/60's V.INT- as its PALs make it (U1004's V.INTX-,
// U805's SEEN and V.INT-; CLAUDE.md, "The cg4"):
//   * with no P4 board interrupting, one pulse at the start of each vertical
//     blanking (the on-board video's);
//   * once a P4 board has interrupted (V.INTY-), V.INT- follows it alone,
//     the blanking pulses no longer reaching the CPU;
//   * until INIT- (the machine's reset), which brings the pulses back.
//
module tb_video_int;

   logic clk = 0; always #25 clk = ~clk;
   logic init = 1, vblank = 0, v_inty = 0;
   wire  v_int;

   sun3_video_int dut (.CLK (clk), .INIT (init), .VBLANK (vblank), .V_INTY (v_inty), .V_INT (v_int));

   int n_int = 0;
   always @(posedge clk) if (v_int) n_int++;

   int fails = 0;
   task automatic check_eq(input string what, input int got, input int want);
      if (got != want) begin $display("FAIL: %s: %0d, want %0d", what, got, want); fails++; end
      else $display("ok: %s: %0d", what, got);
   endtask

   task automatic frames(input int n);
      repeat (n) begin
         repeat (100) @(posedge clk);
         vblank <= 1;
         repeat (40) @(posedge clk);
         vblank <= 0;
      end
      repeat (5) @(posedge clk);
   endtask

   initial begin
      $display("=== sun3_video_int ===");
      repeat (3) @(posedge clk);
      init <= 0;

      n_int = 0; frames(5);
      check_eq("no P4 interrupt: clocks of V.INT in 5 frames", n_int, 5);

      // The P4 board interrupts for 7 clocks.
      n_int = 0;
      v_inty <= 1; repeat (7) @(posedge clk); v_inty <= 0;
      repeat (3) @(posedge clk);
      check_eq("the P4 interrupt passes", n_int, 7);

      n_int = 0; frames(5);
      check_eq("after it: the blanking pulses are gone", n_int, 0);

      n_int = 0;
      fork
         frames(2);
         begin repeat (110) @(posedge clk); v_inty <= 1; repeat (60) @(posedge clk); v_inty <= 0; end
      join
      check_eq("the P4 interrupt alone, through a blanking", n_int, 60);

      init <= 1; @(posedge clk); init <= 0;
      n_int = 0; frames(3);
      check_eq("after INIT: the pulses again", n_int, 3);

      if (fails == 0) $display("PASS: sun3_video_int");
      $finish;
   end

endmodule
