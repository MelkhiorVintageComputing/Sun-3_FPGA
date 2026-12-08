# The Wukong-Vintage expansion board (boards/Wukong/Wukong-Vintage, which
# replaced Wukong-Sun and is not pin-compatible with it) on a QMTech
# Wukong V3's 40-pin header J12.  Read only with EXP=1 (SUN3_EXPBOARD);
# without it the diag register goes to PMOD J10 (syn/wukong_diag_pmod.xdc).
#
# The V3 brings a different set of bank-13 balls to the same header pins
# (V3 schematic and hardware manual, J12: pin 1 GND, 2 VIN, 3 U14, 4 V14,
# ... 35 U25, 36 U26; 37-38 GND, 39-40 VCCO_13), so the expansion board's
# labels, which name V1 balls, do not apply here: each line gives the header
# pin and the board's net instead.  Bank 13 is 3.3 V.
#
# The board's keyboard and mouse level shifters are SN74LV1T04 inverters
# as a 3/60's 74ALS04 are, so the ports carry the SCC's polarity.  The LEDs
# are lit by a high level (anode to the FPGA through 1k).

# Keyboard and mouse (the second Z8530: channel A keyboard, channel B mouse),
# to the Mini-DIN 8 J2.
set_property -dict {PACKAGE_PIN U14  IOSTANDARD LVCMOS33} [get_ports kbd_tx]   ;# J12.3 KBD_TX   -> U1 -> J2.5
set_property -dict {PACKAGE_PIN U16  IOSTANDARD LVCMOS33} [get_ports kbd_rx]   ;# J12.6 KBD_RX   <- U5 <- J2.6
set_property -dict {PACKAGE_PIN U15  IOSTANDARD LVCMOS33} [get_ports mouse_rx] ;# J12.5 MOUSE_RX <- U3 <- J2.4
set_property -dict {PACKAGE_PIN V14  IOSTANDARD LVCMOS33} [get_ports mouse_tx] ;# J12.4 MOUSE_TX -> U4 -> R25 -> J2.7

# ttyb (the console Z8530's channel B): UART0 of the board's CH342K, to USB.
# The net names are the CH342K's: its TXD0 is what the FPGA receives.  The
# CH342K's core runs on USB power (only its VIO is the Wukong's 3.3 V), so with
# no cable nothing is known to drive TXD0: the pull-up keeps ttyb idle.
set_property -dict {PACKAGE_PIN V24  IOSTANDARD LVCMOS33} [get_ports ttyb_tx]  ;# J12.25 SERIAL0_RXD -> RXD0
set_property -dict {PACKAGE_PIN AA24 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ttyb_rx] ;# J12.23 SERIAL0_TXD <- TXD0

# The CH342K's UART1 is wired too, and unused (a 3/60 has no third serial
# port):
#   J12.19 SERIAL1_TXD <- TXD1: V23, an FPGA input
#   J12.21 SERIAL1_RXD -> RXD1: AB24, an FPGA output

# The Macintosh side of the board, which a Sun-3 has no use for.  No port may
# be put on an <- pin: the board drives it.
#   J12.9  FPGA_HSKi_Clock <- U8 (MAX3232)   V18
#   J12.10 FPGA_HSKo       -> U8             W18
#   J12.11 FPGA_GPin       <- U8             V19
#   J12.12 FPGA_RXD        <- IC1 (MAX3491)  W19
#   J12.13 FPGA_TX_EN      -> IC1            T20  (1k pull-down: driver off)
#   J12.14 FPGA_TXD        -> IC1            U20
#   J12.17 ADB_data       <-> U7 (74CB3T1G125, open drain)  U22

# The Sun's diag register, bit n on LEDn.
set_property -dict {PACKAGE_PIN Y26  IOSTANDARD LVCMOS33} [get_ports {diag_leds0[0]}] ;# J12.32 LED0
set_property -dict {PACKAGE_PIN AA25 IOSTANDARD LVCMOS33} [get_ports {diag_leds0[1]}] ;# J12.30 LED1
set_property -dict {PACKAGE_PIN AC26 IOSTANDARD LVCMOS33} [get_ports {diag_leds0[2]}] ;# J12.28 LED2
set_property -dict {PACKAGE_PIN W24  IOSTANDARD LVCMOS33} [get_ports {diag_leds0[3]}] ;# J12.26 LED3
set_property -dict {PACKAGE_PIN AB25 IOSTANDARD LVCMOS33} [get_ports {diag_leds0[4]}] ;# J12.24 LED4
set_property -dict {PACKAGE_PIN AC24 IOSTANDARD LVCMOS33} [get_ports {diag_leds0[5]}] ;# J12.22 LED5
set_property -dict {PACKAGE_PIN W23  IOSTANDARD LVCMOS33} [get_ports {diag_leds0[6]}] ;# J12.20 LED6
set_property -dict {PACKAGE_PIN V22  IOSTANDARD LVCMOS33} [get_ports {diag_leds0[7]}] ;# J12.18 LED7

# The board's 54 MHz oscillator (X1 through R1) reaches J12.15, W21 =
# IO_L14P_T2_SRCC_13: the P side of a clock-capable pair, so it can drive a
# BUFG or an MMCM with dedicated routing.  Nothing uses it yet; when a clk54
# port exists:
#   set_property -dict {PACKAGE_PIN W21 IOSTANDARD LVCMOS33} [get_ports clk54]
#   create_clock -name clk54 -period 18.519 [get_ports clk54]

# The expansion board's micro-SD slot.  On a V3 the disk is in the board's own
# slot J9 (syn/wukong_sd_v3.xdc); this one would be a second card, which
# nothing drives yet.  Its balls, SPI mode as in wukong_exp_sd_v1.xdc:
#   CLK  J12.34 W26    CMD (MOSI) J12.33 V26    DAT0 (MISO) J12.35 U25
#   DAT3 (/CS) J12.31 W25    DAT1 J12.36 U26    DAT2 J12.29 Y25
