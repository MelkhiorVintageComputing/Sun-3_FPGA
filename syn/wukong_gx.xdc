# The GX (GX=1).  Read by syn/build.tcl only with the knob, after
# wukong_wbfifo.xdc.
#
# The engine runs on MIG's ui_clk, next to the FIFO bridge's Wishbone side
# (sun3_gx.sv), so its registers, VRAM master and the splitter are all one
# clock.  Two things leave it:
# - its video state (palette, overlay, cursor, DAC control, HCMISC) for
#   gx_scanout, into the pixel clock: wukong_hdmi.xdc already makes the
#   pixel clocks asynchronous to everything (RAMs and quasi-static words
#   through two flops);
# - its interrupt, a level, into sun3_fpga's two-flop synchroniser on the
#   CPU clock.  wukong_common.xdc keeps cpu_clk and the MIG clocks in one
#   group (for wukong_wbfifo.xdc's bounds), so without this the level would
#   be timed as a synchronous path between unrelated periods.  Bounded by
#   the CPU clock's period, as the FIFO bridge's pointers are.
set_max_delay -datapath_only -from $mig_clks \
    -to [get_cells -hier -filter {NAME =~ *gxirq_s_reg[0]}] [get_property PERIOD $cpu_clk]
