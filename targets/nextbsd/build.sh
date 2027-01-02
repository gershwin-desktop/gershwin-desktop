#!/bin/sh
# build.sh — build a Gershwin live ISO on top of NextBSD, assembled FROM PACKAGES.
#
# Runs inside a FreeBSD 15.1 VM (vmactions). The NextBSD base+kernel+Darwin
# userland+kexts are laid down by ONE `pkg install NextBSD-everything` out of
# the nextbsd-pkg flat repo (the same source of truth nextbsd-redux/nextbsd's
# own build.sh now uses — #359), NOT by downloading a prebuilt continuous .img
# and ripping its rootfs out of GPT p3. The user-editable /etc config is seeded
# from the nextbsd-overlays repo (deliberately NOT package-owned). We then
# chroot-build the Gershwin desktop into that rootfs, lay the Gershwin launchd
# overlay (loginwindow/gdomap + the D-Bus system bus) on top, and
# repackage the result into a live ISO that boots exactly like NextBSD's own —
# a tiny mfsroot assembles an on-demand uzip-compressed root + tmpfs/unionfs
# overlay, then `sysctl vfs.pivot` adopts the union as / and execs launchd.
#
# The rootfs-assembly half (steps 1-4) mirrors nextbsd-redux/nextbsd build.sh
# steps 1-6; the ISO-building half (steps 6-8) mirrors its step 7 — so both the
# package set and the boot pipeline stay identical to upstream NextBSD.
set -eu

ARCH=${TARGET_ARCH:-amd64}
# BOARD=rpi5 builds the same rootfs as an aarch64 live ISO (for UEFI machines
# such as qemu virt) and then as a Raspberry Pi SD card image (rpi5-image.sh).
# Gershwin is compiled in
# the arm64 chroot: natively in an arm64 VM, or in an amd64 VM through
# qemu-user with the VM's own clang as cross compiler (xtools.sh).
BOARD=${BOARD:-}
XTOOLS=
case "$BOARD" in
  "") ;;
  rpi5)
    case "$ARCH" in
      arm64|aarch64) ;;
      *) echo "ERROR: BOARD=rpi5 needs TARGET_ARCH=arm64, got $ARCH" >&2; exit 1 ;;
    esac
    case "$(uname -m)" in
      arm64) ;;
      amd64) XTOOLS=1 ;;
      *) echo "ERROR: BOARD=rpi5 needs an arm64 or amd64 build VM, this one is $(uname -m)" >&2; exit 1 ;;
    esac
    ;;
  *) echo "ERROR: unknown BOARD=$BOARD (known: rpi5)" >&2; exit 1 ;;
esac
FREEBSD_VERSION=${FREEBSD_VERSION:-15.1}
LABEL=GERSHWIN
CWD=$(cd "$(dirname "$0")" && pwd)
WORK=/usr/local/gon-build
ROOTFS=$WORK/rootfs
OUT=$WORK/iso
GERSHWIN_REPO=${GERSHWIN_REPO:-https://github.com/gershwin-desktop/gershwin-developer.git}
GERSHWIN_REF=${GERSHWIN_REF:-main}
# Optional source-repo branch passed to checkout.sh (e.g. GERSHWIN_BRANCH=dev for
# the dev channel). Empty = default branches, per-repo fallback. See checkout.sh.
GERSHWIN_BRANCH="${GERSHWIN_BRANCH:-}"
IMG_DATE=$(date -u +%Y%m%d%H%M%S)
# Canonical artifact name, shared by EVERY Gershwin flavor (see the naming
# convention in pkgdemon.github.io):
#   gershwin-on-<flavor>-<UTC YYYYMMDDhhmmss>-<arch>.iso
# `arch` is the release token (x86_64 / aarch64) — NOT the FreeBSD $ARCH
# (amd64), which stays as-is for the pkg ABI, repo URLs and mkisoimages.sh below.
FLAVOR=nextbsd
case "$ARCH" in
  amd64|x86_64)  ARCH_LABEL=x86_64 ;;
  arm64|aarch64) ARCH_LABEL=aarch64 ;;
  *)             ARCH_LABEL="$ARCH" ;;
esac
# Release channel (rc/dev) infixed after the flavor when set; empty = no channel.
CHANNEL="${CHANNEL:-}"
ISO_NAME="gershwin-on-${FLAVOR}-${CHANNEL:+${CHANNEL}-}${IMG_DATE}-${ARCH_LABEL}.iso"

# pkg uses `aarch64` for 64-bit ARM; release tags / artifact names use `arm64`.
case "$ARCH" in arm64|aarch64) ABIARCH=aarch64 ;; *) ABIARCH="$ARCH" ;; esac
# NextBSD's package ABI (nextbsd/nextbsd-kernel#376): every NextBSD-* package
# and the NextBSD catalogue carry NextBSD:27:<arch> (aarch64 on arm64) and
# OSVERSION 2700000. The image is built from NextBSD packages only: nothing
# comes from FreeBSD's repository (nextbsd/nextbsd#1052).
NBOSVERSION=2700000
PKG_ABI="NextBSD:$((NBOSVERSION / 100000)):${ABIARCH}"
# nextbsd-pkg flat repo: per-arch rolling release tag (continuous-<arch>).
PKG_REPO_URL="https://github.com/nextbsd-redux/nextbsd-pkg/releases/download/continuous-${ARCH}"

# BASE_SNAPSHOT_DIR (CI): a directory kept across runs that holds the rootfs as
# it is once steps 1 to 3 and the core libraries (GNUstep) are done, which
# changes far less often than Gershwin itself. With a snapshot in it the build
# starts from there; without one it is made on the way. The CI names it after
# base-key.sh's hash of everything that goes into it. Unset: no snapshot.
BASE_SNAPSHOT_DIR="${BASE_SNAPSHOT_DIR:-}"
# CCACHE_HOST_DIR (CI): a directory kept across runs for the compiler cache of
# a native build, see ccache.sh. Unset: no cache.
CCACHE_HOST_DIR="${CCACHE_HOST_DIR:-}"
# The repositories "make corelibs" builds; their sources are in the snapshot,
# patched as they were built. (The parts of gershwin-components it builds as
# well are in base-key.sh.)
BASE_REPOS="gershwin-system gershwin-assets swift-corelibs-libdispatch tools-make libobjc2 libs-base libs-gui libs-back libs-av"
BASE_RESTORED=
[ -z "$BASE_SNAPSHOT_DIR" ] || [ ! -s "$BASE_SNAPSHOT_DIR/rootfs.tar.zst" ] || BASE_RESTORED=1

rm -rf "$WORK"
mkdir -p "$WORK" "$ROOTFS" "$OUT"

# ---------------------------------------------------------------------------
# 1. Install the whole NextBSD OS from packages into the rootfs.
#    One `pkg install NextBSD-everything` lays down freebsd-compat base +
#    kernel + Darwin userland (incl. /sbin/launchd) + kexts. Host-driven
#    (`pkg -r $ROOTFS`, no chroot) — the NextBSD-* packages ship no exec'ing
#    post-install scripts, so this is arch-agnostic.
# ---------------------------------------------------------------------------
# BOOTSTRAP pkg TLS: rehash the build VM's CA store so pkg can fetch the NextBSD
# flat repo over https (GitHub release assets). certctl ships in the base VM.
certctl rehash 2>/dev/null || true

# ISOLATE to ONLY the NextBSD repo. The vmactions VM ships enabled FreeBSD
# pkgbase/ports repos SIGNED with keys we don't have (they error "Error loading
# trusted certificates" and jam the SAT solver). Point pkg at a private
# REPOS_DIR that contains just the unsigned NextBSD flat repo.
NBREPO="$WORK/nbrepo"; mkdir -p "$NBREPO"
cat > "$NBREPO/NextBSD.conf" <<CONF
NextBSD: {
  url: "${PKG_REPO_URL}",
  enabled: yes,
  signature_type: none,
}
CONF

