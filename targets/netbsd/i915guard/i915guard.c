/*
 * i915guard: keeps the text console from writing into the memory of the Intel
 * graphics driver while that driver starts.
 *
 * Until a graphics driver has its own console, the kernel draws text into the
 * frame buffer the boot loader left behind. On Intel graphics that is the
 * start of the "aperture", a window into whatever the driver maps there. When
 * i915drmkms starts it reuses the window at once, but only replaces the
 * console at its very end, and it prints several messages in between. On chips
 * without a shared last level cache (Apollo Lake, Gemini Lake, Bay Trail,
 * Cherry Trail) the first things in the window are the status pages the
 * graphics engines report to: a scrolling console overwrites the write pointer
 * of their event queue, and the driver then stops the kernel or loops with
 * interrupts off. Linux gets rid of the boot loader's frame buffer before its
 * driver starts; NetBSD does not.
 *
 * So when i915drmkms is found, this lets the old console draw into ordinary
 * memory from just before the driver starts. Nothing is lost: the messages are
 * in dmesg, and the driver's own console takes over a moment later.
 *
 * Loaded by the boot loader (boot.cfg: load=/i915guard.kmod), and runs before
 * the hardware is detected. bootsplash notices the change, too, and stops
 * drawing until the driver has a frame buffer.
 */

#include <sys/cdefs.h>
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/atomic.h>
#include <sys/device.h>
#include <sys/errno.h>
#include <sys/kmem.h>
#include <sys/module.h>

#include <dev/wscons/wsconsio.h>
#include <dev/wscons/wsdisplayvar.h>
#include <dev/rasops/rasops.h>
#include <dev/wscons/wsdisplay_vconsvar.h>

MODULE(MODULE_CLASS_DRIVER, i915guard, NULL);

/* Another driver can be named to test this without Intel graphics. */
#ifndef GUARD_DRIVER
#define	GUARD_DRIVER		"i915drmkms"
#define	GUARD_ATTACHMENT	"i915drmkms"
#endif

extern struct vcons_screen x86_genfb_console_screen;

/*
 * Not zero, so that .data (which includes .bss) takes up space in the file:
 * the memory of a module loaded by the boot loader is the file itself.
 */
static struct {
	int	version;
	void	(*attach)(device_t, device_t, void *);
	uint8_t	*bits;
} guard = { .version = 1 };

/* Just before the driver starts: from here on the screen is not ours. */
static void
guard_console(device_t dev)
{
	struct rasops_info *ri = &x86_genfb_console_screen.scr_ri;

	if (ri->ri_hwbits != NULL) {
		/* EFI: there is a copy in memory already, keep only that. */
		atomic_store_release(&ri->ri_hwbits, NULL);
	} else if (guard.bits != NULL) {
		const size_t origin = ri->ri_bits - ri->ri_origbits;

		ri->ri_origbits = guard.bits;
		atomic_store_release(&ri->ri_bits, guard.bits + origin);
	}
}

static void
guard_attach(device_t parent, device_t self, void *aux)
{
	const struct rasops_info *ri = &x86_genfb_console_screen.scr_ri;

	if (ri->ri_bits != NULL && ri->ri_hwbits == NULL && guard.bits == NULL)
		guard.bits = kmem_zalloc(ri->ri_stride * ri->ri_height,
		    KM_SLEEP);
	/*
	 * The driver starts once the root file system is mounted, in the order
	 * of these calls. A device can only be in that queue once, so this
	 * uses the bus.
	 */
	config_mountroot(parent, guard_console);
	(*guard.attach)(parent, self, aux);
}

static int
i915guard_modcmd(modcmd_t cmd, void *arg)
{
	struct cfattach *ca;

	switch (cmd) {
	case MODULE_CMD_INIT:
		ca = config_cfattach_lookup(GUARD_DRIVER, GUARD_ATTACHMENT);
		if (ca == NULL || ca->ca_attach == NULL)
			return ENODEV;
		guard.attach = ca->ca_attach;
		ca->ca_attach = guard_attach;
		return 0;
	case MODULE_CMD_FINI:
	case MODULE_CMD_AUTOUNLOAD:
		return EBUSY;
	default:
		return ENOTTY;
	}
}
