/*
 * splitprobe: run from the PROM monitor (`g 4000').  SunOS 4.1.1 panicked
 * on the board running XGL's demos ("Bus error", format $B, stacked SR
 * 0x2000 with a user PC, fault at a page boundary, a2 two bytes below it):
 * a user `move.l' straddling two pages whose second half faulted, stacked
 * as if from supervisor mode.  This reproduces the shape of it.
 *
 *   user code, CODE_PG:  move.l #0x11223344,%d1
 *                        move.l #SPLIT,%a0       (SPLIT = PG_B - 2)
 *                        move.l %d1,(%a0)
 *                        trap #0
 *
 * Two scenarios: 1, both PG_A and PG_B write-protected (two faults); 2,
 * PG_B only (one fault).  The handler makes the faulting page writable and
 * returns with RTE, unchanged, as SunOS does for a copy-on-write fault.
 * Each fault must stack a user SR (bit 13 clear); the long must land whole.
 *
 * Prints each fault's SR, format/vector, SSW, PC and fault address, the
 * long read back and the trap's PC; then "splitprobe PASS" or "FAIL".
 * Sun-3 page map entries are in control space (FC 3) at 0x10000000 + VA:
 * bit 31 valid, 30 writable, 29 supervisor only.
 */
#define CODE_PG	0x6000		/* 8 KiB pages; the probe itself is at 0x4000 */
#define PG_A	0x8000
#define PG_B	0xA000
#define SPLIT	(PG_B - 2)
#define USTACK	(CODE_PG + 0x1ff0)
#define PMAP	0x10000000
#define PTE_V	0x80000000
#define PTE_W	0x40000000
#define PTE_S	0x20000000

	.text
	.globl	_start
_start:
	movem.l	%d2-%d7/%a2-%a6,-(%sp)
	move.w	%sr,-(%sp)
	ori.w	#0x0700,%sr
	movec	%vbr,%a0
	move.l	%a0,oldvbr
	lea	vectab,%a1
	move.w	#255,%d0
1:	move.l	(%a0)+,(%a1)+
	dbf	%d0,1b
	move.l	#handler,vectab+2*4
	move.l	#handler,vectab+3*4
	move.l	#trap0,vectab+32*4
	lea	vectab,%a0
	movec	%a0,%vbr
	moveq	#3,%d0
	movec	%d0,%dfc
	movec	%d0,%sfc

	/* The user program. */
	move.l	#CODE_PG,%a0
	move.w	#0x223c,(%a0)+			/* move.l #imm,%d1 */
	move.l	#0x11223344,(%a0)+
	move.w	#0x207c,(%a0)+			/* move.l #imm,%a0 */
	move.l	#SPLIT,(%a0)+
	move.w	#0x2081,(%a0)+			/* move.l %d1,(%a0) */
	move.w	#0x4e40,(%a0)+			/* trap #0 */

	move.l	#PMAP+CODE_PG,%a0
	moves.l	(%a0),%d0
	move.l	%d0,pte_code
	move.l	#PMAP+PG_A,%a0
	moves.l	(%a0),%d0
	move.l	%d0,pte_a
	move.l	#PMAP+PG_B,%a0
	moves.l	(%a0),%d0
	move.l	%d0,pte_b

	moveq	#1,%d7
	move.l	%d7,scen
	clr.l	allok

scenario:
	clr.l	SPLIT
	clr.l	nfault
	clr.l	trappc
	/* Every page user-accessible; PG_B read-only, PG_A too in scenario 1. */
	move.l	#PMAP+CODE_PG,%a0
	move.l	pte_code,%d0
	and.l	#~PTE_S,%d0
	moves.l	%d0,(%a0)
	move.l	#PMAP+PG_A,%a0
	move.l	pte_a,%d0
	and.l	#~PTE_S,%d0
	cmp.l	#1,scen
	bne	1f
	and.l	#~PTE_W,%d0
1:	moves.l	%d0,(%a0)
	move.l	#PMAP+PG_B,%a0
	move.l	pte_b,%d0
	and.l	#~(PTE_S+PTE_W),%d0
	moves.l	%d0,(%a0)

	/* Into user mode at CODE_PG. */
	move.l	%sp,savesp
	move.l	#USTACK,%a0
	move.l	%a0,%usp
	clr.w	-(%sp)				/* format 0 */
	move.l	#CODE_PG,-(%sp)
	move.w	#0x0700,-(%sp)			/* SR: user, IPL 7 */
	rte

/* Bus or address error: log it, make the page writable, RTE unchanged.
 * More than three: give up. */
handler:
	movem.l	%d0-%d1/%a0-%a1,-(%sp)
	move.l	nfault,%d0
	addq.l	#1,nfault
	cmp.l	#3,%d0
	bcc	abort
	mulu.w	#14,%d0
	lea	flog,%a0
	add.l	%d0,%a0
	move.w	16+0(%sp),(%a0)+		/* SR */
	move.w	16+6(%sp),(%a0)+		/* format/vector */
	move.w	16+10(%sp),(%a0)+		/* SSW */
	move.l	16+2(%sp),(%a0)+		/* PC */
	move.l	16+0x10(%sp),%d0		/* data fault address */
	move.l	%d0,(%a0)
	and.l	#~0x1fff,%d0
	add.l	#PMAP,%d0
	move.l	%d0,%a0
	moves.l	(%a0),%d1
	or.l	#PTE_W,%d1
	moves.l	%d1,(%a0)
	movem.l	(%sp)+,%d0-%d1/%a0-%a1
	rte

