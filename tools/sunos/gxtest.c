/*
 * gxtest: the GX under SunOS 4.1.1, through cgsix0's own mappings.
 * K&R C for Sun's cc:  cc -O -o gxtest gxtest.c
 *
 *   gxtest        draw and check (restores what it draws over)
 *   gxtest cmap [DEV]  (DEV: /dev/cgsix0 by default)
 *                 read the colour map and write it back (FBIOGETCMAP and
 *                 FBIOPUTCMAP): the driver loads the DAC in its vertical
 *                 retrace interrupt, so this needs level 4 (vmstat -i)
 *
 * mmap offsets as SunOS's cg6 driver takes them (NetBSD's cgsixreg.h
 * CGSIX_VOFF_*): FBC 0x70000000, VRAM 0x70016000.  The drawing goes in a
 * corner of the screen, (900,800)-(1139,849), and that corner is put back
 * afterwards.  The checks read VRAM straight after starting each command,
 * without waiting for STATUS: sun3_gx must hold those reads.
 */
#include <stdio.h>
#include <fcntl.h>
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/ioctl.h>
#include <sys/time.h>
#include <sun/fbio.h>

/* SunOS's <sys/ioccom.h> puts the group letter in a character constant,
 * ('x'<<8), which only a traditional preprocessor substitutes into: under
 * ANSI gcc the numbers come out wrong and the driver answers ENOTTY.
 * Spelled out here: _IOR is 0x40000000, _IOW 0x80000000, size << 16. */
#undef FBIOGTYPE
#undef FBIOPUTCMAP
#undef FBIOGETCMAP
#define FBIOGTYPE	(0x40000000 | ((sizeof(struct fbtype) & 0xff) << 16) | ('F' << 8) | 0)
#define FBIOPUTCMAP	(0x80000000 | ((sizeof(struct fbcmap) & 0xff) << 16) | ('F' << 8) | 3)
#define FBIOGETCMAP	(0x80000000 | ((sizeof(struct fbcmap) & 0xff) << 16) | ('F' << 8) | 4)

#define VOFF_FBC	0x70000000
#define VOFF_RAM	0x70016000
#define W		1152
#define H		900
#define RAMSIZE		(1152 * 900)

/* FBC registers, as longword indexes */
#define MISC		(0x004 / 4)
#define CLIPCHECK	(0x008 / 4)
#define STATUS		(0x010 / 4)
#define DRAWSTATUS	(0x014 / 4)
#define BLITSTATUS	(0x018 / 4)
#define FONT		(0x01c / 4)
#define X0		(0x080 / 4)
#define Y0		(0x084 / 4)
#define X1		(0x090 / 4)
#define Y1		(0x094 / 4)
#define X2		(0x0a0 / 4)
#define Y2		(0x0a4 / 4)
#define X3		(0x0b0 / 4)
#define Y3		(0x0b4 / 4)
#define RASTEROFFX	(0x0c0 / 4)
#define RASTEROFFY	(0x0c4 / 4)
#define AUTOINCX	(0x0d0 / 4)
#define AUTOINCY	(0x0d4 / 4)
#define CLIPMINX	(0x0e0 / 4)
#define CLIPMINY	(0x0e4 / 4)
#define CLIPMAXX	(0x0f0 / 4)
#define CLIPMAXY	(0x0f4 / 4)
#define FCOLOR		(0x100 / 4)
#define BCOLOR		(0x104 / 4)
#define RASTEROP	(0x108 / 4)
#define PLANEMASK	(0x10c / 4)
#define PIXELMASK	(0x110 / 4)
#define IRECTABSX	(0x900 / 4)
#define IRECTABSY	(0x904 / 4)
#define BUSY		0x10000000

#define RX	900
#define RY	800
#define RW	240
#define RH	50

static int saved_regs[] = { MISC, CLIPCHECK, RASTEROFFX, RASTEROFFY, AUTOINCX,
	AUTOINCY, CLIPMINX, CLIPMINY, CLIPMAXX, CLIPMAXY, FCOLOR, BCOLOR,
	RASTEROP, PLANEMASK, PIXELMASK, X0, Y0, X1, Y1, X2, Y2, X3, Y3 };
#define NSAVED	(sizeof(saved_regs) / sizeof(saved_regs[0]))

volatile unsigned long *fbc;
volatile unsigned char *ram;
int nfail;
long nrefused;
int fd_global;