# NextBSD's pkg-static, not the build VM's pkg: only NextBSD's pkg knows the
# NextBSD ABI (FreeBSD's pkg stops at "Unknown OS 'NextBSD'"). It is the tool
# nextbsd-pkg builds the repository with: nextbsd-contrib's `continuous` pkg
# artifact for the build host's arch. A static binary, built against the
# releng/15.1 base, so the VM must be FreeBSD 15.1 or newer. NextBSD's pkg
# reads /private/etc/pkg.conf and /private/etc/pkg/, which the VM doesn't
# have, so it gets an explicit empty config (-C) and the isolated repo
# directory (-R).
NBTOOL="$WORK/nbpkg"; mkdir -p "$NBTOOL/root"
fetch -o "$NBTOOL/pkg.tar.gz" \
    "https://github.com/nextbsd/nextbsd-contrib/releases/download/continuous/nextbsd-contrib-pkg-$(uname -m).tar.gz"
tar -C "$NBTOOL/root" -xzf "$NBTOOL/pkg.tar.gz" ./usr/sbin/pkg-static
: > "$NBTOOL/pkg.conf"
NBPKG="$NBTOOL/root/usr/sbin/pkg-static -C $NBTOOL/pkg.conf -R $NBREPO -r $ROOTFS"

# $PKG is every host-side pkg run on the rootfs (the NextBSD-everything
# install and the package-database checks). The NextBSD ABI goes in its
# environment only (with -r, pkg would otherwise derive it from the root):
# ABI=NextBSD:27:<arch>, and OSVERSION=2700000, which pkg requires when ABI is
# set and which every NextBSD package carries. It is not exported: the
# chroot's own pkg (bootstrap.sh) takes the ABI from the rootfs. For
# arm64, aarch64 packages are cross-installed in the x86 VM; nothing from them
# is executed.
export ASSUME_ALWAYS_YES=yes
PKG="env ABI=$PKG_ABI OSVERSION=$NBOSVERSION $NBPKG"
_tabi=$($PKG config ABI) || _tabi=
[ "$_tabi" = "$PKG_ABI" ] || { echo "ERROR: nextbsd-contrib's pkg-static does not know the ABI ${PKG_ABI} (got '${_tabi}')" >&2; exit 1; }

# The packages registered in the rootfs before Gershwin is built; the check
# before makefs proves that none was evicted by a later transaction.
BASE_PKGS="$WORK/base-packages.txt"

assemble_base() {   # steps 1 to 3: the rootfs from packages
echo "==> pkg install NextBSD-everything into rootfs (ABI $PKG_ABI, stamp $IMG_DATE)"

# Darwin /private layout BEFORE anything is installed: etc, var and tmp are
# relative symlinks into private/ from the start, as on Darwin. pkg's database
# and cache then land in private/var through /var, and a package that ships
# /private/... (NextBSD-userland ships /private/var/log/com.apple.launchd)
# lands in the same directories. Laying the tree first and moving var into
# private/ afterwards nested it as private/var/var once a package had created
# private/var, which stranded the NextBSD package database there: the chroot's
# later pkg runs started a fresh database, and the eviction check below then
# reported every NextBSD-* package missing (same fix as nextbsd/nextbsd#544).
mkdir -p "$ROOTFS/private/etc" "$ROOTFS/private/var" "$ROOTFS/private/tmp"
for _pd in etc var tmp; do
    ln -s "private/$_pd" "$ROOTFS/$_pd"
done

$PKG update -f
$PKG install -y NextBSD-everything
[ -x "$ROOTFS/sbin/launchd" ] || { echo "ERROR: NextBSD-everything install produced no /sbin/launchd" >&2; exit 1; }
# The grey boot splash: NextBSD-bootloader-gershwin ships only
# /boot/loader.conf.d/bootsplash.conf with bootsplash_style="grey" (#BEBEBE,
# LoginWindow's root colour), so the splash hands over to the greeter with an
# exact match. Without it the loader and kernel use the built-in black style.
# It is a NextBSD package, so it comes from the NextBSD repo here ($PKG).
# Installed before BASE_PKGS is recorded, so the eviction check below covers
# it, and step 8 copies /boot onto the ISO.
$PKG install -y NextBSD-bootloader-gershwin
[ -f "$ROOTFS/boot/loader.conf.d/bootsplash.conf" ] || { echo "ERROR: NextBSD-bootloader-gershwin installed no /boot/loader.conf.d/bootsplash.conf" >&2; exit 1; }
# What Gershwin is built with and runs on, from the NextBSD repository on
# every arch (nextbsd/nextbsd#1052):
#  - NextBSD-toolchain: clang/lld, gmake, pkgconf and git, so the chroot can
#    clone gershwin-developer in step 5 (NextBSD's base has no compiler);
#  - NextBSD-xlibre: the X server, its input and video drivers, xinit, xauth,
#    xset, setxkbmap and xinput, in /usr/X11, which LoginWindow tries first.
#    It brings NextBSD-mesa, NextBSD-mesa-x11 and NextBSD-xlibs. FreeBSD's
#    xlibre-server, mesa-libs and mesa-dri are built without the Raspberry
#    Pi 5 GPU drivers (v3d, vc4), and pulled FreeBSD's llvm and X libraries
#    into /usr/local beside NextBSD's.
# Gershwin's bootstrap.sh installs the rest of Library/OSSupport/nextbsd.txt
# (NextBSD-gnustep-support, NextBSD-printing-support) in step 5. Installed
# here, before BASE_PKGS is recorded, so the eviction check below covers them.
$PKG install -y NextBSD-toolchain NextBSD-xlibre
[ -x "$ROOTFS/usr/bin/git" ] || { echo "ERROR: NextBSD-toolchain installed no /usr/bin/git" >&2; exit 1; }
[ -x "$ROOTFS/usr/X11/bin/Xorg" ] || { echo "ERROR: NextBSD-xlibre installed no /usr/X11/bin/Xorg" >&2; exit 1; }
if [ "$ABIARCH" = aarch64 ]; then
    [ -f "$ROOTFS/usr/X11/lib/dri/v3d_dri.so" ] || { echo "ERROR: NextBSD-mesa installed no v3d_dri.so" >&2; exit 1; }
fi

# Record exactly what NextBSD-everything laid down, so the pre-makefs check below
# can prove none of it was evicted by the later Gershwin transactions.
# Taken from the rootfs pkg db instead of a hardcoded list so it follows the
# package set (arch-specific packages such as the amd64 kexts included).
$PKG query '%n' | sort > "$BASE_PKGS"
[ -s "$BASE_PKGS" ] || { echo "ERROR: NextBSD-everything install registered no packages" >&2; exit 1; }

# ---------------------------------------------------------------------------
# 2. Runtime skeleton, then seed the pkg-free /etc. (The /etc,/var,/tmp ->
#    private symlinks are laid in step 1, before pkg installs anything.) Lay
#    the admin-owned /etc from nextbsd-overlays (NOT package-owned, so
#    `pkg upgrade` never clobbers accounts/SSH/PAM).
# ---------------------------------------------------------------------------
echo "==> nextbsd-overlays /etc seed (the /private layout was laid in step 1, before pkg)"

OVL="$WORK/nextbsd-overlays"
rm -rf "$OVL"
git clone --depth 1 https://github.com/nextbsd-redux/nextbsd-overlays "$OVL"
cp -R "$OVL/rootfs/." "$ROOTFS/"
chmod 0600 "$ROOTFS/private/etc/master.passwd"
[ -s "$ROOTFS/private/etc/master.passwd" ] || { echo "ERROR: nextbsd-overlays seed produced no master.passwd" >&2; exit 1; }

# launchd -w job-overrides DB dir + /var runtime skeleton (PAM pam_open_session
# needs utx.* or login aborts; locale(1) err()s without /usr/share/locale).
mkdir -p "$ROOTFS/private/var/db/launchd.db/com.apple.launchd"
mkdir -p "$ROOTFS/var/run" "$ROOTFS/var/log" "$ROOTFS/var/db" "$ROOTFS/var/empty" \
         "$ROOTFS/var/tmp" "$ROOTFS/tmp" "$ROOTFS/dev" "$ROOTFS/usr/share/locale"
chmod 1777 "$ROOTFS/tmp" "$ROOTFS/var/tmp"
: > "$ROOTFS/var/run/utx.active"; : > "$ROOTFS/var/log/utx.lastlogin"; : > "$ROOTFS/var/log/utx.log"
chmod 644 "$ROOTFS/var/run/utx.active" "$ROOTFS/var/log/utx.lastlogin" "$ROOTFS/var/log/utx.log"
mkdir -p "$ROOTFS/root"; chmod 0700 "$ROOTFS/root"

# ---------------------------------------------------------------------------
# 3. Regenerate /etc databases + configure pkg repos in the SHIPPED image so
#    the Gershwin chroot build (and a user later) can `pkg install` out of the
#    box, from the NextBSD flat repo only. NextBSD doesn't configure
#    FreeBSD's repository (nextbsd-kernel#376), and neither does this image.
# ---------------------------------------------------------------------------
echo "==> regenerate /etc databases + configure image pkg repos"
chown -RH 0:0 "$ROOTFS/etc" 2>/dev/null || true
pwd_mkdb -p -d "$ROOTFS/etc" "$ROOTFS/etc/master.passwd"
[ -f "$ROOTFS/etc/login.conf" ] && cap_mkdb "$ROOTFS/etc/login.conf"
[ -f "$ROOTFS/usr/share/misc/termcap" ] && cap_mkdb "$ROOTFS/usr/share/misc/termcap" || true
env DESTDIR="$ROOTFS" certctl rehash 2>/dev/null || true

mkdir -p "$ROOTFS/usr/local/etc/pkg/repos"
cat > "$ROOTFS/usr/local/etc/pkg/repos/NextBSD.conf" <<CONF
NextBSD: {
  url: "${PKG_REPO_URL}",
  enabled: yes,
  signature_type: none,
}
CONF
# No /usr/local/etc/pkg.conf: NextBSD's pkg reads /private/etc/pkg.conf.
}   # assemble_base

