/*
 * bootsplash: a boot splash for the OpenBSD/amd64 GENERIC.MP kernel.
 *
 * OpenBSD has no kernel modules, so this object is linked with the objects of
 * the release's own kernel (the kit it relinks itself with at every boot).
 * No kernel source is changed: the linker's --wrap option leads calls between
 * the kernel's objects through the __wrap_ functions below (see build.sh).
 *
 * All frame buffer consoles, the boot loader's as well as those of the DRM
 * drivers, are set up by rasops_init(). While the splash is up, the functions
 * that put the console's text on the screen do nothing but turn the spinner.
 * The console still remembers its text, and it goes to dmesg as always. The
 * clocks do not run until all hardware is found; from then on a timeout turns
 * the spinner.
 *
 * The X server ends the splash by asking for graphics mode; the picture stays
 * on the screen until X draws. The text appears instead, at once, when
 *  - the kernel panics, enters the debugger or asks a question,
 *  - a program other than getty reads from the console (a rescue shell),
 *  - somebody presses Escape or switches to another virtual terminal,
 *  - there is no X server after BS_TIMEOUT seconds.
 *
 * Nothing happens in boots with -a, -c, -d and -s, or on a console that is
 * not a frame buffer (BIOS boots with a VGA text console).
 *
 * BS_TEXT are the words on the screen. OpenBSD's boot loader hands the kernel
 * flags but no words, so they are chosen when the kernel is linked.
 */

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/atomic.h>
#include <sys/conf.h>
#include <sys/kernel.h>
#include <sys/proc.h>
#include <sys/reboot.h>
#include <sys/timeout.h>
#include <sys/uio.h>

#include <machine/cpufunc.h>
#include <machine/db_machdep.h>
#include <ddb/db_var.h>

#include <dev/wscons/wsconsio.h>
#include <dev/wscons/wsdisplayvar.h>
#include <dev/wscons/wsksymdef.h>
#include <dev/rasops/rasops.h>

#include "bootsplash_data.h"

#ifndef BS_TEXT
#define	BS_TEXT		"OpenBSD"
#endif
#define	BS_BG		0xbe		/* LoginWindow's root colour, #BEBEBE */
#define	BS_STEPS	12		/* a turn, and steps a second */
#define	BS_TIMEOUT	180
#define	BS_MIN_W	320
#define	BS_MIN_H	240
#define	BS_NCONS	8

extern int cold;
extern int db_active;

static struct bs_fb {
	uint8_t	*bits;
	u_int	width, height, stride, bytes;
	uint32_t grey[256];		/* pixel for every shade of grey */
} fb;

/* The consoles, and their functions that really draw. */
static struct bs_cons {
	struct rasops_info *ri;
	int	(*putchar)(void *, int, int, u_int, uint32_t);
	int	(*copycols)(void *, int, int, int, int);
	int	(*erasecols)(void *, int, int, int, uint32_t);
	int	(*copyrows)(void *, int, int, int);
	int	(*eraserows)(void *, int, int, uint32_t);
	int	(*do_cursor)(struct rasops_info *);
} bs_cons[BS_NCONS];
static struct bs_cons *bs_cur;		/* the one with the splash */

static const char bs_text[] = BS_TEXT;
static volatile int bs_running;		/* the splash owns the screen */
static int bs_done;			/* it has ended, do not start again */
static volatile u_int bs_busy;		/* somebody is drawing */
static u_int bs_step, bs_ticks;
static uint64_t bs_last;
static struct timeout bs_to;

/* --- painting --- */

static void
bs_set_format(struct bs_fb *f, const struct rasops_info *ri)
{
	int rn = 8, gn = 8, bn = 8, rp = 16, gp = 8, bp = 0;

	if (ri->ri_rnum != 0) {
		rn = ri->ri_rnum; gn = ri->ri_gnum; bn = ri->ri_bnum;
		rp = ri->ri_rpos; gp = ri->ri_gpos; bp = ri->ri_bpos;
	} else if (f->bytes == 2) {
		rn = 5; gn = 6; bn = 5;
		rp = 11; gp = 5; bp = 0;
	}
	for (u_int i = 0; i < 256; i++)
		f->grey[i] = (i >> (8 - rn)) << rp | (i >> (8 - gn)) << gp |
		    (i >> (8 - bn)) << bp;
}