idle()
{
	long n;
	for (n = 0; n < 10000000; n++)
		if (!(fbc[STATUS] & BUSY))
			return;
	printf("engine still busy\n");
	nfail++;
}

check(what, got, want)
	char *what;
	unsigned long got, want;
{
	if (got != want) {
		printf("%-34s %08lx want %08lx  FAIL\n", what, got, want);
		nfail++;
	} else
		printf("%-34s %08lx\n", what, got);
}

#define PIX(x, y)	ram[(y) * W + (x)]

rect(x0, y0, x1, y1, c)
{
	unsigned long s;

	fbc[RASTEROP] = 0xA980FF00;
	fbc[FCOLOR] = c;
	fbc[IRECTABSY] = y0;
	fbc[IRECTABSX] = x0;
	fbc[IRECTABSY] = y1;
	fbc[IRECTABSX] = x1;
	/* A read with bit 31 and FULL set was refused: the queue is full and
	 * the command not issued yet (gx-spec 3.3); read again. */
	for (;;) {
		s = fbc[DRAWSTATUS];
		if (!((s & 0x80000000) && (s & 0x20000000)))
			break;
		nrefused++;
	}
}

double
now()
{
	struct timeval tv;
	gettimeofday(&tv, (struct timezone *) 0);
	return tv.tv_sec + tv.tv_usec / 1e6;
}

draw()
{
	static unsigned char save[RH][RW];
	unsigned long regs[NSAVED];
	unsigned long v;
	int i, x, y, n;
	double t;

	idle();
	for (i = 0; i < NSAVED; i++)
		regs[i] = fbc[saved_regs[i]];
	for (y = 0; y < RH; y++)
		for (x = 0; x < RW; x++)
			save[y][x] = PIX(RX + x, RY + y);
	printf("STATUS %08lx  MISC %08lx  CLIPMAX %ld,%ld  RASTEROP %08lx\n",
	    fbc[STATUS], regs[0], regs[8], regs[9], regs[12]);

	fbc[MISC] = 0x00220000;		/* INCLUDE, COLOR8 */
	fbc[CLIPCHECK] = 0;
	fbc[RASTEROFFX] = 0;
	fbc[RASTEROFFY] = 0;
	fbc[CLIPMINX] = 0;
	fbc[CLIPMINY] = 0;
	fbc[CLIPMAXX] = W - 1;
	fbc[CLIPMAXY] = H - 1;
	fbc[PLANEMASK] = 0xff;
	fbc[PIXELMASK] = 0xffffffff;

	/* A fill, read back at once at its far corner. */
	rect(RX, RY, RX + 99, RY + RH - 1, 0x5a);
	check("fill, far corner, no wait", PIX(RX + 99, RY + RH - 1), 0x5a);
	check("fill, just outside", PIX(RX + 100, RY + RH - 1), save[RH - 1][100]);

	/* A BLIT of it, read back at once. */
	idle();
	fbc[RASTEROP] = 0xA980CCCC;
	fbc[X0] = RX;		fbc[Y0] = RY;
	fbc[X1] = RX + 99;	fbc[Y1] = RY + RH - 1;
	fbc[X2] = RX + 120;	fbc[Y2] = RY;
	fbc[X3] = RX + 219;	fbc[Y3] = RY + RH - 1;
	(void) fbc[BLITSTATUS];
	check("blit, far corner, no wait", PIX(RX + 219, RY + RH - 1), 0x5a);

	/* COLOR1 FONT, opaque (ROP 0xFC30), then read at once. */
	idle();
	fbc[RASTEROP] = 0xA980FC30;
	fbc[FCOLOR] = 0xe0;
	fbc[BCOLOR] = 0x0f;
	fbc[MISC] = 2 << 17;
	fbc[X0] = RX;	fbc[X1] = RX + 15;	fbc[Y0] = RY + 10;
	fbc[AUTOINCX] = 0;
	fbc[AUTOINCY] = 1;
	fbc[FONT] = 0xa5a50000;
	check("font1 bit 0, no wait", PIX(RX, RY + 10), 0xe0);
	check("font1 bit 1", PIX(RX + 1, RY + 10), 0x0f);

	/* COLOR8 FONT words, each read back at once (OpenWindows' habit). */
	idle();
	fbc[RASTEROP] = 0xA980CCCC;
	fbc[MISC] = 1 << 17;
	fbc[AUTOINCX] = 4;
	fbc[AUTOINCY] = 0;
	n = 0;
	for (i = 0; i < 16; i++) {
		v = (0x01020304 * (i + 3)) ^ 0x80808080;
		fbc[X0] = RX + 4 * i;	fbc[X1] = RX + 4 * i + 3;
		fbc[Y0] = RY + 20;
		fbc[FONT] = v;
		if (*(volatile unsigned long *) &PIX(RX + 4 * i, RY + 20) != v)
			n++;
	}
	check("font8 words wrong (of 16)", n, 0);

	/* Speed: 20000 fills of 240x50 (the clock ticks at 50 Hz), the last
	 * one's colour checked, and 1000 BLITs of 100x50. */
	idle();
	fbc[MISC] = 0x00220000;
	nrefused = 0;
	t = now();
	for (i = 0; i < 20000; i++)
		rect(RX, RY, RX + RW - 1, RY + RH - 1, i & 0xff);
	idle();
	t = now() - t;
	printf("fills: %.2f s, %.1f Mpixel/s, %ld refused issues\n", t,
	    20000.0 * RW * RH / t / 1e6, nrefused);
	check("last fill's colour", PIX(RX + RW - 1, RY + RH - 1), 19999 & 0xff);
	fbc[RASTEROP] = 0xA980CCCC;
	t = now();
	for (i = 0; i < 1000; i++) {
		idle();
		fbc[X0] = RX;		fbc[Y0] = RY;
		fbc[X1] = RX + 99;	fbc[Y1] = RY + RH - 1;
		fbc[X2] = RX + 120;	fbc[Y2] = RY;
		fbc[X3] = RX + 219;	fbc[Y3] = RY + RH - 1;
		(void) fbc[BLITSTATUS];
	}
	idle();
	t = now() - t;
	printf("blits: %.2f s, %.1f Mpixel/s\n", t, 1000.0 * 100 * RH / t / 1e6);

	/* Put everything back. */
	idle();
	for (y = 0; y < RH; y++)
		for (x = 0; x < RW; x++)
			PIX(RX + x, RY + y) = save[y][x];
	for (i = 0; i < NSAVED; i++)
		fbc[saved_regs[i]] = regs[i];
}