# Fail the build if any package in the given list is no longer registered in the
# rootfs pkg db. Later pkg transactions run with ASSUME_ALWAYS_YES, so a file
# conflict with a newly pulled-in port silently deinstalls the base package that
# co-owns the path (once shipped an ISO without the kexts, green CI).
assert_pkgs_installed() {
    _missing=""
    while read -r _p; do
        $PKG info -e "$_p" || _missing="$_missing $_p"
    done < "$1"
    if [ -n "$_missing" ]; then
        echo "ERROR: packages evicted from the rootfs during the build (pkg file conflict under ASSUME_ALWAYS_YES?):" >&2
        for _p in $_missing; do echo "  $_p" >&2; done
        exit 1
    fi
}

# Leaves out what is mounted into the rootfs, what is downloaded again anyway,
# and the sources of everything that is not part of the base. The ^ ties a
# pattern to the top: without it bsdtar also leaves out /usr/include/dev.
save_base() {
    echo "==> saving the base snapshot"
    mkdir -p "$BASE_SNAPSHOT_DIR"
    _left_out=
    set -- --exclude '^./dev' --exclude '^./nxb' --exclude '^./nxbt' \
        --exclude '^./private/var/cache' --exclude '^./private/var/db/pkg/repos' \
        --exclude '^./private/etc/resolv.conf'
    for _d in "$ROOTFS"/Developer/Library/Sources/*; do
        case " $BASE_REPOS " in
          *" ${_d##*/} "*) ;;
          *) set -- "$@" --exclude "^./Developer/Library/Sources/${_d##*/}"
             _left_out="$_left_out $_d" ;;
        esac
    done
    tar -C "$ROOTFS" --one-file-system "$@" -cf "$WORK/base.tar" .
    zstd -q -T0 -3 --rm -o "$WORK/base.tar.zst" "$WORK/base.tar"
    cp "$BASE_PKGS" "$BASE_SNAPSHOT_DIR/base-packages.txt"
    echo "$BASE_FINISHED" > "$BASE_SNAPSHOT_DIR/base-finished.txt"
    # Not part of the base: new here too, as in the builds that start from it.
    # Otherwise these files would be in another place of the image than in the
    # next build, and zsync would have to download them again.
    # The names of the repositories have no blanks.
    find $_left_out -type f -exec touch {} +
    # Last, and by its final name only when complete: it makes the snapshot.
    mv "$WORK/base.tar.zst" "$BASE_SNAPSHOT_DIR/rootfs.tar.zst"
    ls -lh "$BASE_SNAPSHOT_DIR"
}

restore_base() {
    echo "==> restoring the base snapshot"
    zstd -q -dc "$BASE_SNAPSHOT_DIR/rootfs.tar.zst" > "$WORK/base.tar"
    tar -C "$ROOTFS" -xpf "$WORK/base.tar"
    rm "$WORK/base.tar"
    mkdir -p "$ROOTFS/dev" "$ROOTFS/private/var/cache/pkg"
    cp "$BASE_SNAPSHOT_DIR/base-packages.txt" "$BASE_PKGS"
    BASE_FINISHED=$(cat "$BASE_SNAPSHOT_DIR/base-finished.txt")
}

if [ -n "$BASE_RESTORED" ]; then
    restore_base
else
    assemble_base
fi

# ---------------------------------------------------------------------------
# 4. Version identity — the SAME /etc/os-release nextbsd-redux/nextbsd build.sh
#    writes (it is NOT shipped by the package or nextbsd-overlays). Two reasons
#    it MUST exist before the chroot build below:
#      - Gershwin's Bootstrap.sh keys its dependency set off `. /etc/os-release`
#        -> $ID. Without it, Bootstrap falls back to `uname -s`, which inside the
#        chroot is the vmactions VM's FreeBSD kernel, NOT NextBSD -> it would pick
#        Library/OSSupport/freebsd.txt and `pkg install mDNSResponder`, which
#        collides with NextBSD's own base mDNSResponder. ID=nextbsd selects
#        nextbsd.txt (which correctly omits it).
#      - It brands the shipped image and gives nextbsd-version a value.
# ---------------------------------------------------------------------------
echo "==> version identity: /etc/os-release (ID=nextbsd) + nextbsd-version"
cat > "$ROOTFS/etc/os-release" <<OSREL
NAME="NextBSD"
PRETTY_NAME="Gershwin on NextBSD ${IMG_DATE}"
ID=nextbsd
ID_LIKE=freebsd
VERSION="${IMG_DATE}"
VERSION_ID="15.1"
HOME_URL="https://nextbsd.org"
OSREL
if [ ! -x "$ROOTFS/bin/nextbsd-version" ]; then
    # Reads the version, so that it is right in an image built from a snapshot.
    cat > "$ROOTFS/bin/nextbsd-version" <<'NBV'
#!/bin/sh
. /etc/os-release
echo "NextBSD $VERSION"
NBV
    chmod 0555 "$ROOTFS/bin/nextbsd-version"
fi

