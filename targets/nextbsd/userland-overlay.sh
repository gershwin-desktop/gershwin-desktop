#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# userland-overlay.sh -- FIXME: remove once zfs-automount-wip and
# cf-runloop-no-spin of probonopd/nextbsd-userland are merged upstream (see
# where build.sh calls this). PR for cf-runloop-no-spin:
# https://github.com/nextbsd/nextbsd-userland/pull/811
#
# Builds what those branches change in NextBSD-userland, and installs it over
# the package's files in the rootfs. From zfs-automount-wip: diskarbitrationd,
# its client library libDiskArbitration, fsutil, and the zfs.fs bundle with its
# zfs-mount. From cf-runloop-no-spin: libCoreFoundation. All else in the image
# stays what the packages installed.
#
# It does what build-userland.sh of that repository does for these parts, with
# the same makefiles. The headers and libraries are the rootfs's own, so the
# results fit the NextBSD packages in it and not the build VM.
#
# usage: userland-overlay.sh <repository> <commit> <CoreFoundation commit>
#            <rootfs> <work directory>
# The rootfs must be one whose programs the build VM can run (ldd does).
set -eu

REPO=$1
COMMIT=$2
CF_COMMIT=$3
ROOTFS=$4
WORK=$5

fail() { echo "ERROR: userland-overlay: $*" >&2; exit 1; }

DAEMON=/usr/sbin/diskarbitrationd
LIBRARY=/usr/lib/system/libDiskArbitration.so.1
CF=/usr/lib/system/libCoreFoundation.so.6
FSUTIL=/usr/libexec/fsutil
BUNDLE=/System/Library/Filesystems/zfs.fs

# Once the packages have it, this would put an older version over a newer one.
[ ! -e "$ROOTFS$BUNDLE" ] ||
    fail "NextBSD-userland has $BUNDLE itself now: remove this overlay from build.sh"
for _f in "$DAEMON" "$LIBRARY" "$FSUTIL" "$CF"; do
    [ -f "$ROOTFS$_f" ] || fail "NextBSD-userland installed no $_f"
done

# What zfs-mount and fsutil call, and ZFS in the kernel: NextBSD's has it built
# in, so there is no zfs.ko.
for _f in /sbin/zpool /sbin/zfs /sbin/mount /usr/sbin/fstyp; do
    [ -x "$ROOTFS$_f" ] || fail "the packages installed no $_f"
done
nm "$ROOTFS/boot/kernel/kernel" > "$WORK.syms"
grep -q '_mod_metadata_md_zfs_on_kernel$' "$WORK.syms" ||
    [ -f "$ROOTFS/boot/kernel/zfs.ko" ] || fail "the kernel has no ZFS"
rm -f "$WORK.syms"

rm -rf "$WORK"
mkdir -p "$WORK/mig"
checkout() {   # <commit> <directory>
    git init -q "$2"
    git -C "$2" fetch -q --depth 1 "$REPO" "$1"
    git -C "$2" checkout -q --detach FETCH_HEAD
    [ "$(git -C "$2" rev-parse HEAD)" = "$1" ] ||
        fail "$1 is not the full id of a commit in $REPO"
}
checkout "$COMMIT" "$WORK/src"
checkout "$CF_COMMIT" "$WORK/cf"
# FIXME: Remove once userland-overlay.patch is upstreamed: the daemon knows the
# pool that the live system's /init has put on /Local, and two pools of the same
# name can be mounted.
git -C "$WORK/src" apply "$(cd "$(dirname "$0")" && pwd)/userland-overlay.patch" ||
    fail "userland-overlay.patch does not apply to $COMMIT"
SRC=$WORK/src/src

# mig, which writes the code for the daemon's protocol, runs in the build VM.
MIG=$SRC/bootstrap_cmds/migcom.tproj
make -C "$MIG" all
MIGCOM=$(make -C "$MIG" -V .OBJDIR)/migcom
[ -x "$MIGCOM" ] || fail "no migcom was built"
( cd "$WORK/mig" && MIGCC=cc MIGCOM="$MIGCOM" /bin/sh "$MIG/mig.sh" \
    -I"$SRC/libmach/include" -I"$SRC/DiskArbitration" \
    -header DAServerUser.h -user DAServerUser.c \
    -server DAServerServer.c -sheader DAServerServer.h \
    "$SRC/DiskArbitration/DAServer.defs" )
