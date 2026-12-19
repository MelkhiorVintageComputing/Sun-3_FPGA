/*
 * gxprobe: run from the PROM monitor (`g 4000') on a machine built with the
 * GX (GX=1), any PROM.
 *
 * Maps the GX's pages (OBMEM 0xFF000000 + card offset) at VA 0x200000, in
 * place of main memory the monitor does not use, and puts the page map back
 * at the end:
 *
 *   page 0  card 0x200000  DAC
 *   page 1  card 0x300000  FHC (CONFIG at +0), THC (+0x1000)
 *   page 2  card 0x700000  FBC (+0), TEC (+0x1000)
 *   page 3  card 0x100000  nothing: must read 0, writes ignored
 *   page 4+ card 0x800000  VRAM, 8 pages (the first 56 lines)
 *
 * Then, checked through the CPU's view of VRAM, against values worked out
 * from gx-spec (Inputs/doc/SunGX_Analysis) and the engine's own recipes
 * (Inputs/SunGXEngine/tb/cpp/gx_driver.cpp, tests/test_font.cpp):
 *   - FHC CONFIG's ID and revision (0x601), a register written and read back;
 *   - a rectangle fill, its corners and the pixels just outside;
 *   - a BLIT of it, likewise;
 *   - a COLOR1 FONT row (opaque, ROP 0xFC30: foreground for 1, background
 *     for 0);
 *   - a COLOR8 FONT word (four pixels, the first in D31:24);
 *   - STATUS idle at the end.
 * A VRAM read right after starting a command needs no wait: sun3_gx holds it
 * until the engine is idle.
 *
 * Prints each result and "gxprobe PASS" or "gxprobe FAIL".  Prints nothing
 * with a '>' in it: the testbench takes that for the prompt.
 */
#define PMAP	0x10000000
#define PTE	0xE0000000	/* valid, writable, supervisor; type 0 (OBMEM) */
#define VA	0x00200000
#define DAC	(VA + 0x0000)
#define FHC	(VA + 0x2000)
#define THC	(VA + 0x3000)
#define FBC	(VA + 0x4000)
#define TEC	(VA + 0x5000)
#define NUL	(VA + 0x6000)
#define VRAM	(VA + 0x8000)
#define NPAGES	12
#define W	1152

/* FBC registers (gx_regs.h) */
#define MISC	0x004
#define CLIPCHECK 0x008
#define STATUS	0x010
#define DRAWSTATUS 0x014
#define BLITSTATUS 0x018
#define FONT	0x01c
#define X0	0x080
#define Y0	0x084
#define X1	0x090
#define Y1	0x094
#define X2	0x0a0
#define Y2	0x0a4
#define X3	0x0b0
#define Y3	0x0b4
#define RASTEROFFX 0x0c0
#define RASTEROFFY 0x0c4
#define AUTOINCX 0x0d0
#define AUTOINCY 0x0d4
#define CLIPMINX 0x0e0
#define CLIPMINY 0x0e4
#define CLIPMAXX 0x0f0
#define CLIPMAXY 0x0f4
#define FCOLOR	0x100
#define BCOLOR	0x104
#define RASTEROP 0x108
#define PLANEMASK 0x10c
#define PIXELMASK 0x110
#define IRECTABSX 0x900
#define IRECTABSY 0x904
#define BUSY	0x10000000

#define FBCW(r, v)	move.l	#(v),FBC+(r)
#define PIX(x, y)	(VRAM + (y) * W + (x))

	.text
	.globl	_start
_start:
	movem.l	%d2-%d7/%a2-%a6,-(%sp)
	moveq	#3,%d0
	movec	%d0,%dfc
	movec	%d0,%sfc
	clr.l	nfail

	/* Save the page map entries, then map the card. */
	move.l	#PMAP+VA,%a0
	lea	oldpte,%a1
	moveq	#NPAGES-1,%d1
