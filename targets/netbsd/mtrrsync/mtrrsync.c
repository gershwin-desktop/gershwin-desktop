/*
 * mtrrsync: NetBSD's own code for the memory type range registers, with a
 * repaired wait for the other processors, as a kernel module.
 *
 * In BIOS mode X uses the vesa driver, which sets such a register. The kernel
 * then has all processors wait for each other twice, but keeps only one set of
 * bits for both waits: a processor that looks every 10 us can miss the moment
 * when all bits were set, because a faster one has cleared its bit again. Both
 * then wait forever, with a black screen. This happens mostly in virtual
 * machines.
 *
 * build.sh applies mtrr_i686.patch to the kernel's mtrr_i686.c. The module
 * reads the registers again, like the kernel did at boot, and takes over.
 */

#define MULTIPROCESSOR
#define i686_mtrr_funcs		mtrrsync_funcs
#define i686_mtrr_init_first	mtrrsync_init_first

#include "mtrr_i686.c"

#undef i686_mtrr_funcs

extern const struct mtrr_funcs i686_mtrr_funcs;	/* the ones of the kernel */

#include <sys/errno.h>
#include <sys/module.h>

MODULE(MODULE_CLASS_MISC, mtrrsync, NULL);

static int
mtrrsync_modcmd(modcmd_t cmd, void *arg)
{

	switch (cmd) {
	case MODULE_CMD_INIT:
		/* Not without such registers, and not over another driver. */
		if (mtrr_funcs != &i686_mtrr_funcs)
			return ENODEV;
		mtrrsync_init_first();
		return 0;
	case MODULE_CMD_FINI:
		return EBUSY;
	default:
		return ENOTTY;
	}
}