for _f in DAServerUser.c DAServerServer.c; do
    [ -s "$WORK/mig/$_f" ] || fail "mig wrote no $_f"
done

needed() { readelf -d "$1" | sed -n 's/.*NEEDED.*\[\(.*\)\].*/\1/p' | sort; }
for _f in "$DAEMON" "$LIBRARY" "$FSUTIL" "$CF"; do
    needed "$ROOTFS$_f" > "$WORK/needed.$(basename "$_f")"
    [ -s "$WORK/needed.$(basename "$_f")" ] || fail "can't read what $_f needs"
done
exported() { nm -D --defined-only "$1" | awk '{ print $NF }' | sort; }
exported "$ROOTFS$CF" > "$WORK/exported"
[ -s "$WORK/exported" ] || fail "can't read what $CF exports"

# CoreFoundation before what links to it.
echo "==> userland overlay: libCoreFoundation"
make -C "$WORK/cf/src/libCoreFoundation" CC="cc --sysroot=$ROOTFS" \
    SYSROOT="$ROOTFS" DESTDIR="$ROOTFS" PREFIX=/usr all install

# The bundle first: fsutil's makefile links zfs.util into it.
mkdir -p "$ROOTFS$BUNDLE"
cp -R "$WORK/src/overlay$BUNDLE/." "$ROOTFS$BUNDLE/"
chown -R 0:0 "$ROOTFS$BUNDLE"
chmod 0755 "$ROOTFS$BUNDLE/Contents/Resources/zfs-mount"

for _d in DiskArbitration libDiskArbitration DiskArbitration/fsutil; do
    echo "==> userland overlay: $_d"
    make -C "$SRC/$_d" CC="cc --sysroot=$ROOTFS" SYSROOT="$ROOTFS" \
        DESTDIR="$ROOTFS" MIGOUT="$WORK/mig" all install
done

# Each was replaced by what was just built, needs the same libraries as the
# package's, and finds them in the image.
for _f in "$DAEMON" "$LIBRARY" "$FSUTIL" "$CF"; do
    _old=$WORK/needed.$(basename "$_f")
    [ -n "$(find "$ROOTFS$_f" -newer "$_old")" ] || fail "$_f was not replaced"
    needed "$ROOTFS$_f" | diff "$_old" - ||
        fail "$_f needs other libraries than the package's"
    _ldd=$(chroot "$ROOTFS" /usr/bin/ldd "$_f") || fail "ldd $_f failed"
    case $_ldd in *"not found"*) fail "$_f lacks libraries: $_ldd" ;; esac
done
# The rest of the image was built against the package's CoreFoundation.
exported "$ROOTFS$CF" | diff "$WORK/exported" - ||
    fail "$CF exports other symbols than the package's"
grep -q "$BUNDLE/Contents/Resources/zfs-mount" "$ROOTFS$DAEMON" ||
    fail "$DAEMON does not know zfs-mount"
[ -s "$ROOTFS$BUNDLE/Contents/Info.plist" ] || fail "no Info.plist in $BUNDLE"
chroot "$ROOTFS" /bin/sh -n "$BUNDLE/Contents/Resources/zfs-mount" ||
    fail "zfs-mount is no valid script"
[ "$(readlink "$ROOTFS$BUNDLE/Contents/Resources/zfs.util")" = "$FSUTIL" ] ||
    fail "zfs.util is no link to $FSUTIL"

echo "==> userland overlay: installed from $REPO $COMMIT, libCoreFoundation from $CF_COMMIT"
( cd "$ROOTFS" && ls -l ".$DAEMON" ".$LIBRARY" ".$FSUTIL" ".$CF" sbin/zpool sbin/zfs &&
    ls -lR ".$BUNDLE" )
rm -rf "$WORK"