1:	moves.l	(%a0),%d0
	move.l	%d0,(%a1)+
	add.l	#0x2000,%a0
	dbf	%d1,1b

	lea	newpte,%a1
	move.l	#PMAP+VA,%a0
	moveq	#NPAGES-1,%d1
2:	move.l	(%a1)+,%d0
	moves.l	%d0,(%a0)
	add.l	#0x2000,%a0
	dbf	%d1,2b

	/* ---- the card's identity ---- */
	move.l	FHC,%d0
	and.l	#0xfff00000,%d0
	move.l	#0x60100000,%d1
	lea	s_fhc,%a0
	bsr	check

	/* ---- the PROM's set-up, as gx_driver's prom_init and defaults ---- */
	move.l	#0x0bbb,FHC			/* 1152, 68020, test window 11/11 */
	clr.l	TEC+0x000			/* MV_MATRIX */
	clr.l	TEC+0x004			/* CLIPCHECK */
	clr.l	TEC+0x008			/* VDC_MATRIX */
	move.l	#0xffe0ffe0,THC+0x8fc		/* CURSOR_XY: off */
	bsr	idle
	FBCW(MISC, 0x0022B280 & 0x0037FF80)
	FBCW(CLIPCHECK, 0)
	FBCW(RASTEROFFX, 0)
	FBCW(RASTEROFFY, 0)
	FBCW(CLIPMINX, 0)
	FBCW(CLIPMINY, 0)
	FBCW(CLIPMAXX, 1151)
	FBCW(CLIPMAXY, 899)
	FBCW(PLANEMASK, 0xff)
	FBCW(PIXELMASK, 0xffffffff)
	FBCW(STATUS, 0)

	move.l	FBC+CLIPMAXX,%d0
	move.l	#1151,%d1
	lea	s_clip,%a0
	bsr	check

	/* ---- the card's unused offsets: read 0, writes go nowhere ---- */
	move.l	#0x12345678,NUL
	move.l	NUL,%d0
	moveq	#0,%d1
	lea	s_nul,%a0
	bsr	check

	/* ---- clear lines 0-55 from the CPU ---- */
	lea	VRAM,%a0
	move.l	#(NPAGES-4)*0x2000/4-1,%d1
3:	clr.l	(%a0)+
	subq.l	#1,%d1
	bpl	3b

	/* ---- a fill: (10,10)-(41,19), colour 0x5a ---- */
	bsr	idle
	FBCW(RASTEROP, 0xA980FF00)		/* ones, OVERLAP, f ? SET : CLR */
	FBCW(FCOLOR, 0x5a)
	FBCW(IRECTABSY, 10)
	FBCW(IRECTABSX, 10)
	FBCW(IRECTABSY, 19)
	FBCW(IRECTABSX, 41)
	move.l	FBC+DRAWSTATUS,%d0
	lea	t_fill,%a2
	bsr	pixels

	/* ---- a BLIT: 32x10 from (10,10) to (100,25) ---- */
	bsr	idle
	FBCW(RASTEROP, 0xA980CCCC)
	FBCW(FCOLOR, 0xff)
	FBCW(BCOLOR, 0x00)
	FBCW(MISC, 0x00200000 + 0x00020000)	/* INCLUDE, COLOR8 */
	FBCW(X0, 10)
	FBCW(Y0, 10)
	FBCW(X1, 41)
	FBCW(Y1, 19)
	FBCW(X2, 100)
	FBCW(Y2, 25)
	FBCW(X3, 131)
	FBCW(Y3, 34)
	move.l	FBC+BLITSTATUS,%d0
	lea	t_blit,%a2
	bsr	pixels

	/* ---- FONT, COLOR1: 16 pixels of 0xa5a5 at (200,5), opaque ---- */
	/* The four ROPs are chosen per plane by FCOLOR[p], BCOLOR[p] (gx-spec
	 * 4, RASTEROP): SET where both are 1, the glyph bit where only FCOLOR's
	 * is, its inverse where only BCOLOR's is, CLEAR where neither, so a 1
	 * draws FCOLOR and a 0 BCOLOR (gx-spec's 0xFC30, as Linux's).  With
	 * 0xCCCC every plane copies the glyph bit: 0xff and 0x00. */
	bsr	idle
	FBCW(RASTEROP, 0xA980FC30)
	FBCW(FCOLOR, 0xe0)
	FBCW(BCOLOR, 0x0f)
	FBCW(MISC, 2 << 17)
	FBCW(X0, 200)
	FBCW(X1, 215)
	FBCW(Y0, 5)
	FBCW(AUTOINCX, 0)
	FBCW(AUTOINCY, 1)
	FBCW(FONT, 0xa5a50000)
	lea	t_font1,%a2
	bsr	pixels

	/* ---- FONT, COLOR8: one word at (300,6) ---- */
	bsr	idle
	FBCW(RASTEROP, 0xA980CCCC)
	FBCW(MISC, 1 << 17)
	FBCW(X0, 300)
	FBCW(X1, 303)
	FBCW(Y0, 6)
	FBCW(AUTOINCX, 4)
	FBCW(AUTOINCY, 0)
	FBCW(FONT, 0x11223344)
	move.l	PIX(300, 6),%d0
	move.l	#0x11223344,%d1
	lea	s_font8,%a0
	bsr	check

	/* ---- idle at the end ---- */
	bsr	idle
	move.l	FBC+STATUS,%d0
	and.l	#BUSY,%d0
	moveq	#0,%d1
	lea	s_busy,%a0
	bsr	check

	/* The page map back as it was. */
	lea	oldpte,%a1
	move.l	#PMAP+VA,%a0
	moveq	#NPAGES-1,%d1