# ---------------------------------------------------------------------------
# 5. Build Gershwin into the rootfs via chroot (network for pkg + git clone).
#    Same flow as the other Gershwin targets; detect_platform() takes the
#    NextBSD path because /usr/lib/system exists in the rootfs. Gershwin's
#    bootstrap.sh installs its Library/OSSupport/nextbsd.txt NextBSD packages;
#    git is NextBSD-toolchain's, installed in step 1.
# ---------------------------------------------------------------------------
echo "==> chroot build: Gershwin -> /System"
# SHALLOW=1: the image keeps the sources but not their git history, which is
# several hundred MB that git packs keep incompressible (see checkout.sh).
mount -t devfs devfs "$ROOTFS/dev"
cp /etc/resolv.conf "$ROOTFS/private/etc/resolv.conf"
if [ -n "$XTOOLS" ]; then
    . "$CWD/xtools.sh"
    xtools_qemu_enter
fi
# PKG_CACHE_HOST_DIR (CI): a directory kept across runs that holds the
# downloaded packages, so the chroot's pkg installs fetch only what
# changed. Unmounted before the cache is purged from the image below.
# The chroot runs on the build VM's FreeBSD kernel, so uname -s says FreeBSD
# and every GNUmakefile that builds a NextBSD-only part (the Sound, Network
# and Energy backends, Menu, gershwin-session) left it out. NextBSD's uname
# takes the target OS from UNAME_s.
CHROOT_ENV="export UNAME_s=NextBSD"
if [ -n "${PKG_CACHE_HOST_DIR:-}" ]; then
    mkdir -p "$PKG_CACHE_HOST_DIR" "$ROOTFS/var/cache/pkg"
    mount -t nullfs "$PKG_CACHE_HOST_DIR" "$ROOTFS/var/cache/pkg"
fi
if [ -n "$BASE_RESTORED" ]; then
    mv "$ROOTFS/Developer" "$ROOTFS/Developer.base"
fi
chroot "$ROOTFS" /bin/sh -eu -c '
    '"$CHROOT_ENV"'
    git clone --depth 1 -b '"$GERSHWIN_REF"' '"$GERSHWIN_REPO"' /Developer
    cd /Developer
    sh Library/Scripts/bootstrap.sh
