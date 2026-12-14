#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# xtools.sh -- sourced by build.sh when BOARD=rpi5 runs in an amd64 build VM.
#
# GitHub's arm64 runners have no KVM, so a whole aarch64 VM runs emulated and
# the Gershwin build takes over five hours. Instead the amd64 VM (with KVM)
# runs the aarch64 rootfs's programs through qemu-user (imgact_binmisc), and
# the compiler and linker inside the chroot are the VM's own amd64 clang/lld
# targeting aarch64, as poudriere does with native-xtools. Only configure,
# make, pkg and the like stay emulated; compiling and linking run natively.
#
# XTOOLS_CCACHE_HOST_DIR, when set, is a VM directory the CI keeps across
# runs: compiles then also go through the VM's own (native) ccache, with the
# cache mounted into the rootfs. Nothing of it stays in the image.
#
# In scope from build.sh: ROOTFS WORK CWD.

XTOOLS_QEMU=/usr/local/bin/qemu-aarch64-static
XTOOLS_STASH="$WORK/xtools-stash"
# The names the Gershwin build calls; they come from the llvm package.
XTOOLS_CC="/usr/local/bin/clang /usr/local/bin/clang++"

# Whole-build setup: every chroot from step 5 on runs aarch64 binaries.
xtools_qemu_enter() {
    for _t in "$XTOOLS_QEMU" /usr/local/bin/patchelf ${XTOOLS_CCACHE_HOST_DIR:+/usr/local/bin/ccache}; do
        [ -x "$_t" ] || { echo "ERROR: $_t missing; the VM needs qemu-user-static, patchelf (and ccache)" >&2; exit 1; }
    done
    service qemu_user_static onestart
    binmiscctl list | grep -q "$XTOOLS_QEMU" \
        || { echo "ERROR: qemu-user-static registered no aarch64 image activator" >&2; exit 1; }
    # imgact_binmisc resolves the interpreter path inside the chroot.
    mkdir -p "$ROOTFS/usr/local/bin"
    cp "$XTOOLS_QEMU" "$ROOTFS$XTOOLS_QEMU"
    [ "$(chroot "$ROOTFS" uname -m)" = arm64 ] \
        || { echo "ERROR: the rootfs does not run under qemu-user" >&2; exit 1; }
}

xtools_qemu_leave() {
    rm -f "$ROOTFS$XTOOLS_QEMU"
}