cmap()
{
	struct fbcmap cm;
	unsigned char r[256], g[256], b[256];

	cm.index = 0;
	cm.count = 256;
	cm.red = r;
	cm.green = g;
	cm.blue = b;
	if (ioctl(fd_global, FBIOGETCMAP, &cm) < 0) {
		perror("FBIOGETCMAP");
		nfail++;
		return;
	}
	printf("cmap[0] %02x%02x%02x, cmap[1] %02x%02x%02x, cmap[255] %02x%02x%02x\n",
	    r[0], g[0], b[0], r[1], g[1], b[1], r[255], g[255], b[255]);
	if (ioctl(fd_global, FBIOPUTCMAP, &cm) < 0) {
		perror("FBIOPUTCMAP");
		nfail++;
		return;
	}
	printf("FBIOPUTCMAP returned\n");
}

main(argc, argv)
	char **argv;
{
	struct fbtype ft;
	char *dev;

	dev = argc > 2 ? argv[2] : "/dev/cgsix0";
	fd_global = open(dev, O_RDWR);
	if (fd_global < 0) {
		perror(dev);
		exit(1);
	}
	if (ioctl(fd_global, FBIOGTYPE, &ft) < 0)
		perror("FBIOGTYPE");
	else
		printf("FBIOGTYPE: type %d, %d x %d, depth %d, cmsize %d, size %d\n",
		    ft.fb_type, ft.fb_width, ft.fb_height, ft.fb_depth,
		    ft.fb_cmsize, ft.fb_size);
	if (argc > 1 && strcmp(argv[1], "cmap") == 0) {
		cmap();
	} else {
		fbc = (volatile unsigned long *) mmap((caddr_t) 0, 8192,
		    PROT_READ | PROT_WRITE, MAP_SHARED, fd_global, VOFF_FBC);
		if ((int) fbc == -1) {
			perror("mmap FBC");
			exit(1);
		}
		ram = (volatile unsigned char *) mmap((caddr_t) 0,
		    (RAMSIZE + 8191) & ~8191, PROT_READ | PROT_WRITE, MAP_SHARED,
		    fd_global, VOFF_RAM);
		if ((int) ram == -1) {
			perror("mmap VRAM");
			exit(1);
		}
		draw();
	}
	printf(nfail ? "gxtest FAIL\n" : "gxtest PASS\n");
	exit(nfail != 0);
}