'
if [ -n "$BASE_RESTORED" ]; then
    mkdir -p "$ROOTFS/Developer/Library/Sources"
    mv "$ROOTFS"/Developer.base/Library/Sources/* "$ROOTFS/Developer/Library/Sources/"
    rm -rf "$ROOTFS/Developer.base"
fi
# The image's compiler is NextBSD-toolchain's (step 1); the cross build swaps
# in the VM's own clang for the Gershwin build only.
if [ -n "$XTOOLS" ]; then
    xtools_cc_enter
fi
if [ -n "$CCACHE_HOST_DIR" ]; then
    . "$CWD/ccache.sh"
    ccache_enter
fi
in_developer() {   # runs $1 in the /Developer of the rootfs
    chroot "$ROOTFS" /bin/sh -eu -c "$CHROOT_ENV
        [ \"\$(uname -s)\" = NextBSD ]
        cd /Developer
        $1"
}
# Everything newer than BASE_FINISHED may differ in the next build. The time is
# noted because rootfs-image.sh puts those files last in the image, where they do
# not move the others: that keeps updates with zsync small.
[ -n "$BASE_RESTORED" ] || BASE_FINISHED=$(date +%s)
CHECKOUT="SHALLOW=1 BRANCH=$GERSHWIN_BRANCH sh Library/Scripts/checkout.sh"
if [ -z "$BASE_SNAPSHOT_DIR" ]; then
    in_developer "$CHECKOUT
        make install"
else
    if [ -n "$BASE_RESTORED" ]; then
        in_developer "SKIP_REPOS='$BASE_REPOS' $CHECKOUT"
    else
        in_developer "$CHECKOUT
            make corelibs"
        BASE_FINISHED=$(date +%s)
        save_base
    fi
    # What "make install" builds after the core libraries, in its order.
    in_developer "make systempreferences filer eau-theme terminal textedit \
        windowmanager components tooling"
fi
if [ -n "$CCACHE_HOST_DIR" ]; then
    ccache_leave
fi
if [ -n "$XTOOLS" ]; then
    xtools_cc_leave
fi
[ -d "$ROOTFS/System/Library" ] || { echo "ERROR: /System was not produced" >&2; exit 1; }

# ---------------------------------------------------------------------------
# FIXME: remove once probonopd/nextbsd-userland zfs-automount-wip and
# cf-runloop-no-spin are merged upstream
#
# Temporary overlay of what the NextBSD packages don't have yet. The parts of
# NextBSD-userland that two branches change are built from them and put over
# the package's files:
#   zfs-automount-wip    ZFS pools on removable media are mounted under
#                        /Volumes: diskarbitrationd, libDiskArbitration, fsutil
#                        and the zfs.fs bundle.
#   cf-runloop-no-spin   CFRunLoop sleeps while it waits, instead of keeping a
#                        processor busy: libCoreFoundation.
#   branches: https://github.com/probonopd/nextbsd-userland
#   upstream: https://github.com/nextbsd/nextbsd-userland
#   PR for cf-runloop-no-spin: https://github.com/nextbsd/nextbsd-userland/pull/811
# Each is pinned to a commit, so that the image does not change with the branch.
# Installed after the last package, which could overwrite it, and after the
# base snapshot is saved, which must not contain it. Only in the amd64 image of
# the dev channel (the nextbsd-dev release).
#
# To remove it, once NextBSD-userland in $PKG_REPO_URL is built with both merged
# branches: delete this block up to "end of FIXME", userland-overlay.sh and
# userland-overlay.patch, which neither branch has yet. The build stops with an error when the package brings zfs.fs itself. Nothing tells
# when the package has the other branch. If that is merged first, delete
# NEXTBSD_USERLAND_CF_REF here, and in userland-overlay.sh all about CF.
# ---------------------------------------------------------------------------
if [ "$CHANNEL" = dev ] && [ -z "$BOARD" ] && [ "$ARCH" = amd64 ]; then
    NEXTBSD_USERLAND_REPO=https://github.com/probonopd/nextbsd-userland
    NEXTBSD_USERLAND_REF=caf6471891f65e5ae02bcb820ead2f1d93662853
    NEXTBSD_USERLAND_CF_REF=7e8e7c2e1259183c8aec0ba79aa4b649ab0d5b76
    echo "==> temporary overlay: nextbsd-userland $NEXTBSD_USERLAND_REF, CoreFoundation $NEXTBSD_USERLAND_CF_REF"
    sh "$CWD/userland-overlay.sh" "$NEXTBSD_USERLAND_REPO" \
        "$NEXTBSD_USERLAND_REF" "$NEXTBSD_USERLAND_CF_REF" \
        "$ROOTFS" "$WORK/userland-overlay"
fi
# end of FIXME

# ---------------------------------------------------------------------------
# 6. Gershwin launchd overlay: loginwindow/gdomap + the D-Bus system
#    bus (base getty stays, and yields the VT to loginwindow).
# ---------------------------------------------------------------------------
echo "==> applying Gershwin launchd overlay (loginwindow alongside getty)"
cp -aR "$CWD/overlays/." "$ROOTFS/"
# Keep NextBSD's base getty job (org.nextbsd.getty). launchd is PID 1 and does
# not read /etc/ttys. On a serial console (comconsole or boot_serial=YES) it
# runs getty on the serial port. Otherwise it waits while
# io.github.gershwin-desktop.loginwindow is loaded, so no VT getty runs at all
# while loginwindow is up; if the greeter job is unloaded, getty takes ttyv0 as
# the text login. loginwindow is the primary GUI greeter.

# D-Bus system bus: the org.freedesktop.dbus-system LaunchDaemon (overlay) runs
# minibus (--system) in the foreground, not the dbus-daemon of the dbus package.
# It needs a machine-id (generate now so every live boot has one) and the
# /var/run/dbus socket dir to exist; the live overlay makes /var writable so the
# socket itself is created at runtime.
echo "==> D-Bus: machine-id + /var/run/dbus socket dir"
chroot "$ROOTFS" /bin/sh -eu -c '
    mkdir -p /var/lib/dbus /var/run/dbus
    [ -s /var/lib/dbus/machine-id ] || uuidgen | tr -d - > /var/lib/dbus/machine-id
'
[ -x "$ROOTFS/System/Library/Tools/minibus" ] || { echo "ERROR: minibus absent -- the gershwin-components install should have installed it" >&2; exit 1; }

# Initialize Gershwin DirectoryServices so loginwindow can authenticate: dscli
# init creates /Local (the local DS node) and /Volumes. dscli ships in
# /System/Library/Tools, only on PATH once GNUstep.sh is sourced -- source it
# first, then init inside the chroot. Must succeed: without it the greeter has
# no directory to auth against.
chroot "$ROOTFS" /bin/sh -c '. /System/Library/Makefiles/GNUstep.sh && dscli init'

# Pre-populate admin user for livecd since dscli does not pre-populate for NextBSD anymore
chroot "$ROOTFS" /bin/sh -c 'mkdir -p /Local/Users/admin'
chroot "$ROOTFS" /bin/sh -c 'chown 5000:5000 /Local/Users/admin'

# NB: create NO user account and never touch /etc/master.passwd. `dscli init`
# above already provisioned the live 'admin' in DirectoryServices (uid/gid 5000,
# noPassword, home /Local/Users/admin) and the greeter authenticates it via
# nss_gershwin, which reads the DirectoryServices plists directly. A pw(8)
# /etc account would be a redundant, conflicting second 'admin' -- Gershwin
# owns the user database, so we leave it entirely to dscli (which also sets
# the correct /Local ownership; we must not disturb it).

# purge the pkg cache before makefs bakes the tree in. Both install phases
# (the NextBSD packages of step 1 and Gershwin's bootstrap.sh) leave the
# downloaded package tarballs + metadata under /var/cache/pkg in the rootfs;
# nothing needs them at runtime, and they otherwise go straight into the
# compressed image. Run in the chroot (devfs still mounted from step 5) so pkg
# operates on the rootfs's own db/cache.
if [ -n "${PKG_CACHE_HOST_DIR:-}" ]; then
    # Packages newer runs no longer use would pile up in the CI cache.
    chroot "$ROOTFS" /bin/sh -eu -c 'pkg clean -y'
    umount "$ROOTFS/var/cache/pkg"
fi
echo "==> pkg clean: purge cached package tarballs from the rootfs"
chroot "$ROOTFS" /bin/sh -eu -c 'pkg clean -ay' || true

# ...and the remote repository catalogues, which `pkg clean` does NOT remove: it
# only empties PKG_CACHEDIR (/var/cache/pkg), while the catalogues sit under
# PKG_DBDIR (/var/db/pkg/repos/<repo>/db). Same build residue, same reasoning as
# the tarballs -- nothing needs them at runtime and pkg refetches them on the
# installed system (REPO_AUTOUPDATE defaults to YES). On gershwin-on-freebsd
# these had grown to 1.66 GiB *each* once the upstream `latest` catalogue
# ballooned, adding ~446 MiB to the compressed image. Path goes through
# private/ because of the Apple /private layout established in step 3; the
# installed-package registry (local.sqlite) lives in PKG_DBDIR too and stays.
rm -rf "$ROOTFS/private/var/db/pkg/repos"

# Deliberately KEEP /Developer (the gershwin-developer clone + its checked-out
# Library/Sources) baked into the rootfs, exactly as gershwin-on-freebsd does:
# it rides along in rootfs.uzip -> the rofs lower layer, so the live desktop
# ships with a full on-disk Developer source tree once cow+rofs are unioned as
# /. It never enters the mfsroot/miniroot (that only copies the fixed tool list
# above), so single-user boot stays tiny. Only the transient resolv.conf goes.
rm -rf "$ROOTFS/private/etc/resolv.conf"
umount "$ROOTFS/dev" || true

# Retire the kld* user CLIs, exactly as nextbsd-redux/nextbsd build.sh does so
# the Gershwin ISO carries the same Apple-shape base: macOS ships kextload/
# kextstat, not kldload. Only the CLI front-ends go; the kld*(2) syscalls stay
# and kext_tools provides the replacements. Harmless if a name is absent.
rm -f "$ROOTFS/sbin/kldload" "$ROOTFS/sbin/kldunload" "$ROOTFS/sbin/kldstat" \
      "$ROOTFS/sbin/kldconfig" "$ROOTFS/usr/sbin/kldxref" \
      "$ROOTFS/usr/lib/debug/usr/sbin/kldxref.debug"

# Normalise ownership of ONLY the launchd overlay we cp'd in from the repo: those
# plists can carry the build user's uid from the rsync'd workspace. Do NOT
# blanket-chown the whole rootfs -- that clobbers the DirectoryServices ownership
# `dscli init` set up (notably /Local/Users/admin -> 5000:5000), which the
# logged-in session needs to write its home; a root-owned home makes the session
# fail to start and X drops back to the greeter. Everything else is already
# root-owned (pkg -r, chroot, and the overlay clones/cp all run as root here).
echo "==> normalising launchd overlay ownership to root:wheel"
chown -R 0:0 "$ROOTFS/System/Library/LaunchDaemons"

# Last chance to catch a package evicted by the Gershwin build.
echo "==> asserting base packages survived the build"
assert_pkgs_installed "$BASE_PKGS"

# FIXME: Remove once the isoboot loader is upstreamed (then the NextBSD packages
# have it). Replace the loader for UEFI, its Lua files and its pictures with the
# one that can also start ISO files from a disk. The ISO itself, the systems
# installed from it and the disks that InstallationAssistant makes for ISO files
# all get it from here. The BIOS loaders are not in the archive, and stay.
if [ "$ARCH" = amd64 ]; then
    echo "==> replacing the loader with the isoboot one"
    fetch -o "$WORK/loader.tgz" "https://github.com/probonopd/nextbsd-freebsd-compat/releases/download/isoboot-test/nextbsd-loader-amd64.tar.gz"
    tar -C "$ROOTFS" -xUof "$WORK/loader.tgz" boot
    grep -q 'isoboot\.default' "$ROOTFS/boot/lua/iso.lua" || { echo "ERROR: that loader does not start ISO files" >&2; exit 1; }
    rm "$WORK/loader.tgz"
fi

# The build's qemu-user binary must not end up on the media.
if [ -n "$XTOOLS" ]; then
    xtools_qemu_leave
fi

# ---------------------------------------------------------------------------
# 8-10. Repackage as a live ISO (nextbsd build.sh step 7 model, verbatim).
# ---------------------------------------------------------------------------
echo "==> live ISO: compact UFS + mkuzip (zstd)"
# --- ISO SIZE REPORT (exact, uncompressed): every installed package by flatsize
#     + the biggest directories that ship in the rootfs. Ground truth for what
#     inflates the image (pkg logs only show aggregate sizes). Non-fatal.
echo "=================== ISO SIZE REPORT (nextbsd) ==================="
echo "--- installed packages by flatsize (MiB, top 40) ---"
chroot "$ROOTFS" pkg query '%sb %n-%v' 2>/dev/null \
  | sort -rn | awk '{printf "  %9.1f  %s\n", $1/1048576, $2}' | head -40 || true
echo "--- total installed (all packages, MiB) ---"
chroot "$ROOTFS" pkg query '%sb' 2>/dev/null \
  | awk '{s+=$1} END{printf "  %9.1f  (n=%d packages)\n", s/1048576, NR}' || true
echo "--- biggest directories in the rootfs (MiB, top 30) ---"
du -sm "$ROOTFS"/usr/local/* "$ROOTFS"/Developer \
       "$ROOTFS"/System "$ROOTFS"/usr/lib "$ROOTFS"/boot 2>/dev/null \
  | sort -rn | head -30 || true
echo "--- inside /usr/local/share (MiB, top 20) ---"
du -sm "$ROOTFS"/usr/local/share/* 2>/dev/null | sort -rn | head -20 || true
echo "--- inside /usr/local/lib (MiB, top 20) ---"
du -sm "$ROOTFS"/usr/local/lib/* 2>/dev/null | sort -rn | head -20 || true
echo "--- rootfs total (MiB) ---"; du -sm "$ROOTFS" 2>/dev/null || true
echo "================================================================"
# Two parts of FreeBSD's sources (matching the base version) are used here: the
# release scripts, to make the ISO, and makefs, which is built with a change of
# ours, see makefs/build.sh. They are kept beside the base snapshot: unpacking
# the whole archive for them takes longer than making the ISO.
SRC="$WORK/freebsd-src"
mkdir -p "$SRC"
FREEBSD_PARTS="${BASE_SNAPSHOT_DIR:-$WORK}/freebsd-parts-${ARCH}-${FREEBSD_VERSION}.tar"
if [ ! -s "$FREEBSD_PARTS" ]; then
    echo "==> fetching FreeBSD ${FREEBSD_VERSION} src.txz for release scripts and makefs"
    fetch -o "$WORK/src.txz" "https://download.freebsd.org/ftp/releases/${ARCH}/${FREEBSD_VERSION}-RELEASE/src.txz"
    set -- usr/src/release usr/src/tools/boot
    for _s in $(sh "$CWD/makefs/build.sh" --sources); do
        set -- "$@" "usr/src/$_s"
    done
    tar -xJf "$WORK/src.txz" -C "$SRC" "$@"
    tar -C "$SRC" -cf "$WORK/freebsd-parts.tar" usr
    mv "$WORK/freebsd-parts.tar" "$FREEBSD_PARTS"
    rm -rf "${SRC:?}/usr" "$WORK/src.txz"
fi
tar -xf "$FREEBSD_PARTS" -C "$SRC"
echo "==> building makefs"
sh "$CWD/makefs/build.sh" "$SRC/usr/src" "$WORK/makefs"

# From here to mkuzip, the image is made so that most of it is the same as in the
# build before: people update an ISO with zsync, which downloads only the parts
# they do not have. Written in the order of the names, 63 MB of changed files
# cost 735 of 969 MB, because they moved all others and every compressed cluster
# came out different. So rootfs-image.sh sorts the files by age and starts
# directories at a cluster, and nothing here may depend on chance or on the
# time. How it was measured: https://github.com/probonopd/deltaupdates
#
# CLUSTER is how much of the file system mkuzip compresses at a time, see below.
CLUSTER=1015808
# From how many bytes on a directory starts at a cluster. Less to download with
# every step down: 24 MB with 4 MB, 14 with 1 MB, 11 with 256 KB. Below that the
# gaps grow and nothing is gained.
ALIGN_FROM=262144
sh "$CWD/rootfs-image.sh" "$ROOTFS" "$WORK/rootfs.iso.ufs" "$BASE_FINISHED" \
    "$WORK/makefs" "$CLUSTER" "$ALIGN_FROM" -o label=NBROOT
# Compress the rootfs with zstd (-A), NOT mkuzip's default zlib: zstd roughly
# doubles the ratio vs zlib on this tree while keeping the fastest on-demand
# geom_uzip decompression at runtime. -d de-duplicates identical clusters.
#
# mkuzip compresses every cluster as an INDEPENDENT zstd frame, so the cluster size
# IS the compressor's window: at mkuzip's 16K default it restarts with an empty
# window every 16 KiB across an 8 GB image and can never reference the identical ELF
# headers/string tables a few clusters away. Two knobs, and they cost very different
# amounts: the LEVEL costs CPU, the CLUSTER is nearly free (wider clusters mean fewer
# of them, so less per-cluster overhead -- it compresses FASTER).
#
# Measured against the real rootfs.iso.ufs, not modeled (the shipped image was pulled
# from the published ISO, decompressed back to raw UFS, and each setting re-run on the
# actual bytes; the then-current setting reproduced the shipped uzip to -0.0%):
#
#     -C 19  -s 128K   2.031 GB    --      188s   <- what we shipped before this change
#     -C 15  -s 128K   2.055 GB   +1.2%     69s   <- LARGER; low level wastes the window
#     -C 15  -s   1M   2.000 GB   -1.5%     48s   <- fastest, if build time is the goal
#     -C 19  -s   1M   1.859 GB   -8.4%    155s   <- smaller AND faster than 128K
#     -A lzma -s  1M   1.745 GB  -14.0%    164s   <- rejected, see below
#
# So a ~1 MiB cluster is strictly better than the 128K it replaces: ~170 MB smaller and
# ~3 min faster in CI.
#
# Why 1044480 and not 1048576: there are TWO ceilings and the tighter one is in mkuzip,
# not the kernel. The kernel caps the *uncompressed* cluster at maxphys (MAX_BLKSZ in
# sys/geom/uzip/g_uzip.c), which would allow a full 1 MiB. But mkuzip additionally
# requires the WORST-CASE COMPRESSED cluster to fit in MAXPHYS -- an incompressible
# cluster grows -- and rejects -s 1048576 outright:
#
#     mkuzip: maximal compressed cluster size 1052672 greater than MAXPHYS 1048576
#
# The overhead it budgets is one 4 KiB page, so the true maximum is 1048576 - 4096 =
# 1044480 (a valid multiple of 512). That is within 0.4% of 1 MiB, so it keeps
# essentially all of the win. Do not "round this up" to 1048576; the build will fail.
#
# CLUSTER is the largest multiple of the file system's 32 KiB blocks below that, so
# that rootfs-image.sh can start a directory at a cluster. A file that changes then
# leaves the clusters of all other directories as they were, and zsync has little to
# download from one image to the next.
#
# Read cost: geom_uzip decompresses a whole cluster to satisfy ANY read, so a wider
# cluster taxes small reads on the live root. Measured over 300 real clusters:
#
#     zstd -C 19  128K   1545 MB/s   median 0.08 ms/cluster   p95 0.15 ms
#     zstd -C 19    1M   1660 MB/s   median 0.62 ms/cluster   p95 1.10 ms
#     lzma          1M    132 MB/s   median 5.99 ms/cluster   p95 17.68 ms
#
# 0.62 ms is an acceptable tax, and zstd's ~1.6 GB/s is ~10x faster than any live
# medium (USB2 ~30 MB/s, USB3 ~100-300 MB/s), so decompression never bottlenecks boot.
#
# lzma IS supported here (geom_uzip decodes it unconditionally; zstd is the one gated
# behind ZSTDIO) and is ~6% smaller at matched settings -- but it decompresses ~12x
# slower, at 132 MB/s, which is the same order as the live medium itself, so it would
# become the boot bottleneck. Note zstd at 1M (0.62 ms) still beats lzma at 128K
# (0.76 ms): zstd with a wide cluster dominates lzma outright. This is the same trade
# Ubuntu made when it moved its live squashfs from xz to zstd. Do not "optimise" this
# back to lzma without re-measuring decompression.
#
# -d de-duplicates identical clusters; -S prints the achieved ratio.
mkuzip -A zstd -C 19 -s "$CLUSTER" -d -S -o "$WORK/rootfs.uzip" "$WORK/rootfs.iso.ufs"
ls -lh "$WORK/rootfs.uzip"

echo "==> staging mfsroot (rootfs tools + lib closure)"
MFS="$WORK/mfsroot"
RF="$ROOTFS"
rm -rf "$MFS"
mkdir -p "$MFS/dev" "$MFS/media" "$MFS/rofs" "$MFS/cow" \
         "$MFS/bin" "$MFS/sbin" "$MFS/lib" "$MFS/libexec"
cp -p "$RF/libexec/ld-elf.so.1" "$MFS/libexec/"
MFS_TOOLS="bin/sh bin/sleep bin/ls sbin/mount sbin/umount sbin/mount_cd9660 sbin/mount_unionfs sbin/mdconfig sbin/sysctl"
for t in $MFS_TOOLS; do
    if [ -f "$RF/$t" ]; then cp -p "$RF/$t" "$MFS/$t"
    else echo "    WARN: mfsroot tool missing in rootfs: $t"; fi
done
needed() { readelf -d "$1" 2>/dev/null | sed -n 's/.*(NEEDED).*\[\(.*\)\].*/\1/p'; }
seen=" "
work=$(for t in $MFS_TOOLS; do [ -f "$MFS/$t" ] && needed "$MFS/$t"; done | sort -u)
while [ -n "$work" ]; do
    nextwork=""
    for so in $work; do
        case "$seen" in *" $so "*) continue ;; esac
        seen="$seen$so "
        src=$(find "$RF/lib" "$RF/usr/lib" /lib /usr/lib -name "$so" 2>/dev/null | head -1)
        if [ -n "$src" ]; then
            cp -p "$src" "$MFS/lib/$so"
            nextwork="$nextwork $(needed "$src")"
        else
            echo "    WARN: mfsroot lib not found: $so"
        fi
    done
    work=$(printf '%s\n' $nextwork | sort -u)
