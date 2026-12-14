/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * xtools.sh installs this as clang and clang++ in the aarch64 rootfs.
 * Built static for amd64 so the kernel runs it natively: a shell script
 * wrapper would be an aarch64 /bin/sh, emulated on every compiler call.
 * Built with -DXCC_CCACHE, it goes through the native ccache as well.
 */

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define XCC_BIN "/nxbt/usr/bin/"

int
main(int argc, char **argv)
{
	const char *base = strrchr(argv[0], '/');
	char **nv = calloc(argc + 3, sizeof(*nv));
	int cxx, i, n = 0;

	base = base ? base + 1 : argv[0];
	if (nv == NULL) {
		return 127;
	}
	/* clang picks C or C++ mode from argv[0], not from its real path. */
	cxx = strstr(base, "++") != NULL;
#ifdef XCC_CCACHE
	if (setenv("CCACHE_DIR", "/var/cache/xccache", 1) != 0) {
		return 127;
	}
	nv[n++] = "ccache";
	nv[n++] = cxx ? XCC_BIN "clang++" : XCC_BIN "clang";
#else
	nv[n++] = cxx ? "clang++" : "clang";
#endif
	nv[n++] = "--target=aarch64-unknown-freebsd15.1";
	for (i = 1; i < argc; i++) {
		nv[n++] = argv[i];
	}
#ifdef XCC_CCACHE
	execv(XCC_BIN "ccache", nv);
#else
	execv(XCC_BIN "clang", nv);
#endif
	return 127;
}