static inline void
bs_put(u_int x, u_int y, uint32_t px)
{
	uint8_t *p = fb.bits + y * fb.stride + x * fb.bytes;

	if (fb.bytes == 4)
		*(volatile uint32_t *)p = px;
	else
		*(volatile uint16_t *)p = px;
}

/* Black ink with this coverage on the background. */
static inline uint32_t
bs_ink(uint8_t alpha)
{
	return fb.grey[(BS_BG * (255 - alpha) + 127) / 255];
}

static void
bs_draw_spinner(void)
{
	const uint8_t *src = bs_spin[bs_step % 3];
	const u_int turn = (bs_step / 3) % 4, d = BS_SPIN_D;
	const u_int x0 = (fb.width - d) / 2;
	const u_int y0 = fb.height / 2 + BS_FONT_H;

	for (u_int y = 0; y < d; y++) {
		for (u_int x = 0; x < d; x++) {
			u_int sx = x, sy = y;

			switch (turn) {
			case 1: sx = y; sy = d - 1 - x; break;
			case 2: sx = d - 1 - x; sy = d - 1 - y; break;
			case 3: sx = d - 1 - y; sy = x; break;
			}
			bs_put(x0 + x, y0 + y, bs_ink(src[sy * d + sx]));
		}
	}
}

static void
bs_fill(uint32_t px)
{
	for (u_int y = 0; y < fb.height; y++)
		for (u_int x = 0; x < fb.width; x++)
			bs_put(x, y, px);
}

/* Draw one letter; returns how far the next one is. */
static u_int
bs_draw_letter(int c, u_int x0, u_int y0)
{
	if (c < 32 || c > 126)
		c = '?';
	c -= 32;

	const uint8_t *p = &bs_font[bs_glyph[c].off];
	const u_int w = bs_glyph[c].w, h = bs_glyph[c].h;

	for (u_int i = 0; i < w * h; p++) {
		const uint32_t px = bs_ink((*p >> 4) * 17);

		for (u_int n = (*p & 15) + 1; n > 0; n--, i++) {
			/* letters may reach into each other's box */
			if (*p >> 4)
				bs_put(x0 + bs_glyph[c].x + i % w,
				    y0 + bs_glyph[c].y + i / w, px);
		}
	}
	return bs_glyph[c].adv;
}

static void
bs_draw_text(void)
{
	u_int w = 0, n, x;

	/* As much as fits, with room for what sticks out of a box. */
	for (n = 0; bs_text[n] != '\0'; n++) {
		const int c = bs_text[n];
		const u_int adv =
		    bs_glyph[c < 32 || c > 126 ? '?' - 32 : c - 32].adv;

		if (w + adv > fb.width - 32)
			break;
		w += adv;
	}
	x = (fb.width - w) / 2;
	for (u_int i = 0; i < n; i++)
		x += bs_draw_letter(bs_text[i], x,
		    fb.height / 2 - BS_FONT_H / 2);
}

static void
bs_paint(void)
{

	bs_fill(fb.grey[BS_BG]);
	bs_draw_text();
	bs_draw_spinner();
}

/* --- the end of the splash --- */

/* Something needs the text console: get out of the way for good. */
static void
bs_abort(void)
{
	struct bs_cons *c = bs_cur;
	struct rasops_info *ri;

	if (!bs_running)
		return;
	bs_running = 0;
	bs_done = 1;
	bs_fill(fb.grey[0]);
	ri = c->ri;
	if (ri->ri_bs == NULL)
		return;
	for (int row = 0; row < ri->ri_rows; row++)
		for (int col = 0; col < ri->ri_cols; col++) {
			struct wsdisplay_charcell *cc =
			    &ri->ri_bs[row * ri->ri_cols + col];

			(*c->putchar)(ri, row, col, cc->uc, cc->attr);
		}
}

/* --- the animation --- */