done

cat > "$MFS/init" <<'INITEOF'
#!/bin/sh
# Gershwin/NextBSD live-ISO init. Runs as PID 1 from the preloaded mfsroot,
# assembles an on-demand uzip root + tmpfs/unionfs overlay, then vfs.pivot
# adopts the union as / and execs launchd.
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/libexec
LD_LIBRARY_PATH=/lib
export PATH LD_LIBRARY_PATH

mount -t devfs devfs /dev 2>/dev/null
exec >/dev/console 2>&1
# Routine progress only on verbose boots (boot -v), as the base NextBSD ISO
# does: a normal boot shows the splash with no text. start_init() never passes
# -v to init (only -s), so ask the kernel; -s (single-user) forces it on too.
# Errors and the single-user banner always print.
VERBOSE=; [ "$(sysctl -n debug.bootverbose 2>/dev/null)" != 0 ] && VERBOSE=1
case " $* " in *" -s "*) VERBOSE=1 ;; esac
vlog() { [ -n "$VERBOSE" ] && echo "[init] $*"; return 0; }
vlog "Gershwin/NextBSD live root: assembling overlay"

# Boot media: the cd9660 volume labelled GERSHWIN (mkisoimages.sh -b GERSHWIN),
# whatever it is on -- a burned disc (cd0, cd1, ...) or the image written to a
# USB stick (da0). GEOM_LABEL names it the same either way, so never try a
# bare cdN: an optical drive that attaches before the boot stick, empty or
# holding some other disc, is not the boot medium (nextbsd/nextbsd#381). The
# mfsroot is the root file system, so mountroot never waited for USB or CAM to
# find disks: wait here, retrying until the label's volume mounts and holds
# rootfs.uzip.
MEDIA=/dev/iso9660/GERSHWIN
# Started from a file (the loader's isoboot)? Then only from that one: another
# disk, or what is left of an image once written to this one, may have the same
# label. The loader adds the module with this sysctl only then.
sysctl -n kern.geom.nbiso.disk >/dev/null 2>&1 && MEDIA=/dev/nbiso
MEDIA_WAIT=60
find_media() {
	n=0
	while :; do
		if [ -e "$MEDIA" ] && mount -t cd9660 -o ro "$MEDIA" /media 2>/dev/null; then
			[ -e /media/rootfs.uzip ] && return 0
			umount /media 2>/dev/null
		fi
		n=$((n + 1))
		[ "$n" -ge "$MEDIA_WAIT" ] && return 1
		sleep 1
	done
}
# Without it there is no system to start: say so and hold a shell here, on
# the console, instead of going on into an empty root and panicking with
# "Going nowhere without my init!". Exiting the shell looks again.
until find_media; do
	echo "[init] Gershwin install media not found: no $MEDIA with rootfs.uzip on it."
	echo "[init] labels: $(ls /dev/iso9660 2>/dev/null) | disks: $(sysctl -n kern.disks 2>/dev/null)"
	echo "[init] Connect the Gershwin media, then exit this shell (^D) to look again."
	/bin/sh </dev/console >/dev/console 2>&1
