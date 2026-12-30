#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# ccache.sh -- sourced by build.sh when CCACHE_HOST_DIR names a directory of
# the build VM that the CI keeps across runs: what the image's own clang
# compiles then goes through the VM's ccache. (The cross build for the
# Raspberry Pi has its own way to do that, xtools.sh.)
#
# NextBSD has no ccache package, and nothing of this may stay in the image, so
# the VM's ccache is made to run in the rootfs with the VM's libraries. It
# stands in front of clang by PATH and calls the image's clang: the image and
# its compiler are not touched.
#
# In scope from build.sh: ROOTFS PKG.

CCACHE_TOOLS=/nxbt
CCACHE_LINKS=$CCACHE_TOOLS/links

ccache_enter() {
    for _t in ccache patchelf; do
        [ -x "/usr/local/bin/$_t" ] || { echo "ERROR: /usr/local/bin/$_t missing in the build VM" >&2; exit 1; }
    done
    mkdir -p "$CCACHE_HOST_DIR" "$ROOTFS/nxb" "$ROOTFS$CCACHE_LINKS" "$ROOTFS/var/cache/ccache"
    mount -t nullfs -o ro / "$ROOTFS/nxb"
    mount -t nullfs "$CCACHE_HOST_DIR" "$ROOTFS/var/cache/ccache"
    # RPATH rather than RUNPATH, because it covers the libraries' own
    # dependencies as well.
    cp "$(realpath /usr/local/bin/ccache)" "$ROOTFS$CCACHE_TOOLS/ccache"
    patchelf --set-interpreter /nxb/libexec/ld-elf.so.1 --force-rpath \
        --set-rpath /nxb/lib:/nxb/usr/lib:/nxb/usr/local/lib "$ROOTFS$CCACHE_TOOLS/ccache"
    for _t in clang clang++ cc c++; do
        [ -x "$ROOTFS/usr/bin/$_t" ] || { echo "ERROR: the rootfs has no /usr/bin/$_t" >&2; exit 1; }
        ln -s ../ccache "$ROOTFS$CCACHE_LINKS/$_t"
    done
    # The compiler is the one of the toolchain package, whose version says more
    # than a file date. The sources are fresh clones, so the dates of headers
    # would rule out most hits; their contents are still compared.
    _toolchain=$($PKG query '%n-%v' NextBSD-toolchain)
    {
        echo "compiler_check = string:$_toolchain"
        echo "sloppiness = include_file_mtime,include_file_ctime"
        echo "max_size = 1G"
    } > "$CCACHE_HOST_DIR/ccache.conf"
    CHROOT_ENV="$CHROOT_ENV
        export CCACHE_DIR=/var/cache/ccache PATH=$CCACHE_LINKS:\$PATH"
    # A ccache that does not work must stop the build here, not go unnoticed.
    chroot "$ROOTFS" /bin/sh -eu -c "$CHROOT_ENV"'
        [ "$(command -v clang)" = '"$CCACHE_LINKS"'/clang ]
        cd /tmp
        echo "int main(void) { return 0; }" > ccache-test.c
        clang -c -o ccache-test.o ccache-test.c
        clang -o ccache-test ccache-test.o
        ./ccache-test
        rm -f ccache-test*
        '"$CCACHE_TOOLS"'/ccache -z'
}

ccache_leave() {
    chroot "$ROOTFS" /bin/sh -eu -c "$CHROOT_ENV
        $CCACHE_TOOLS/ccache -s"
    umount "$ROOTFS/var/cache/ccache"
    umount "$ROOTFS/nxb"
    rmdir "$ROOTFS/var/cache/ccache" "$ROOTFS/nxb"
    rm -rf "${ROOTFS:?}$CCACHE_TOOLS"
    # GNUstep records the compiler it was configured with for every later
    # build; that has to be a compiler the image has.
    if grep -rlF "$CCACHE_TOOLS/" "$ROOTFS/System"; then
        echo "ERROR: the files above name the ccache of the build VM" >&2
        exit 1
    fi
}
