/*
 * bootsplash: a boot splash for the stock NetBSD/amd64 GENERIC kernel.
 *
 * Loaded by the boot loader (boot.cfg: load=/bootsplash.kmod). As a module of
 * class "driver" it starts after the console is set up and before the hardware
 * is detected. It paints the frame buffer the boot loader left behind and
 * takes over the console's output function: kernel messages still go to the
 * message buffer (dmesg), but instead of being drawn they turn the spinner.
 * That matters because the clocks do not run until all hardware is found.
 * Afterwards a thread turns the spinner. It also tells the text console not to
 * draw, which hides the output of rc(8), and follows the console to the frame
 * buffer of a DRM driver. The console still remembers its text.
 *
 * The words on the screen are the name of the system, or what the boot loader
 * passes with "userconf splashtext Some words" (boot.cfg or boot prompt). The
 * kernel's userconf does not know that command and ignores it.
 *
 * "sysctl -w hw.bootsplash.active=0" ends the animation and leaves the picture
 * on the screen for the X server. The text console draws again as soon as X has
 * taken the screen, so it is there when X ends.
 * "sysctl -w hw.bootsplash.text=1" goes back to the text console at once, for
 * scripts that have a problem to report. A panic, the debugger and kernel
 * prompts do that by themselves.
 *
 * Nothing happens in verbose, single user, -a, -c and -d boots, or when the
 * boot loader did not set a graphics mode.
 */

#include <sys/cdefs.h>
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/atomic.h>
#include <sys/conf.h>
#include <sys/cpu.h>
#include <sys/device.h>
#include <sys/fcntl.h>
#include <sys/kernel.h>
#include <sys/kthread.h>
#include <sys/module.h>
#include <sys/proc.h>
#include <sys/reboot.h>
#include <sys/sysctl.h>

#include <machine/bootinfo.h>
#include <machine/cpu_counter.h>

#include <dev/cons.h>
#include <dev/wscons/wsconsio.h>
#include <dev/wscons/wsdisplayvar.h>
#include <dev/rasops/rasops.h>
#include <dev/wscons/wsdisplay_vconsvar.h>
#include <dev/wsfb/genfbvar.h>

#include "bootsplash_data.h"

MODULE(MODULE_CLASS_DRIVER, bootsplash, NULL);

#define	BS_BG		0xbe		/* LoginWindow's root colour, #BEBEBE */
#define	BS_STEPS	12		/* a turn, and steps a second */
#define	BS_MIN_W	320
#define	BS_MIN_H	240
#define	BS_TEXT_CMD	"splashtext"

extern struct vcons_screen x86_genfb_console_screen;
extern struct cfdriver wsdisplay_cd;

static struct bs_fb {
	uint8_t	*bits;
	u_int	width, height, stride, bytes;
	uint32_t grey[256];		/* pixel for every shade of grey */
} fb;

static char bs_text[80];

static struct consdev *bs_cons;
static void (*bs_putc_orig)(dev_t, int);
static void (*bs_pollc_orig)(dev_t, int);

static volatile u_int bs_busy;		/* somebody is drawing */
static volatile bool bs_running;	/* the splash owns the screen */
static bool bs_active;			/* hw.bootsplash.active */
static bool bs_exit;
/*
 * Not zero, so that .data (which includes .bss) takes up space in the file:
 * the memory of a module loaded by the boot loader is the file itself.
 */
static u_int bs_step = 1;
static uint64_t bs_last;
static lwp_t *bs_lwp;
static struct vcons_screen *bs_scr;	/* the console, told not to draw */
static u_int bs_repaints;
static uint8_t *bs_ribits, *bs_rihwbits; /* what the early console draws to */
static bool bs_own_fb;			/* fb is the one of a DRM driver */

/* --- painting --- */