4:	move.l	(%a1)+,%d0
	moves.l	%d0,(%a0)
	add.l	#0x2000,%a0
	dbf	%d1,4b

	lea	s_pass,%a0
	tst.l	nfail
	beq	5f
	lea	s_fail,%a0
5:	bsr	puts
	movem.l	(%sp)+,%d2-%d7/%a2-%a6
	rts

/* idle: wait for STATUS.BUSY to clear (bounded). */
idle:	move.l	#100000,%d1
6:	move.l	FBC+STATUS,%d0
	and.l	#BUSY,%d0
	beq	7f
	subq.l	#1,%d1
	bne	6b
	lea	s_hung,%a0
	bsr	puts
	addq.l	#1,nfail
7:	rts

/* pixels: a2 = a table of {name, address, want} (long, long, long), ended
 * by a zero name; each pixel is read as a byte and checked. */
pixels:	move.l	(%a2)+,%a0
	tst.l	%a0
	beq	8f
	move.l	(%a2)+,%a3
	moveq	#0,%d0
	move.b	(%a3),%d0
	move.l	(%a2)+,%d1
	bsr	check
	bra	pixels
8:	rts

/* check: print "<name> <d0>", compare with d1, count a failure. */
check:	move.l	%d0,-(%sp)
	bsr	puts
	move.l	(%sp),%d0
	bsr	hex8
	move.l	(%sp)+,%d0
	cmp.l	%d1,%d0
	beq	9f
	addq.l	#1,nfail
	lea	s_bad,%a0
	bsr	puts
	move.l	%d1,%d0
	bsr	hex8
9:	lea	s_nl,%a0
	bra	puts

hex8:	movem.l	%d1/%d3,-(%sp)
	moveq	#7,%d1
	move.l	%d0,%d3
10:	rol.l	#4,%d3
	move.b	%d3,%d0
	and.b	#15,%d0
	add.b	#'0',%d0
	cmp.b	#'9',%d0
	bls	11f
	addq.b	#7,%d0
11:	bsr	putc
	dbf	%d1,10b
	movem.l	(%sp)+,%d1/%d3
	rts

puts:	move.b	(%a0)+,%d0
	beq	12f
	bsr	putc
	bra	puts
12:	rts