done
vlog "media mounted from $MEDIA; disks: $(sysctl -n kern.disks 2>/dev/null)"

mdconfig -a -t vnode -f /media/rootfs.uzip -u 1
n=0
while [ ! -c /dev/md1.uzip ] && [ "$n" -lt 20 ]; do n=$((n + 1)); sleep 1; done
mount -o ro /dev/md1.uzip /rofs
if [ -e /rofs/sbin ]; then vlog "rofs lower: /rofs/sbin"; else echo "[init] rofs lower: /rofs-EMPTY"; fi

case " $* " in
*" -s "*)
	echo "[init] ==== single-user (miniroot) ===="
	/bin/sh </dev/console >/dev/console 2>&1
	echo "[init] resuming boot to multi-user"
	;;
esac

mount -t tmpfs tmpfs /cow
mount_unionfs /cow /rofs
if [ -e /rofs/sbin/launchd ]; then vlog "union assembled; launchd: /rofs/sbin/launchd"; else echo "[init] union assembled; launchd: launchd-MISSING"; fi
mount -t devfs devfs /rofs/dev

# Its "vfs.pivot: ... -> ..." line is progress (verbose only); errors still print.
if [ -n "$VERBOSE" ]; then sysctl vfs.pivot=/rofs; else sysctl vfs.pivot=/rofs >/dev/null; fi
vlog "pivot complete"
unset LD_LIBRARY_PATH