static void
bs_timeout(void *arg)
{

	if (!bs_running)
		return;
	if (++bs_ticks > BS_TIMEOUT * BS_STEPS) {
		bs_abort();
		return;
	}
#ifdef BS_TEST_PANIC
	if (bs_ticks > BS_TEST_PANIC * BS_STEPS)
		panic("bootsplash test");
#endif
	bs_step = (bs_step + 1) % BS_STEPS;
	if (atomic_swap_uint(&bs_busy, 1) == 0) {
		bs_draw_spinner();
		bs_busy = 0;
	}
	timeout_add_msec(&bs_to, 1000 / BS_STEPS);
}

/*
 * The console has something to draw. Returns whether it may. Any context.
 */
static int
bs_output(void)
{
	uint64_t now;

	if (!bs_running)
		return 1;
	if (panicstr != NULL || db_active) {
		bs_abort();
		return 1;
	}
	if (!cold) {
		if (!timeout_initialized(&bs_to)) {
			timeout_set(&bs_to, bs_timeout, NULL);
			timeout_add_msec(&bs_to, 1000 / BS_STEPS);
		}
		return 0;
	}
	/* The speed of the counter is not known yet: assume 3 GHz. */
	now = rdtsc();
	if (now - bs_last >= 3000000000ULL / BS_STEPS) {
		bs_last = now;
		bs_step = (bs_step + 1) % BS_STEPS;
		bs_draw_spinner();
	}
	return 0;
}

/* --- the console's drawing functions --- */

static struct bs_cons *
bs_find(void *cookie)
{
	u_int i;

	for (i = 0; i < BS_NCONS - 1; i++)
		if (bs_cons[i].ri == cookie)
			break;
	return &bs_cons[i];
}

static int
bs_putchar(void *v, int row, int col, u_int uc, uint32_t attr)
{
	return bs_output() ? (*bs_find(v)->putchar)(v, row, col, uc, attr) : 0;
}

static int
bs_copycols(void *v, int row, int src, int dst, int num)
{
	return bs_output() ? (*bs_find(v)->copycols)(v, row, src, dst, num) : 0;
}

static int
bs_erasecols(void *v, int row, int col, int num, uint32_t attr)
{
	return bs_output() ?
	    (*bs_find(v)->erasecols)(v, row, col, num, attr) : 0;
}

static int
bs_copyrows(void *v, int src, int dst, int num)
{
	return bs_output() ? (*bs_find(v)->copyrows)(v, src, dst, num) : 0;
}

static int
bs_eraserows(void *v, int row, int num, uint32_t attr)
{
	return bs_output() ? (*bs_find(v)->eraserows)(v, row, num, attr) : 0;
}

static int
bs_do_cursor(struct rasops_info *ri)
{
	return bs_output() ? (*bs_find(ri)->do_cursor)(ri) : 0;
}

/* --- hooks --- */

int	__real_rasops_init(struct rasops_info *, int, int);
int	__wrap_rasops_init(struct rasops_info *, int, int);
void	__real_cnpollc(int);
void	__wrap_cnpollc(int);
int	__real_wsdisplayread(dev_t, struct uio *, int);
int	__wrap_wsdisplayread(dev_t, struct uio *, int);
int	__real_wsdisplayioctl(dev_t, u_long, caddr_t, int, struct proc *);
int	__wrap_wsdisplayioctl(dev_t, u_long, caddr_t, int, struct proc *);
int	__real_wsdisplay_switch(struct device *, int, int);
int	__wrap_wsdisplay_switch(struct device *, int, int);
void	__real_wsdisplay_kbdinput(struct device *, kbd_t, keysym_t *, int);
void	__wrap_wsdisplay_kbdinput(struct device *, kbd_t, keysym_t *, int);