# Swap the rootfs's clang for the VM's, for the Gershwin build only; the image
# ships its own aarch64 clang (llvm package) untouched.
xtools_cc_enter() {
    # The VM's amd64 runtime linker and libraries, read-only; the rootfs's own
    # /lib and /usr/lib are aarch64.
    mkdir -p "$ROOTFS/nxb"
    mount -t nullfs -o ro / "$ROOTFS/nxb"
    # Patched copies, not the VM's binaries. DT_RPATH rather than RUNPATH
    # because it also covers the libraries' own dependencies; otherwise rtld
    # falls back to the rootfs's hints and loads aarch64 libc.
    mkdir -p "$ROOTFS/nxbt/usr/bin" "$ROOTFS/nxbt/usr/lib"
    _tools="/usr/bin/clang /usr/bin/ld.lld"
    _cflags=
    if [ -n "${XTOOLS_CCACHE_HOST_DIR:-}" ]; then
        _tools="$_tools /usr/local/bin/ccache"
        _cflags=-DXCC_CCACHE
    fi
    for _t in $_tools; do
        _d="$ROOTFS/nxbt/usr/bin/${_t##*/}"
        cp "$(realpath "$_t")" "$_d"
        patchelf --set-interpreter /nxb/libexec/ld-elf.so.1 --force-rpath \
            --set-rpath /nxb/lib:/nxb/usr/lib:/nxb/usr/local/lib "$_d"
    done
    ln -s ld.lld "$ROOTFS/nxbt/usr/bin/ld"
    # ccache passes clang the compiler path as argv[0], and clang takes C++
    # mode from that name.
    ln -s clang "$ROOTFS/nxbt/usr/bin/clang++"
    # clang finds its headers relative to its own path.
    ln -s /nxb/usr/lib/clang "$ROOTFS/nxbt/usr/lib/clang"
    if [ -n "${XTOOLS_CCACHE_HOST_DIR:-}" ]; then
        mkdir -p "$XTOOLS_CCACHE_HOST_DIR" "$ROOTFS/var/cache/xccache"
        mount -t nullfs "$XTOOLS_CCACHE_HOST_DIR" "$ROOTFS/var/cache/xccache"
        # The clang copy is new every run, so ccache's default mtime compiler
        # check would always miss; the sources come from a fresh clone, so
        # header mtimes would rule out direct mode.
        {
            echo "compiler_check = string:$(/usr/bin/clang --version | head -1)"
            echo "sloppiness = include_file_mtime,include_file_ctime,time_macros"
            echo "max_size = 5G"
        } > "$XTOOLS_CCACHE_HOST_DIR/ccache.conf"
        CCACHE_DIR="$XTOOLS_CCACHE_HOST_DIR" ccache -z
    fi

    cc -static -O2 -Wall -Werror $_cflags -o "$WORK/xcc" "$CWD/xcc.c"
    rm -rf "$XTOOLS_STASH"
    mkdir -p "$XTOOLS_STASH"
    for _p in $XTOOLS_CC; do
        [ -e "$ROOTFS$_p" ] || { echo "ERROR: the rootfs has no $_p" >&2; exit 1; }
        mv "$ROOTFS$_p" "$XTOOLS_STASH/${_p##*/}"
        cp "$WORK/xcc" "$ROOTFS$_p"
    done

    # Prove the swapped toolchain produces aarch64 programs that run before
    # the build spends an hour on it.
    printf '#include <stdio.h>\nint main(void){puts("xtools ok");return 0;}\n' > "$ROOTFS/tmp/xtools.c"
    printf '#include <string>\nint main(){std::string s("ok");return s.size()!=2;}\n' > "$ROOTFS/tmp/xtools.cc"
    chroot "$ROOTFS" clang -o /tmp/xtools /tmp/xtools.c
    chroot "$ROOTFS" clang++ -o /tmp/xtools-cc /tmp/xtools.cc
    file "$ROOTFS/tmp/xtools" | grep -q 'ARM aarch64' \
        || { echo "ERROR: the swapped cc did not produce aarch64 code" >&2; exit 1; }
    chroot "$ROOTFS" /tmp/xtools
    chroot "$ROOTFS" /tmp/xtools-cc
    rm -f "$ROOTFS"/tmp/xtools*
}

# Every ELF file the swapped compiler produced must be aarch64; an amd64 one
# would only show up as a crash on the Pi.
xtools_assert_aarch64() {
    _bad=$(find "$ROOTFS/System" -type f -print0 | xargs -0 file -N -F '|' \
        | grep '| *ELF ' | grep -v 'ARM aarch64' || true)
    if [ -n "$_bad" ]; then
        echo "ERROR: non-aarch64 ELF files in /System:" >&2
        echo "$_bad" | head -20 >&2
        exit 1
    fi
    echo "    xtools: $(find "$ROOTFS/System" -type f -print0 | xargs -0 file -N -F '|' | grep -c 'ARM aarch64') aarch64 ELF files in /System, no others"
}

xtools_cc_leave() {
    if [ -n "${XTOOLS_CCACHE_HOST_DIR:-}" ]; then
        CCACHE_DIR="$XTOOLS_CCACHE_HOST_DIR" ccache -s
        umount "$ROOTFS/var/cache/xccache"
        rmdir "$ROOTFS/var/cache/xccache"
    fi
    for _p in $XTOOLS_CC; do
        rm -f "$ROOTFS$_p"
        mv "$XTOOLS_STASH/${_p##*/}" "$ROOTFS$_p"
    done
    rm -rf "$ROOTFS/nxbt" "$XTOOLS_STASH"
    umount "$ROOTFS/nxb"
    rmdir "$ROOTFS/nxb"
}
