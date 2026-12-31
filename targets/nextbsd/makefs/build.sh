#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# build.sh -- builds FreeBSD's makefs with align.patch, which adds
# "-o align=<bytes>": a directory with "tags=align" in the manifest starts at a
# multiple of that, with a gap before it. A directory then stays where it is
# in the image when something in front of it changes, so that zsync does not
# have to download it again, see ../rootfs-image.sh. makefs has no option for
# this: it fills every hole it finds, takes inode numbers one after the other,
# which directories contain, and puts random numbers in the inodes.
#
# usage: build.sh <usr/src of FreeBSD, changed by this> <makefs to write>
#
# SOURCES names what has to be in usr/src. FreeBSD's own makefile needs much
# more of the source tree, and libraries that are not installed.
SOURCES="usr.sbin/makefs contrib/mtree contrib/mknod lib/libnetbsd sys/ufs/ffs/ffs_tables.c"
[ "${1:-}" != --sources ] || { echo "$SOURCES"; exit 0; }
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$1
OUT=$2

patch -s -d "$SRC" -p1 < "$HERE/align.patch"
cd "$SRC"
MAKEFS=usr.sbin/makefs
${CC:-cc} -O2 -w -Werror=implicit-function-declaration -o "$OUT" \
    -I"$MAKEFS" -Icontrib/mtree -Icontrib/mknod -Ilib/libnetbsd \
    "$MAKEFS/ffs.c" "$MAKEFS/makefs.c" "$MAKEFS/mtree.c" "$MAKEFS/walk.c" \
    "$MAKEFS"/ffs/*.c sys/ufs/ffs/ffs_tables.c \
    contrib/mtree/getid.c contrib/mtree/misc.c contrib/mtree/spec.c \
    contrib/mknod/pack_dev.c lib/libnetbsd/*.c "$HERE/ffs-only.c" \
    -lutil -lsbuf -lmd