abort:	bra	back
trap0:	move.l	2(%sp),trappc
back:	move.l	savesp,%sp

	/* Report this scenario. */
	lea	s_scen,%a0
	bsr	puts
	move.l	scen,%d0
	add.b	#'0',%d0
	bsr	putc
	lea	s_nl,%a0
	bsr	puts
	lea	flog,%a2
	move.l	nfault,%d6
	moveq	#1,%d5				/* this scenario OK so far */
	cmp.l	#3,%d6
	bls	2f
	moveq	#3,%d6
2:	moveq	#3,%d0				/* expected faults: 3 - scen */
	sub.l	scen,%d0
	cmp.l	nfault,%d0
	beq	3f
	moveq	#0,%d5
3:	subq.l	#1,%d6
	bmi	5f
4:	lea	s_sr,%a0
	bsr	puts
	move.w	(%a2),%d0
	btst	#13,%d0
	beq	41f
	moveq	#0,%d5				/* stacked as supervisor */
41:	move.w	(%a2)+,%d0
	bsr	hex4
	lea	s_fv,%a0
	bsr	puts
	move.w	(%a2)+,%d0
	bsr	hex4
	lea	s_ssw,%a0
	bsr	puts
	move.w	(%a2)+,%d0
	bsr	hex4
	lea	s_pc,%a0
	bsr	puts
	move.l	(%a2)+,%d0
	bsr	hex8
	lea	s_fa,%a0
	bsr	puts
	move.l	(%a2)+,%d0
	bsr	hex8
	lea	s_nl,%a0
	bsr	puts
	dbf	%d6,4b
5:	lea	s_mem,%a0
	bsr	puts
	move.l	SPLIT,%d0
	cmp.l	#0x11223344,%d0
	beq	51f
	moveq	#0,%d5
51:	bsr	hex8
	lea	s_trap,%a0
	bsr	puts
	move.l	trappc,%d0
	cmp.l	#CODE_PG+16,%d0
	beq	52f
	moveq	#0,%d5
52:	bsr	hex8
	lea	s_nl,%a0
	bsr	puts
	tst.l	%d5
	bne	53f
	addq.l	#1,allok			/* counts failures */
53:	addq.l	#1,scen
	cmp.l	#2,scen
	bls	scenario

	move.l	#PMAP+CODE_PG,%a0
	move.l	pte_code,%d0
	moves.l	%d0,(%a0)
	move.l	#PMAP+PG_A,%a0
	move.l	pte_a,%d0
	moves.l	%d0,(%a0)
	move.l	#PMAP+PG_B,%a0
	move.l	pte_b,%d0
	moves.l	%d0,(%a0)
	move.l	oldvbr,%a0
	movec	%a0,%vbr

	lea	s_pass,%a0
	tst.l	allok
	beq	6f
	lea	s_fail,%a0
6:	bsr	puts

	move.w	(%sp)+,%sr
	movem.l	(%sp)+,%d2-%d7/%a2-%a6
	rts

hex8:	swap	%d0
	bsr	hex4
	swap	%d0
hex4:	moveq	#3,%d1
	move.l	%d0,%d3
7:	rol.w	#4,%d3
	move.w	%d3,%d0
	and.w	#15,%d0
	add.b	#'0',%d0
	cmp.b	#'9',%d0
	bls	8f
	addq.b	#7,%d0
8:	bsr	putc
	dbf	%d1,7b
	move.l	%d3,%d0
	rts

puts:	move.b	(%a0)+,%d0
	beq	9f
	bsr	putc
	bra	puts
9:	rts

/* putc: d0.b to ttya, polling RR0 (DFC/SFC are 3 here). */
putc:	move.l	%a4,-(%sp)
	move.l	%d4,-(%sp)
	move.l	#0xF0000004,%a4
10:	moves.b	(%a4),%d4
	btst	#2,%d4
	beq	10b
	moves.b	%d0,2(%a4)
	move.l	(%sp)+,%d4
	move.l	(%sp)+,%a4
	rts

s_scen:	.asciz	"scenario "
s_sr:	.asciz	"SR "
s_fv:	.asciz	" FV "
s_ssw:	.asciz	" SSW "
s_pc:	.asciz	" PC "
s_fa:	.asciz	" at "
s_mem:	.asciz	"long "
s_trap:	.asciz	" trap from "
s_nl:	.asciz	"\r\n"
s_pass:	.asciz	"splitprobe PASS\r\n"
s_fail:	.asciz	"splitprobe FAIL\r\n"

	.data
	.balign	4
oldvbr:	.long	0
savesp:	.long	0
scen:	.long	0
allok:	.long	0
nfault:	.long	0
trappc:	.long	0
pte_code: .long	0
pte_a:	.long	0
pte_b:	.long	0
flog:	.space	3*14
	.balign	4
vectab:	.space	1024