putc:	move.l	%a4,-(%sp)
	move.l	%d4,-(%sp)
	move.l	#0xF0000004,%a4
13:	moves.b	(%a4),%d4
	btst	#2,%d4
	beq	13b
	moves.b	%d0,2(%a4)
	move.l	(%sp)+,%d4
	move.l	(%sp)+,%a4
	rts

#define T(name, x, y, want)	.long name, PIX(x, y), want

	.balign	4
newpte:	.long	PTE + 0x7F900, PTE + 0x7F980, PTE + 0x7FB80, PTE + 0x7F880
	.long	PTE + 0x7FC00, PTE + 0x7FC01, PTE + 0x7FC02, PTE + 0x7FC03
	.long	PTE + 0x7FC04, PTE + 0x7FC05, PTE + 0x7FC06, PTE + 0x7FC07

t_fill:	T(p_in00, 10, 10, 0x5a)
	T(p_in11, 41, 19, 0x5a)
	T(p_in01, 41, 10, 0x5a)
	T(p_left, 9, 10, 0)
	T(p_rght, 42, 19, 0)
	T(p_abov, 10, 9, 0)
	T(p_belw, 41, 20, 0)
	.long	0
t_blit:	T(b_in00, 100, 25, 0x5a)
	T(b_in11, 131, 34, 0x5a)
	T(b_left, 99, 25, 0)
	T(b_rght, 132, 34, 0)
	T(b_belw, 131, 35, 0)
	T(b_src, 41, 19, 0x5a)
	.long	0
t_font1: T(f_0, 200, 5, 0xe0)
	T(f_1, 201, 5, 0x0f)
	T(f_5, 205, 5, 0xe0)
	T(f_6, 206, 5, 0x0f)
	T(f_15, 215, 5, 0xe0)
	T(f_16, 216, 5, 0)
	T(f_l, 199, 5, 0)
	T(f_y, 200, 6, 0)
	.long	0

s_fhc:	  .asciz "gxprobe FHC id/rev "
s_clip:	  .asciz "gxprobe CLIPMAXX   "
s_nul:	  .asciz "gxprobe unused     "
s_font8:  .asciz "gxprobe font8      "
s_busy:	  .asciz "gxprobe busy       "
p_in00:	  .asciz "gxprobe fill (10,10)  "
p_in11:	  .asciz "gxprobe fill (41,19)  "
p_in01:	  .asciz "gxprobe fill (41,10)  "
p_left:	  .asciz "gxprobe fill (9,10)   "
p_rght:	  .asciz "gxprobe fill (42,19)  "
p_abov:	  .asciz "gxprobe fill (10,9)   "
p_belw:	  .asciz "gxprobe fill (41,20)  "
b_in00:	  .asciz "gxprobe blit (100,25) "
b_in11:	  .asciz "gxprobe blit (131,34) "
b_left:	  .asciz "gxprobe blit (99,25)  "
b_rght:	  .asciz "gxprobe blit (132,34) "
b_belw:	  .asciz "gxprobe blit (131,35) "
b_src:	  .asciz "gxprobe blit src      "
f_0:	  .asciz "gxprobe font1 (200,5) "
f_1:	  .asciz "gxprobe font1 (201,5) "
f_5:	  .asciz "gxprobe font1 (205,5) "
f_6:	  .asciz "gxprobe font1 (206,5) "
f_15:	  .asciz "gxprobe font1 (215,5) "
f_16:	  .asciz "gxprobe font1 (216,5) "
f_l:	  .asciz "gxprobe font1 (199,5) "
f_y:	  .asciz "gxprobe font1 (200,6) "
s_hung:	  .asciz "gxprobe: engine still busy\r\n"
s_bad:	  .asciz " want "
s_nl:	  .asciz "\r\n"
s_pass:	  .asciz "gxprobe PASS\r\n"
s_fail:	  .asciz "gxprobe FAIL\r\n"

	.data
	.balign	4
nfail:	.long	0
oldpte:	.space	NPAGES * 4