# When the ISO was started from a file on a disk (the loader's isoboot), the
# partition that file is on becomes /Local, instead of the folder in RAM: what
# users keep there is still there the next time. It is found by where the
# running image is on the disk, never by a name or a label, so that it is not
# the one of another such disk. It has to be made for this, with the contents
# of a /Local at its top: then the image is in Library/Boot/Images. In any
# doubt, or if it can't be written to, /Local stays the one of the image, in
# RAM.
mount_local() {
	[ "$(sysctl -n kern.geom.nbiso.disk 2>/dev/null)" ] || return 0
	# Once all disks are there: is one an exact copy, and may be the one?
	n=0
	while [ "$(sysctl -n vfs.root_mount_hold)" ] && [ $n -lt 15 ]; do
		sleep 1; n=$((n + 1))
	done
	sysctl -n kern.geom.conftxt >/dev/null	# waits until all were looked at
	twin=$(sysctl -n kern.geom.nbiso.twin) || return 0
	if [ "$twin" ]; then
		echo "[init] $twin is a copy of this disk: /Local stays in RAM"
		return 0
	fi
	# The partition of that disk which has the image's first byte; the
	# innermost one, or the disk if it has none.
	part=$(sysctl -n kern.geom.conftxt | awk \
	    -v disk="$(sysctl -n kern.geom.nbiso.disk)" \
	    -v at="$(sysctl -n kern.geom.nbiso.offset)" '
	    on && $1 <= top { on = 0 }
	    $3 == disk { on = 1; top = $1; base[top] = 0; found = $3; next }
	    on && $2 == "PART" && index($3, disk) == 1 {
		for (i = 5; i < NF; i++)
			if ($i == "o")
				base[$1] = base[$1 - 1] + $(i + 1)
		if (at + 0 >= base[$1] && at - base[$1] < $4 + 0)
			found = $3
	    }
	    END { print found }')
	[ -c "/dev/$part" ] || return 0
	type=$(fstyp -u "/dev/$part" 2>/dev/null) || return 0
	dir=$(mktemp -d /tmp/local.XXXXXX) || return 0
	if attach_local ro "$dir"; then
		ours=; [ -d "$dir/Library/Boot/Images" ] && ours=1
		umount "$dir"
		[ -z "$pool" ] || zpool export "$pool"
		if [ "$ours" ] && check_local && attach_local rw "$dir"; then
			if touch "$dir/.writable" && rm "$dir/.writable" &&
			    fill_local "$dir" && umount "$dir" &&
			    { [ "$type" = zfs ] || attach_local rw /Local; } &&
			    { [ "$type" != zfs ] || mount -t zfs "$pool" /Local; }
			then
				[ "$type" != zfs ] || tell_pool
				vlog "/Local is $part ($type)"
			else
				echo "[init] can't write to $part: /Local stays in RAM"
				umount "$dir" 2>/dev/null
				[ -z "$pool" ] || zpool export "$pool"
			fi
		fi
	fi
	rmdir "$dir" 2>/dev/null
}

# attach_local ro|rw DIRECTORY: mount $part there. Sets pool for ZFS.
attach_local() {
	pool=
	case $type in
	ufs)	mount -t ufs -o "$1,noatime" "/dev/$part" "$2" ;;
	zfs)	label=$(zdb -l "/dev/$part") || return 1
		# A pool of this one partition only.
		case $label in *"type: 'mirror'"*|*"type: 'raidz'"*) return 1;; esac
		case $label in *"vdev_children: 1"*) ;; *) return 1 ;; esac
		name=$(echo "$label" |
		    sed -n "s/^    name: '\(.*\)'\$/\1/p" | head -1)
		[ -n "$name" ] || return 1
		ro=off; [ "$1" = ro ] && ro=on
		zpool import -f -N -d "/dev/$part" -o cachefile=none \
		    -o readonly=$ro "$name" || return 1
		pool=$name
		mount -t zfs "$pool" "$2" && return 0
		zpool export "$pool"; pool=
		return 1 ;;
	# FAT and exFAT have no owners: root's files and the user's would be the
	# same, and the login window rejects its settings there.
	*)	return 1 ;;
	esac
}

# A mounted pool doesn't say which disk it is on. Tell diskarbitrationd, or it
# would try to mount it again, and Filer report that it can't be read.
# Not in /var/run, which launchctl empties before the daemon starts.
tell_pool() {
	guid=$(echo "$label" | awk '$1 == "pool_guid:" { print $2; exit }')
	(umask 077; printf '%s\t%s\t/Local\t/dev/%s\n' "$guid" "$pool" \
	    "$part" >/var/db/diskarbitrationd.zfs)
}

# The computer may have been switched off while it was in use.
check_local() {
	[ "$type" = ufs ] || return 0
	fsck_ffs -p "/dev/$part" >/dev/null 2>&1 && return 0
	echo "[init] $part has errors: /Local stays in RAM"
	return 1
}

# The first time, give it what the image has in /Local: its users and the
# folders. The list of users comes last, as it tells that the rest is there.
fill_local() {
	users=Library/DirectoryServices/Users.plist
	[ ! -e "$1/$users" ] || return 0
	tar -C /Local --numeric-owner --exclude "./$users" -cf - . |
	    tar -C "$1" -xpkf - --numeric-owner || return 1
	cp -p "/Local/$users" "$1/$users.new" && sync && mv "$1/$users.new" "$1/$users"
}
if [ -n "$VERBOSE" ]; then mount_local; else mount_local 2>/dev/null; fi

vlog "exec launchd"
# Hand launchd no open console: otherwise launchd and every job without its own
# log path inherit the console as stdio and write over the splash. launchd
# opens the console itself on verbose boots (nextbsd/nextbsd#599).
exec </dev/null >/dev/null 2>&1
exec /sbin/launchd
# exec failed: stdio now points at /dev/null, so reopen the console for the
# message, and keep PID 1 alive.
exec >/dev/console 2>&1
echo "[init] FATAL: exec /sbin/launchd failed ($?)"
while : ; do sleep 60; done
INITEOF
chmod 0755 "$MFS/init"
chown -R 0:0 "$MFS"
makefs -t ffs -B little -o version=2,label=MFSROOT -b 3m "$WORK/mfsroot.img" "$MFS"

echo "==> assembling ISO staging tree"
ISOROOT="$WORK/isoroot"
rm -rf "$ISOROOT"
mkdir -p "$ISOROOT/boot/loader.conf.d" "$ISOROOT/etc"
cp -R "$ROOTFS/boot/." "$ISOROOT/boot/"
# cdboot is the BIOS El Torito boot block — amd64 only; arm64 ISOs are UEFI-only
# (booted from loader.efi via the ESP El Torito image). Require cdboot only when
# it exists; loader.efi is required on both (matches nextbsd build.sh).
_isoreq="loader.efi"
[ -f "$ISOROOT/boot/cdboot" ] && _isoreq="cdboot loader.efi"
for f in $_isoreq; do
    [ -f "$ISOROOT/boot/$f" ] || { echo "ERROR: live ISO needs rootfs/boot/$f" >&2; exit 1; }
done
cp "$WORK/mfsroot.img" "$ISOROOT/boot/mfsroot.img"
for f in passwd group master.passwd; do
    [ -f "$ROOTFS/etc/$f" ] && cp "$ROOTFS/etc/$f" "$ISOROOT/etc/$f"
done
cat > "$ISOROOT/boot/loader.conf.d/zz-live.conf" <<'LIVEEOF'
# Gershwin/NextBSD live ISO: tiny mfsroot assembles an on-demand compressed root + overlay.
mfsroot_load="YES"
mfsroot_type="md_image"
mfsroot_name="/boot/mfsroot.img"
init_path="/init"
vfs.root.mountfrom="ufs:/dev/md0"
LIVEEOF
cp "$WORK/rootfs.uzip" "$ISOROOT/rootfs.uzip"

# The ISO itself needs no order or alignment for zsync: it stores files as they
# are, from a sector of 2048 bytes, the block size of the .zsync file, and all of
# them but rootfs.uzip are the same from build to build.
#
# The stock release scripts of FreeBSD (matching the base version), exactly as
# nextbsd-redux/nextbsd does — the full tree resolves mkisoimages.sh's relative
# sources (scripts/tools.subr, tools/boot/install-boot.sh).
MKISO=$(find "$SRC" -path "*/release/${ARCH}/mkisoimages.sh" 2>/dev/null | head -1)
[ -n "$MKISO" ] || { echo "ERROR: mkisoimages.sh not found in src.txz" >&2; exit 1; }

# TARGET: mkisoimages.sh names the ESP's fallback loader after
# ${TARGET:-$(uname -m)}; without it an aarch64 ISO built in the amd64 VM gets
# bootx64.efi and no arm64 firmware boots it (nextbsd/nextbsd#360).
echo "==> mkisoimages.sh: bootable cd9660"
env TARGET="$ARCH" sh "$MKISO" -b "$LABEL" "$OUT/$ISO_NAME" "$ISOROOT"
ls -lh "$OUT/$ISO_NAME"
echo "==> DONE: $ISO_NAME"

# After the ISO: rpi5-image.sh adds Pi-only settings to the rootfs (the
# kernel.RPI5 loader choice, the grow flag) that a generic aarch64 ISO must
# not carry. The ISO's intermediates go first to leave the VM disk room.
if [ "$BOARD" = rpi5 ]; then
    rm -rf "$ISOROOT" "$MFS" "$SRC" "$WORK/src.txz" \
        "$WORK/rootfs.iso.ufs" "$WORK/rootfs.uzip" "$WORK/mfsroot.img"
    . "$CWD/rpi5-image.sh"
fi
