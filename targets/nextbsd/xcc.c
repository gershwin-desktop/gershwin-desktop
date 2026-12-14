/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 */

/*
 * xtools.sh installs this as cc/clang/c++/clang++ in the aarch64 rootfs.
 * Built static for amd64 so the kernel runs it natively: a shell script
 * wrapper would be an aarch64 /bin/sh, emulated on every compiler call.
 */

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int
main(int argc, char **argv)
{
	const char *base = strrchr(argv[0], '/');
	char **nv = calloc(argc + 2, sizeof(*nv));
	int i;

	base = base ? base + 1 : argv[0];
	if (nv == NULL) {
		return 127;
	}
	/* clang picks C or C++ mode from argv[0], not from its real path. */
	nv[0] = strstr(base, "++") ? "clang++" : "clang";
	nv[1] = "--target=aarch64-unknown-freebsd15.1";
	for (i = 1; i < argc; i++) {
		nv[i + 1] = argv[i];
	}
	execv("/nxbt/usr/bin/clang", nv);
	return 127;
}
