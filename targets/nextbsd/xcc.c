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
 *
 * clang reads LIBRARY_PATH only on a native toolchain, and with --target
 * it is a cross one, so a link here adds LIBRARY_PATH's directories as -L
 * itself, after the command's own -L as native clang does. Gershwin's build
 * finds /usr/X11/lib that way (install-system-domain.sh).
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define XCC_BIN "/nxbt/usr/bin/"

/* Whether the command links, the only time native clang uses LIBRARY_PATH. */
static int
xcc_links(int argc, char **argv)
{
	int i;

	for (i = 1; i < argc; i++) {
		if (strcmp(argv[i], "-c") == 0 || strcmp(argv[i], "-S") == 0 ||
		    strcmp(argv[i], "-E") == 0 || strcmp(argv[i], "-M") == 0 ||
		    strcmp(argv[i], "-MM") == 0 ||
		    strcmp(argv[i], "-fsyntax-only") == 0) {
			return 0;
		}
	}
	return 1;
}

int
main(int argc, char **argv)
{
	const char *base = strrchr(argv[0], '/');
	const char *lp = getenv("LIBRARY_PATH");
	char *dirs = NULL, *d, *next;
	char **nv;
	size_t ndirs = 0;
	int cxx, i, n = 0;

	base = base ? base + 1 : argv[0];
	if (lp != NULL && *lp != '\0' && xcc_links(argc, argv)) {
		if ((dirs = strdup(lp)) == NULL) {
			return 127;
		}
		ndirs = 1;
		for (d = dirs; *d != '\0'; d++) {
			if (*d == ':') {
				ndirs++;
			}
		}
	}
	nv = calloc(argc + 3 + ndirs, sizeof(*nv));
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
	for (d = dirs; d != NULL; d = next) {
		if ((next = strchr(d, ':')) != NULL) {
			*next++ = '\0';
		}
		/* An empty entry is the current directory, as clang reads it. */
		if (asprintf(&nv[n++], "-L%s", *d != '\0' ? d : ".") < 0) {
			return 127;
		}
	}
#ifdef XCC_CCACHE
	execv(XCC_BIN "ccache", nv);
#else
	execv(XCC_BIN "clang", nv);
#endif
	return 127;
}