/* A frame buffer console is set up, or set up again. */
int
__wrap_rasops_init(struct rasops_info *ri, int rows, int cols)
{
	const int flags = ri->ri_flg;
	struct bs_cons *c;
	int splash, error;

	splash = !bs_done && panicstr == NULL &&
	    (boothowto & (RB_ASKNAME | RB_SINGLE | RB_CONFIG | RB_KDB)) == 0 &&
	    (ri->ri_depth == 32 || ri->ri_depth == 16) && ri->ri_bits != NULL &&
	    ri->ri_width >= BS_MIN_W && ri->ri_height >= BS_MIN_H &&
	    (flags & (RI_ROTATE_CW | RI_ROTATE_CCW)) == 0;
	for (c = bs_cons; c < &bs_cons[BS_NCONS]; c++)
		if (c->ri == NULL || c->ri == ri)
			break;
	if (!splash || c == &bs_cons[BS_NCONS])
		return __real_rasops_init(ri, rows, cols);

	/* The console starts without text, but must not blank the screen. */
	ri->ri_flg &= ~(RI_CLEAR | RI_CLEARMARGINS);
	error = __real_rasops_init(ri, rows, cols);
	if (error)
		return error;
	if ((flags & (RI_CLEAR | RI_WRONLY | RI_VCONS)) ==
	    (RI_CLEAR | RI_WRONLY) && ri->ri_bs != NULL) {
		uint32_t attr;

		ri->ri_pack_attr(ri, 0, 0, 0, &attr);
		for (int i = 0; i < ri->ri_rows * ri->ri_cols; i++) {
			ri->ri_bs[i].uc = ' ';
			ri->ri_bs[i].attr = attr;
		}
	}
	ri->ri_flg |= flags & RI_CLEAR;

	c->putchar = ri->ri_putchar;
	c->copycols = ri->ri_copycols;
	c->erasecols = ri->ri_erasecols;
	c->copyrows = ri->ri_copyrows;
	c->eraserows = ri->ri_eraserows;
	c->do_cursor = ri->ri_do_cursor;
	c->ri = ri;
	ri->ri_putchar = bs_putchar;
	ri->ri_copycols = bs_copycols;
	ri->ri_erasecols = bs_erasecols;
	ri->ri_copyrows = bs_copyrows;
	ri->ri_eraserows = bs_eraserows;
	ri->ri_do_cursor = bs_do_cursor;

	/* The same picture, maybe at a new address: nothing to paint. */
	splash = !bs_running || bs_cur != c;
	fb.bits = ri->ri_origbits;
	fb.width = ri->ri_width;
	fb.height = ri->ri_height;
	fb.stride = ri->ri_stride;
	fb.bytes = ri->ri_depth / 8;
	bs_set_format(&fb, ri);
	bs_cur = c;
	if (splash)
		bs_paint();
	bs_running = 1;
	return 0;
}

/* The kernel is about to read the keyboard itself: a prompt. */
void
__wrap_cnpollc(int on)
{
	if (on)
		bs_abort();
	__real_cnpollc(on);
}

int
__wrap_wsdisplayread(dev_t dev, struct uio *uio, int flag)
{
	if (bs_running && strcmp(curproc->p_p->ps_comm, "getty") != 0)
		bs_abort();
	return __real_wsdisplayread(dev, uio, flag);
}

int
__wrap_wsdisplayioctl(dev_t dev, u_long cmd, caddr_t data, int flag,
    struct proc *p)
{
	int error = __real_wsdisplayioctl(dev, cmd, data, flag, p);

	/* The X server has the screen now. */
	if (bs_running && error == 0 && cmd == WSDISPLAYIO_SMODE &&
	    *(int *)data != WSDISPLAYIO_MODE_EMUL) {
		bs_running = 0;
		bs_done = 1;
	}
	return error;
}

/* Called from outside wsdisplay.c for the keys Ctrl-Alt-F1 and so on. */
int
__wrap_wsdisplay_switch(struct device *dev, int no, int waitok)
{
	bs_abort();
	return __real_wsdisplay_switch(dev, no, waitok);
}

void
__wrap_wsdisplay_kbdinput(struct device *dev, kbd_t layout, keysym_t *ks,
    int num)
{
	if (bs_running && num > 0 && ks[0] == KS_Escape) {
		bs_abort();
		return;
	}
	__real_wsdisplay_kbdinput(dev, layout, ks, num);
}