static void
bs_set_format(struct bs_fb *f, const struct rasops_info *ri)
{
	int rn = 8, gn = 8, bn = 8, rp = 16, gp = 8, bp = 0;

	if (ri != NULL && ri->ri_rnum != 0) {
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

static inline uint32_t
bs_get(u_int x, u_int y)
{
	uint8_t *p = fb.bits + y * fb.stride + x * fb.bytes;

	return fb.bytes == 4 ? *(volatile uint32_t *)p :
	    *(volatile uint16_t *)p;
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

/*
 * Has somebody drawn over us? The console starts its lines in the leftmost
 * column, so look down the left edge.
 */
static bool
bs_damaged(void)
{
	/* 16 bit and 32 bit pixels alike: unused bits read back as written */
	for (u_int y = 4; y < fb.height; y += 8)
		if (bs_get(4, y) != fb.grey[BS_BG])
			return true;
	return false;
}

/*
 * ../i915guard turns the early console away from the boot loader's frame
 * buffer when the Intel driver is about to use that memory for other things.
 * Then this must not draw there either, nor see damage in what the driver
 * keeps there, until bs_follow() has found the new frame buffer.
 */
static bool
bs_fb_gone(void)
{
	const struct rasops_info *ri = &x86_genfb_console_screen.scr_ri;

	return !bs_own_fb &&
	    (ri->ri_bits != bs_ribits || ri->ri_hwbits != bs_rihwbits);
}

/* The next picture, but not more than BS_STEPS a second. Any context. */
static void
bs_tick(void)
{
	uint64_t now, freq;

	if (!bs_running || atomic_swap_uint(&bs_busy, 1) != 0)
		return;
	if (bs_fb_gone()) {
		atomic_store_release(&bs_busy, 0);
		return;
	}
	now = cpu_counter();
	freq = cpu_frequency(curcpu());
	if (freq == 0)
		freq = 2000000000;	/* not measured yet */
	if (now - bs_last >= freq / (BS_STEPS + 1)) {
		bs_last = now;
		bs_step = (bs_step + 1) % BS_STEPS;
		bs_draw_spinner();
	}
	/* Look every time: the next message may be a second away. */
	if (bs_damaged()) {
		bs_repaints++;
		bs_paint();
	}
	atomic_store_release(&bs_busy, 0);
}

/* --- console --- */

/* Something needs the text console: get out of the way for good. */
static void
bs_abort(void)
{

	if (!bs_running)
		return;
	bs_running = false;
	bs_active = false;
	bs_cons->cn_putc = bs_putc_orig;
	bs_cons->cn_pollc = bs_pollc_orig;
	if (!bs_fb_gone())
		bs_fill(fb.grey[0]);
	if (bs_scr != NULL) {
		SCREEN_ENABLE_DRAWING(bs_scr);
		vcons_redraw_screen(bs_scr);
	}
}

static void
bs_putc(dev_t dev, int c)
{

	if (panicstr != NULL)
		bs_abort();
	/* Harmless once the console does not draw: it only takes notes. */
	if (!bs_running || bs_scr != NULL)
		(*bs_putc_orig)(dev, c);
	if (c == '\n')
		bs_tick();
}

static void
bs_pollc(dev_t dev, int on)
{

	if (on)
		bs_abort();
	(*bs_pollc_orig)(dev, on);
}

/* --- the thread: from the moment the clocks run --- */

/* The frame buffer driver of the console, if it is genfb or based on it. */
static struct genfb_softc *
bs_console_genfb(void)
{
	/* The softc of all of these begins with a struct genfb_softc. */
	static const char * const names[] = {
		"genfb", "intelfb", "radeondrmkmsfb", "nouveaufb", "amdgpufb"
	};
	device_t dev;

	if (bs_cons->cn_dev == NODEV)
		return NULL;
	dev = device_lookup(&wsdisplay_cd, minor(bs_cons->cn_dev) >> 8);
	if (dev == NULL || (dev = device_parent(dev)) == NULL)
		return NULL;
	for (u_int i = 0; i < __arraycount(names); i++)
		if (device_is_a(dev, names[i]))
			return device_private(dev);
	return NULL;
}

/*
 * Take over the console of this driver: its text, and its frame buffer if it
 * is not the boot loader's any more.
 */
static void
bs_follow(struct genfb_softc *sc)
{
	struct vcons_screen *scr = sc->vd.active;
	struct bs_fb n;

	if (scr == NULL || scr == bs_scr)
		return;
	SCREEN_DISABLE_DRAWING(scr);
	bs_scr = scr;

	/* genfb on the boot loader's frame buffer: same screen, same format */
	if (sc->sc_fbaddr == NULL || device_is_a(sc->sc_dev, "genfb") ||
	    (sc->sc_depth != 32 && sc->sc_depth != 16) ||
	    sc->sc_width < BS_MIN_W || sc->sc_height < BS_MIN_H)
		return;
	memset(&n, 0, sizeof(n));
	n.bits = sc->sc_fbaddr;
	n.width = sc->sc_width;
	n.height = sc->sc_height;
	n.stride = sc->sc_stride;
	n.bytes = sc->sc_depth / 8;
	bs_set_format(&n, NULL);

	while (atomic_swap_uint(&bs_busy, 1) != 0)
		kpause("bsfb", false, 1, NULL);
	fb = n;
	bs_own_fb = true;
	bs_paint();
	atomic_store_release(&bs_busy, 0);
}

/* Has X taken the screen? It uses one of its own, or this one as graphics. */
static bool
bs_replaced(struct genfb_softc *sc)
{
	int mode;

	if (sc == NULL || sc->vd.active != bs_scr)
		return true;
	return cdev_ioctl(bs_cons->cn_dev, WSDISPLAYIO_GMODE, &mode, FREAD,
	    curlwp) == 0 && mode != WSDISPLAYIO_MODE_EMUL;
}

static void
bs_thread(void *arg)
{
	struct genfb_softc *sc;

	while (!bs_exit && bs_running && bs_active) {
		if ((sc = bs_console_genfb()) != NULL)
			bs_follow(sc);
		else
			bs_scr = NULL;	/* on its way out */
		bs_tick();
		kpause("bootspl", false, MAX(1, hz / BS_STEPS), NULL);
	}
	if (bs_running) {
		/* The picture stays, everything else is as without us. */
		bs_running = false;
		bs_cons->cn_putc = bs_putc_orig;
		bs_cons->cn_pollc = bs_pollc_orig;
		while (!bs_exit && bs_scr != NULL &&
		    !bs_replaced(bs_console_genfb()))
			kpause("bootspl", false, MAX(1, hz / 10), NULL);
		if (bs_scr != NULL)
			SCREEN_ENABLE_DRAWING(bs_scr);
	}
	kthread_exit(0);
}

/* --- module --- */

static int
bs_sysctl_active(SYSCTLFN_ARGS)
{
	struct sysctlnode node = *rnode;
	bool val = bs_active;
	int error;

	node.sysctl_data = &val;
	error = sysctl_lookup(SYSCTLFN_CALL(&node));
	if (error || newp == NULL)
		return error;
	if (val && !bs_active)
		return EINVAL;		/* there is no way back */
	bs_active = val;
	for (int i = 0; !val && bs_running && i < 100; i++)
		kpause("bswait", false, MAX(1, hz / 50), NULL);
	return 0;
}

static int
bs_sysctl_text(SYSCTLFN_ARGS)
{
	struct sysctlnode node = *rnode;
	bool val = !bs_running;
	int error;

	node.sysctl_data = &val;
	error = sysctl_lookup(SYSCTLFN_CALL(&node));
	if (error || newp == NULL || !val)
		return error;
	bs_abort();
	return 0;
}

SYSCTL_SETUP(sysctl_bootsplash_setup, "bootsplash sysctls")
{
	const struct sysctlnode *root;

	if (sysctl_createv(clog, 0, NULL, &root, CTLFLAG_PERMANENT,
	    CTLTYPE_NODE, "bootsplash", SYSCTL_DESCR("Boot splash"),
	    NULL, 0, NULL, 0, CTL_HW, CTL_CREATE, CTL_EOL) != 0)
		return;
	sysctl_createv(clog, 0, &root, NULL, CTLFLAG_READWRITE,
	    CTLTYPE_BOOL, "active",
	    SYSCTL_DESCR("The splash is running; 0 ends it"),
	    bs_sysctl_active, 0, NULL, 0, CTL_CREATE, CTL_EOL);
	sysctl_createv(clog, 0, &root, NULL, CTLFLAG_READWRITE,
	    CTLTYPE_BOOL, "text",
	    SYSCTL_DESCR("Set to end the splash and show the text console"),
	    bs_sysctl_text, 0, NULL, 0, CTL_CREATE, CTL_EOL);
	sysctl_createv(clog, 0, &root, NULL, CTLFLAG_READONLY,
	    CTLTYPE_INT, "repaints",
	    SYSCTL_DESCR("How often the picture had to be repaired"),
	    NULL, 0, &bs_repaints, 0, CTL_CREATE, CTL_EOL);
}

/* "userconf splashtext Some words" from the boot loader, or the default. */
static void
bs_find_text(void)
{
	const struct btinfo_userconfcommands *uc;
	const struct bi_userconfcommand *cmd;
	const size_t len = sizeof(BS_TEXT_CMD) - 1;
	const char *p;

	strlcpy(bs_text, ostype, sizeof(bs_text));
	uc = lookup_bootinfo(BTINFO_USERCONFCOMMANDS);
	if (uc == NULL)
		return;
	cmd = (const void *)(uc + 1);
	for (int i = 0; i < uc->num; i++, cmd++) {
		p = cmd->text;
		if (strncmp(p, BS_TEXT_CMD, len) != 0 || p[len] != ' ')
			continue;
		for (p += len; *p == ' '; p++)
			continue;
		strlcpy(bs_text, p, sizeof(bs_text));
	}
}

static int
bs_init(void)
{
	const struct rasops_info *ri = &x86_genfb_console_screen.scr_ri;
	int error;

	if (boothowto & (RB_SINGLE | RB_ASKNAME | RB_USERCONF | RB_KDB |
	    AB_VERBOSE | AB_DEBUG))
		return ECANCELED;
	fb.bits = ri->ri_hwbits != NULL ? ri->ri_hwbits : ri->ri_bits;
	fb.width = ri->ri_width;
	fb.height = ri->ri_height;
	fb.stride = ri->ri_stride;
	fb.bytes = ri->ri_depth == 15 ? 2 : ri->ri_depth / 8;
	if (fb.bits == NULL || (fb.bytes != 4 && fb.bytes != 2) ||
	    fb.width < BS_MIN_W || fb.height < BS_MIN_H ||
	    cn_tab == NULL || cn_tab->cn_putc == NULL ||
	    cn_tab->cn_pollc == NULL) {
		aprint_verbose("bootsplash: no usable frame buffer\n");
		return ENXIO;
	}
	/* the origin of the text area may be inside: centred text */
	if (ri->ri_hworigbits != NULL)
		fb.bits = ri->ri_hworigbits;
	bs_ribits = ri->ri_bits;
	bs_rihwbits = ri->ri_hwbits;
	bs_set_format(&fb, ri);
	bs_find_text();

	bs_cons = cn_tab;
	bs_putc_orig = bs_cons->cn_putc;
	bs_pollc_orig = bs_cons->cn_pollc;
	bs_active = bs_running = true;
	error = kthread_create(PRI_NONE, KTHREAD_MPSAFE | KTHREAD_MUSTJOIN,
	    NULL, bs_thread, NULL, &bs_lwp, "bootsplash");
	if (error) {
		bs_running = false;
		return error;
	}
	bs_paint();
	bs_cons->cn_putc = bs_putc;
	bs_cons->cn_pollc = bs_pollc;
	return 0;
}

static int
bootsplash_modcmd(modcmd_t cmd, void *arg)
{

	switch (cmd) {
	case MODULE_CMD_INIT:
		return bs_init();
	case MODULE_CMD_FINI:
		bs_exit = true;
		(void)kthread_join(bs_lwp);
		return 0;
	case MODULE_CMD_AUTOUNLOAD:
		return EBUSY;
	default:
		return ENOTTY;
	}
}
