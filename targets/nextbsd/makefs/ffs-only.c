/*
 * Copyright (c) 2026 Simon Peter
 *
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * makefs refers to every file system it can write. The images are UFS, so the
 * others are left out of the build.
 */

#include <err.h>

#include "makefs.h"

#define LEFT_OUT(name)                                                        \
    void name##_prep_opts(fsinfo_t *options) { (void)options; }               \
    int name##_parse_opts(const char *option, fsinfo_t *options)              \
    {                                                                         \
        (void)option;                                                         \
        (void)options;                                                        \
        return 0;                                                             \
    }                                                                         \
    void name##_cleanup_opts(fsinfo_t *options) { (void)options; }            \
    void name##_makefs(const char *image, const char *dir, fsnode *root,      \
        fsinfo_t *options)                                                    \
    {                                                                         \
        (void)image;                                                          \
        (void)dir;                                                            \
        (void)root;                                                           \
        (void)options;                                                        \
        errx(1, "this makefs writes UFS images only");                        \
    }

LEFT_OUT(cd9660)
LEFT_OUT(msdos)
