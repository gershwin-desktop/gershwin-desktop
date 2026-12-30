#!/bin/sh
#
# Gershwin-on-NetBSD build script
#
# Builds the Gershwin live ISO on NetBSD. Run it as root on a NetBSD host of
# the release it targets (CI: vmactions/netbsd-vm).
#
# Nearly everything on the ISO is an existing binary, so a build is mostly
# download and copy (the boot loaders are the exception, see
# build_boot_loaders):
#   - the NetBSD release sets (base system, kernel, native X11)
#   - pkgsrc binary packages (gershwin-developer's Library/OSSupport/netbsd.txt,
#     plus pkglist.txt)
#   - Gershwin itself: a prebuilt /System tarball when GERSHWIN_SYSTEM names
#     one (a file or an https URL), otherwise compiled from source in the
#     image with gershwin-developer, which is the slow path.
#
# Layout of the ISO (see stage1.rc for how it boots):
#   /boot, /boot.cfg, /netbsd    NetBSD's boot loader (BIOS and UEFI) + GENERIC
#   /stage1.fs                   small memory disk root: /rescue + stage1.rc +
#                                the firmware drivers load while attaching
#   /gershwin.img                the live system: vndcompress(1)ed FFS image
#
# The same file written to a USB stick boots too. Firmware does not look for a
# CD's boot records there, so make_usb_bootable adds a GPT with two partitions:
#   1  the EFI boot image the ISO already contains
#   2  behind the ISO, a small FFS with a second copy of the boot files

set -e -u

# --- Configuration ---
NETBSD_RELEASE="${NETBSD_RELEASE:-$(uname -r | cut -d_ -f1)}"
NETBSD_ARCH="${NETBSD_ARCH:-amd64}"
# The pkgsrc binaries Gershwin is built against. A prebuilt /System must come
# from the same branch: ICU and ffmpeg change their library names between
# quarters.
PKGSRC_BRANCH="${PKGSRC_BRANCH:-11.0_2026Q4}"
CHANNEL="${CHANNEL:-}"   # release channel (rc/dev) infixed into the ISO name when set
GERSHWIN_REF="${GERSHWIN_REF:-main}"
GERSHWIN_BRANCH="${GERSHWIN_BRANCH:-}"
GERSHWIN_SYSTEM="${GERSHWIN_SYSTEM:-}"
# The boot splash, a kernel module for exactly this NetBSD release, built by
# bootsplash/build.sh. Without it the ISO boots with text.
BOOTSPLASH_KMOD="${BOOTSPLASH_KMOD:-$(cd "$(dirname "$0")" && pwd)/bootsplash/bootsplash.kmod}"
# A kernel module against a hang with Intel graphics, built by
# i915guard/build.sh. The ISO works without it, but not with all Intel chips.
I915GUARD_KMOD="${I915GUARD_KMOD:-$(cd "$(dirname "$0")" && pwd)/i915guard/i915guard.kmod}"
# A kernel module against a hang when X starts in BIOS mode, built by
# mtrrsync/build.sh. The ISO works without it, but not reliably in BIOS mode.
MTRRSYNC_KMOD="${MTRRSYNC_KMOD:-$(cd "$(dirname "$0")" && pwd)/mtrrsync/mtrrsync.kmod}"
# Packages of gershwin-developer's Library/OSSupport/netbsd.txt that only a
# build of Gershwin needs (an extended regular expression, whole names).
BUILD_ONLY_PACKAGES='gmake|cmake|git-base|autoconf|automake|libtool-base|pkgconf|clang|lld|wget'
WORKDIR="${WORKDIR:-/usr/obj/gershwin-netbsd}"

case "${NETBSD_ARCH}" in
    amd64) ARCH_STR="x86_64"; PKG_ARCH="x86_64" ;;
    *) echo "unsupported architecture: ${NETBSD_ARCH}" >&2; exit 1 ;;
esac

SETS_URL="${SETS_URL:-https://cdn.NetBSD.org/pub/NetBSD/NetBSD-${NETBSD_RELEASE}/${NETBSD_ARCH}/binary/sets}"
SRC_URL="${SRC_URL:-https://cdn.NetBSD.org/pub/NetBSD/NetBSD-${NETBSD_RELEASE}/source/sets}"
PKG_PATH="${PKG_PATH:-https://cdn.NetBSD.org/pub/pkgsrc/packages/NetBSD/${PKG_ARCH}/${PKGSRC_BRANCH}/All}"
export PKG_PATH

# What goes into the live system. Without the compiler sets (comp, xcomp)
# unless Gershwin is compiled in the image; no manual pages, games or tests.
# rescue is there because the init of the memory disk is the one from /rescue,
# and that one runs the image's /etc/rc with /rescue/sh.
SETS="base etc rescue modules xbase xetc xfont xserver gpufw"
[ -n "${GERSHWIN_SYSTEM}" ] || SETS="${SETS} comp xcomp"

HERE="$(cd "$(dirname "$0")" && pwd)"
SETS_DIR="${WORKDIR}/sets"
ROOT="${WORKDIR}/root"
STAGE1="${WORKDIR}/stage1"
CD_ROOT="${WORKDIR}/cd_root"
LOADER="${WORKDIR}/loader"
ISO_DIR="${WORKDIR}/iso"
IMAGE_NAME_PREFIX="gershwin-on-netbsd"

PATH="/sbin:/usr/sbin:/bin:/usr/bin:/usr/pkg/sbin:/usr/pkg/bin:${PATH}"
export PATH

log() {
    printf "\033[1;32m%s [BUILD]\033[0m %s\n" "$(date '+%H:%M:%S')" "$*"
}

error() {
    printf "\033[1;31m%s [ERROR]\033[0m %s\n" "$(date '+%H:%M:%S')" "$*" >&2
    exit 1
}

[ "$(id -u)" -eq 0 ] || error "This script must be run as root."
[ "$(uname -s)" = "NetBSD" ] || error "This script must be run on NetBSD."

# Run a command in the image. A proxy of the build host (and the certificate
# it needs) is passed on, so the script also works behind one.
in_root() {
    chroot "${ROOT}" /usr/bin/env -i \
        HOME=/root TERM="${TERM:-vt100}" \
        PATH=/sbin:/usr/sbin:/bin:/usr/bin:/usr/pkg/sbin:/usr/pkg/bin:/usr/X11R7/bin \
        PKG_PATH="${PKG_PATH}" \
        ${HTTPS_PROXY:+HTTPS_PROXY="${HTTPS_PROXY}" https_proxy="${HTTPS_PROXY}"} \
        ${HTTP_PROXY:+HTTP_PROXY="${HTTP_PROXY}" http_proxy="${HTTP_PROXY}"} \
        "$@"
}

unmount_root() {
    umount "${ROOT}/proc" 2>/dev/null || true
    umount "${ROOT}/kern" 2>/dev/null || true
    umount "${ROOT}/dev/pts" 2>/dev/null || true
    umount "${LOADER}/dev" 2>/dev/null || true
}
trap unmount_root EXIT INT TERM

mount_root() {
    mount -t ptyfs ptyfs "${ROOT}/dev/pts" 2>/dev/null || true
    mount -t kernfs kernfs "${ROOT}/kern" 2>/dev/null || true
    mount -t procfs -o linux procfs "${ROOT}/proc" 2>/dev/null || true
}

# --- Build stages ---

setup_workspace() {
    log "Preparing workspace at ${WORKDIR}..."
    unmount_root
    for dir in "${ROOT}" "${STAGE1}" "${CD_ROOT}" "${LOADER}"; do
        if [ -d "${dir}" ]; then
            chflags -R noschg "${dir}" 2>/dev/null || true
            rm -rf "${dir}"
        fi
    done
    mkdir -p "${SETS_DIR}" "${ROOT}" "${STAGE1}" "${CD_ROOT}" "${ISO_DIR}"
}

fetch_sets() {
    log "Fetching NetBSD ${NETBSD_RELEASE}/${NETBSD_ARCH} sets..."
    for set in ${SETS} kern-GENERIC rescue; do
        if [ ! -s "${SETS_DIR}/${set}.tar.xz" ]; then
            ftp -V -o "${SETS_DIR}/${set}.tar.xz.part" "${SETS_URL}/${set}.tar.xz" ||
                error "cannot fetch ${set}.tar.xz"
            mv "${SETS_DIR}/${set}.tar.xz.part" "${SETS_DIR}/${set}.tar.xz"
        fi
    done
}

install_base_system() {
    log "Extracting sets: ${SETS}"
    for set in ${SETS}; do
        tar -xpJf "${SETS_DIR}/${set}.tar.xz" -C "${ROOT}"
    done
    ( cd "${ROOT}/dev" && sh ./MAKEDEV all )
    mkdir -p "${ROOT}/kern" "${ROOT}/proc"
}

install_packages() {
    log "Installing pkgsrc binary packages from ${PKG_PATH}..."
    cp /etc/resolv.conf "${ROOT}/etc/resolv.conf"
    # The certificates of the build host, in case it trusts a proxy.
    if [ -d /etc/openssl/certs ]; then
        rm -rf "${WORKDIR}/certs.orig"
        mv "${ROOT}/etc/openssl/certs" "${WORKDIR}/certs.orig"
        cp -RpL /etc/openssl/certs "${ROOT}/etc/openssl/certs"
    fi
    mount_root
    in_root pkg_add pkgin
    echo "${PKG_PATH}" > "${ROOT}/usr/pkg/etc/pkgin/repositories.conf"
    in_root pkgin -y update
    # The libraries Gershwin links are listed once, in gershwin-developer
    # (Library/OSSupport/netbsd.txt, what its own build installs). With a
    # prebuilt /System the compilers and build tools on that list stay out
    # of the image.
    ossupport="${WORKDIR}/ossupport-netbsd.txt"
    rm -f "${ossupport}"
    ftp -V -o "${ossupport}" \
        "https://raw.githubusercontent.com/gershwin-desktop/gershwin-developer/${GERSHWIN_REF}/Library/OSSupport/netbsd.txt" ||
        rm -f "${ossupport}"
    [ -s "${ossupport}" ] || error "cannot fetch gershwin-developer's Library/OSSupport/netbsd.txt"
    if [ -n "${GERSHWIN_SYSTEM}" ]; then
        packages=$(grep -v '^#' "${ossupport}" | grep -vxE "${BUILD_ONLY_PACKAGES}")
    else
        packages=$(grep -v '^#' "${ossupport}")
    fi
    # shellcheck disable=SC2046,SC2086
    in_root pkgin -y install ${packages} $(grep -v '^#' "${HERE}/pkglist.txt")
}

install_gershwin_prebuilt() {
    log "Installing prebuilt Gershwin from ${GERSHWIN_SYSTEM}..."
    case "${GERSHWIN_SYSTEM}" in
        http://*|https://*)
            ftp -V -o "${WORKDIR}/system.txz" "${GERSHWIN_SYSTEM}" ||
                error "cannot fetch ${GERSHWIN_SYSTEM}"
            tarball="${WORKDIR}/system.txz" ;;
        *)  tarball="${GERSHWIN_SYSTEM}" ;;
    esac
    [ -s "${tarball}" ] || error "no such file: ${tarball}"
    tar -xpJf "${tarball}" -C "${ROOT}"
    # The tarball carries the ids of the machine it was built on.
    chown -R 0:0 "${ROOT}/System"
    [ -f "${ROOT}/System/Library/Makefiles/GNUstep.sh" ] ||
        error "${GERSHWIN_SYSTEM} does not contain /System"
}

build_gershwin_from_source() {
    log "Building Gershwin from source (gershwin-developer ${GERSHWIN_REF})..."
    in_root pkgin -y install git-base
    in_root git clone --depth 1 -b "${GERSHWIN_REF}" \
        https://github.com/gershwin-desktop/gershwin-developer /Developer
    in_root sh -c "/Developer/Library/Scripts/bootstrap.sh"
    in_root sh -c "SHALLOW=1 PINNED=1 BRANCH=\"${GERSHWIN_BRANCH}\" /Developer/Library/Scripts/checkout.sh"
    in_root sh -c "cd /Developer && SELF_UPDATE=0 BRANCH=\"${GERSHWIN_BRANCH}\" make install"
}

configure_system() {
    log "Configuring the live system..."

    cat > "${ROOT}/etc/fstab" <<'EOF'
# The live system: / is a read-only image, set up by the memory disk the
# kernel boots from (stage1.rc) before init chroots here.
kernfs		/kern		kernfs	rw
ptyfs		/dev/pts	ptyfs	rw
procfs		/proc		procfs	rw,linux
tmpfs		/var/shm	tmpfs	rw,-m1777,-sram%25
EOF

    # No swap: fstab above lists none, and NetBSD does not pick up swap
    # partitions of internal disks by itself. no_swap=YES says it is on purpose.
    cat >> "${ROOT}/etc/rc.conf" <<'EOF'

# Gershwin live system
rc_configured=YES
hostname=gershwin
critical_filesystems_local=""
fsck_flags="-n"
no_swap=YES
savecore=NO
clear_tmp=NO
dhcpcd=YES
dhcpcd_flags="-qb"
wscons=YES
dbus=YES
avahidaemon=YES
gdomap=YES
loginwindow=YES
gershwinbluetooth=YES
sshd=NO
postfix=NO
cron=NO
inetd=NO
virecover=NO
makemandb=NO
update_motd=NO
EOF

    # The run-time linker only knows /usr/lib. /System/Library/Libraries
    # stays out of this list: it holds Gershwin's own libdbus-1, which only
    # Gershwin programs may load (GNUstep.sh puts it on LD_LIBRARY_PATH for
    # them); the D-Bus tools from pkgsrc need the real one.
    cat > "${ROOT}/etc/ld.so.conf" <<'EOF'
/usr/pkg/lib
/usr/X11R7/lib
EOF

    # rc.d/modules loads what modules.conf names, long before X starts.
    if [ -s "${MTRRSYNC_KMOD}" ]; then
        moddir="${ROOT}/stand/${NETBSD_ARCH}/${NETBSD_RELEASE}/modules/mtrrsync"
        mkdir -p "${moddir}"
        install -m 444 "${MTRRSYNC_KMOD}" "${moddir}/mtrrsync.kmod"
        echo mtrrsync >> "${ROOT}/etc/modules.conf"
    else
        log "No mtrrsync: ${MTRRSYNC_KMOD} does not exist"
    fi

    # wsdisplay hands the console to X on a virtual screen of its own.
    sed -i.orig -e 's/^#screen\([ 	]*[1-4][ 	]\)/screen\1/' "${ROOT}/etc/wscons.conf"
    rm -f "${ROOT}/etc/wscons.conf.orig"

    # Replaces the hostname above with the model of the computer.
    mkdir -p "${ROOT}/etc/rc.conf.d"
    install -m 644 "${HERE}/overlays/etc/rc.conf.d/network" "${ROOT}/etc/rc.conf.d/network"

    # The stock rc.d/root would unmount what stage1.rc mounted.
    cp "${HERE}/overlays/etc/rc.d/root" "${ROOT}/etc/rc.d/root"
    chmod 555 "${ROOT}/etc/rc.d/root"

    mkdir -p "${ROOT}/Local/Library/Preferences" "${ROOT}/home"
    echo "${ISO_NAME}" > "${ROOT}/.iso"
}

configure_gershwin() {
    log "Configuring Gershwin..."

    # pkgsrc leaves its rc.d scripts in share/examples.
    for script in dbus avahidaemon; do
        cp "${ROOT}/usr/pkg/share/examples/rc.d/${script}" "${ROOT}/etc/rc.d/${script}"
        chmod 555 "${ROOT}/etc/rc.d/${script}"
    done
    for script in gdomap loginwindow gershwinbluetooth; do
        cp "${HERE}/overlays/etc/rc.d/${script}" "${ROOT}/etc/rc.d/${script}"
        chmod 555 "${ROOT}/etc/rc.d/${script}"
    done

    # LoginWindow looks for the X server where FreeBSD and Linux have it.
    mkdir -p "${ROOT}/usr/local/bin"
    ln -sf /usr/X11R7/bin/X "${ROOT}/usr/local/bin/X"

    # nsdispatch(3) dlopens the bare name, and ld.elf_so looks in /usr/lib.
    ln -sf /System/Library/Libraries/nss_gershwin.so.0 "${ROOT}/usr/lib/nss_gershwin.so.0"

    log "Initializing Directory Services..."
    in_root sh -c ". /System/Library/Makefiles/GNUstep.sh && dscli init"

    # sudo without a password for the admin group. dscli init wrote a rule
    # that asks for one; sudoers.d is read in name order and the last match wins.
    echo '%admin ALL=(ALL) NOPASSWD: ALL' > "${ROOT}/usr/pkg/etc/sudoers.d/gershwin-live"
    chmod 440 "${ROOT}/usr/pkg/etc/sudoers.d/gershwin-live"
    in_root visudo -c
    in_root sudo -l -U admin | grep -q 'NOPASSWD: ALL' ||
        error "admin cannot use sudo without a password"

    # Log the built-in admin in without a password.
    cat > "${ROOT}/Local/Library/Preferences/LoginWindow.plist" <<'EOF'
{
    lastLoggedInUser = admin;
    lastSession = "/System/Library/Scripts/Gershwin.sh";
}
EOF
}

cleanup_root() {
    unmount_root
    rm -f "${ROOT}/etc/resolv.conf"
    if [ -d "${WORKDIR}/certs.orig" ]; then
        rm -rf "${ROOT}/etc/openssl/certs"
        mv "${WORKDIR}/certs.orig" "${ROOT}/etc/openssl/certs"
    fi
    rm -rf "${ROOT}/var/db/pkgin/cache" "${ROOT}/var/tmp/"* "${ROOT}/tmp/"*
    # The device nodes come from the memory disk (stage1.rc).
    find "${ROOT}/dev" -mindepth 1 -maxdepth 1 ! -name 'MAKEDEV*' -exec rm -rf {} +
    mkdir -p "${ROOT}/dev/pts"
}

# The kernel opens firmware files on its own root, the memory disk, never in
# the chroot init runs the live system in. Many drivers (iwm, bwfm, radeon,
# nouveau, ...) do that once, while they attach, before stage1.rc has mounted
# anything, so their files must be on the memory disk itself. The directories
# left out here are large and only read later (iwn and qat when the device is
# brought up, amdgpu is a module that is not loaded at boot); for those,
# stage1.rc points hw.firmware.path at the image.
install_stage1_firmware() {
    mkdir -p "${STAGE1}/libdata/firmware"
    for dir in "${ROOT}"/libdata/firmware/* "${ROOT}"/usr/libdata/firmware/*; do
        case "${dir##*/}" in amdgpu|if_iwn|qat) continue ;; esac
        cp -R "${dir}" "${STAGE1}/libdata/firmware/"
    done
    [ -s "${STAGE1}/libdata/firmware/if_iwm/iwlwifi-8265-22.ucode" ] ||
        error "the firmware is missing from the memory disk"
}

build_stage1() {
    log "Building the memory disk root..."
    tar -xpJf "${SETS_DIR}/rescue.tar.xz" -C "${STAGE1}"
    mkdir -p "${STAGE1}/bin" "${STAGE1}/sbin" "${STAGE1}/dev" "${STAGE1}/etc" \
        "${STAGE1}/media" "${STAGE1}/ro" "${STAGE1}/rw" "${STAGE1}/tmp"
    # The kernel loads its modules from /stand of its own root, this one.
    ln -s ro/stand "${STAGE1}/stand"
    ln "${STAGE1}/rescue/sh" "${STAGE1}/bin/sh"
    ln "${STAGE1}/rescue/init" "${STAGE1}/sbin/init"
    cp "${ROOT}/dev/MAKEDEV" "${STAGE1}/dev/MAKEDEV"
    ( cd "${STAGE1}/dev" && sh ./MAKEDEV all )
    install -m 555 "${HERE}/stage1.rc" "${STAGE1}/etc/rc"
    install -m 444 "${HERE}/stage1.profile" "${STAGE1}/etc/profile"
    install_stage1_firmware
    makefs -t ffs -o version=1 -f 10% -b 2m "${WORKDIR}/stage1.ffs" "${STAGE1}"
    # The kernel maps itself and the memory disk into 96 MB (NKL2_KIMG_ENTRIES
    # in amd64's pmap_private.h) and does not boot when they need more.
    stage1_mb=$(($(stat -f %z "${WORKDIR}/stage1.ffs") / 1048576))
    log "Memory disk: ${stage1_mb} MB"
    [ "${stage1_mb}" -le 58 ] || error "the memory disk is too large to boot (${stage1_mb} MB, at most 58)"
    # The boot loader unpacks it.
    gzip -9 -c "${WORKDIR}/stage1.ffs" > "${CD_ROOT}/stage1.fs"
}

build_root_image() {
    log "Creating the root image..."
    makefs -t ffs -o version=2 -f 2% -b 2% "${WORKDIR}/root.ffs" "${ROOT}"
    log "Compressing the root image..."
    vndcompress -c "${WORKDIR}/root.ffs" "${CD_ROOT}/gershwin.img"
    rm -f "${WORKDIR}/root.ffs"
    ls -lh "${CD_ROOT}/gershwin.img"
}

# Build NetBSD's boot loaders with patches/ applied; this is the one part of
# the system that is not the released binary. In a chroot, so that it does not
# matter what the build host has installed.
#   efiboot-iso-on-usb.patch  some EFI firmware starts a USB stick from the El
#                             Torito boot image, as if it were a CD; the
#                             released loader then finds no kernel
#   efiboot-native-resolution.patch
#                             start in the screen's own resolution instead of
#                             1024x768 (what X gets without a DRM driver)
#   boot-quiet.patch          show the menu only when a key is pressed within
#                             the timeout, and no countdown or memory ranges
build_boot_loaders() {
    log "Building the boot loaders..."
    for set in base comp; do
        [ -s "${SETS_DIR}/${set}.tar.xz" ] ||
            ftp -V -o "${SETS_DIR}/${set}.tar.xz" "${SETS_URL}/${set}.tar.xz" ||
            error "cannot fetch ${set}.tar.xz"
    done
    [ -s "${SETS_DIR}/syssrc.tgz" ] ||
        ftp -V -o "${SETS_DIR}/syssrc.tgz" "${SRC_URL}/syssrc.tgz" ||
        error "cannot fetch syssrc.tgz"
    mkdir -p "${LOADER}"
    for set in base comp; do
        tar -xpJf "${SETS_DIR}/${set}.tar.xz" -C "${LOADER}"
    done
    tar -xpzf "${SETS_DIR}/syssrc.tgz" -C "${LOADER}"
    for patch in "${HERE}"/patches/*.patch; do
        ( cd "${LOADER}/usr/src" && patch -p1 < "${patch}" ) || error "${patch} does not apply"
    done
    mount_null /dev "${LOADER}/dev"
    for dir in boot/biosboot efiboot/bootx64 efiboot/bootia32; do
        chroot "${LOADER}" /usr/bin/env -i PATH=/bin:/usr/bin:/sbin:/usr/sbin \
            sh -c "cd /usr/src/sys/arch/i386/stand/${dir} && make USETOOLS=no MKMAN=no dependall" \
            > "${WORKDIR}/loader.log" 2>&1 ||
            { tail -50 "${WORKDIR}/loader.log"; error "building ${dir} failed"; }
    done
    umount "${LOADER}/dev"
}

# Print the little-endian 32 bit number at byte $2 of file $1.
le32_at() {
    dd if="$1" bs=1 skip="$2" count=4 2>/dev/null | hexdump -e '1/4 "%u"'
}

# Make the ISO $1 bootable from a USB stick, in BIOS and in EFI, without
# changing how it boots as a CD: the GPT lives in the system area that
# ISO 9660 leaves unused, everything else goes behind the ISO.
make_usb_bootable() {
    log "Making the ISO bootable from USB..."
    iso="$1"
    mdec="${ROOT}/usr/mdec"

    # Where makefs put efiboot.img: the second entry of the El Torito boot
    # catalog, which the boot record in (2048 byte) sector 17 points to.
    catalog=$(le32_at "${iso}" $((17 * 2048 + 71)))
    efi_start=$(($(le32_at "${iso}" $((catalog * 2048 + 96 + 8))) * 4))
    efi_size=$(($(stat -f %z "${WORKDIR}/efiboot.img") / 512))
    dd if="${iso}" bs=512 skip="${efi_start}" count="${efi_size}" 2>/dev/null |
        cmp - "${WORKDIR}/efiboot.img" || error "efiboot.img is not where the boot catalog says"

    # The partition both boot loaders take boot.cfg and the kernel from.
    rm -rf "${WORKDIR}/usbboot"
    mkdir -p "${WORKDIR}/usbboot"
    for file in boot boot.cfg netbsd stage1.fs bootsplash.kmod i915guard.kmod; do
        [ -f "${CD_ROOT}/${file}" ] || continue
        cp "${CD_ROOT}/${file}" "${WORKDIR}/usbboot/${file}"
    done
    makefs -t ffs -o version=1 -b 5% -f 10 "${WORKDIR}/usbboot.ffs" "${WORKDIR}/usbboot"
    installboot -v -m "${NETBSD_ARCH}" "${WORKDIR}/usbboot.ffs" "${mdec}/bootxx_ffsv1"

    # Both ends on a 1 MB boundary; the last MB holds the backup GPT.
    mb=1048576
    boot_mb=$((($(stat -f %z "${iso}") + mb - 1) / mb))
    boot_size_mb=$((($(stat -f %z "${WORKDIR}/usbboot.ffs") + mb - 1) / mb))
    dd if="${WORKDIR}/usbboot.ffs" of="${iso}" bs="${mb}" seek="${boot_mb}" conv=notrunc 2>/dev/null
    dd if=/dev/zero of="${iso}" bs="${mb}" seek=$((boot_mb + boot_size_mb)) count=1 conv=notrunc 2>/dev/null

    gpt create "${iso}"
    gpt add -i 1 -b "${efi_start}" -s "${efi_size}" -t efi -l EFIBOOT "${iso}"
    gpt add -i 2 -b $((boot_mb * 2048)) -s $((boot_size_mb * 2048)) -t ffs -l GERSHWINBOOT "${iso}"
    # bootme is what NetBSD's boot loaders look for. The active flag on the
    # protective MBR partition is for BIOSes that skip disks without one.
    gpt set -a bootme -i 2 "${iso}"
    gpt biosboot -A -c "${mdec}/gptmbr.bin" -i 2 "${iso}"
    gpt show "${iso}"
}

generate_iso() {
    log "Preparing the boot files..."
    tar -xpJf "${SETS_DIR}/kern-GENERIC.tar.xz" -C "${CD_ROOT}"
    gzip -9 -c "${CD_ROOT}/netbsd" > "${CD_ROOT}/netbsd.gz"
    mv "${CD_ROOT}/netbsd.gz" "${CD_ROOT}/netbsd"
    stand="${LOADER}/usr/src/sys/arch/i386/stand"
    cp "${stand}/boot/biosboot/boot" "${CD_ROOT}/boot"
    cp "${ROOT}/usr/mdec/bootxx_cd9660" "${WORKDIR}/bootxx_cd9660"
    cp "${HERE}/boot.cfg" "${CD_ROOT}/boot.cfg"
    if [ -s "${BOOTSPLASH_KMOD}" ]; then
        cp "${BOOTSPLASH_KMOD}" "${CD_ROOT}/bootsplash.kmod"
    else
        log "No boot splash: ${BOOTSPLASH_KMOD} does not exist"
        sed -i.orig -e '/without splash/d' -e 's/vesa [^;]*;//' -e 's/load \/bootsplash.kmod;//' "${CD_ROOT}/boot.cfg"
        rm -f "${CD_ROOT}/boot.cfg.orig"
    fi
    if [ -s "${I915GUARD_KMOD}" ]; then
        cp "${I915GUARD_KMOD}" "${CD_ROOT}/i915guard.kmod"
    else
        log "No i915guard: ${I915GUARD_KMOD} does not exist"
        sed -i.orig -e 's/load \/i915guard.kmod;//' "${CD_ROOT}/boot.cfg"
        rm -f "${CD_ROOT}/boot.cfg.orig"
    fi
    echo "${ISO_NAME}" > "${CD_ROOT}/.iso"

    # UEFI: an El Torito FAT image with NetBSD's EFI boot loader, which then
    # reads boot.cfg and the kernel from the ISO 9660 file system.
    rm -rf "${WORKDIR}/efi"
    mkdir -p "${WORKDIR}/efi/EFI/BOOT" "${WORKDIR}/efi/EFI/NetBSD"
    cp "${stand}/efiboot/bootx64/bootx64.efi" "${stand}/efiboot/bootia32/bootia32.efi" \
        "${WORKDIR}/efi/EFI/BOOT/"
    # Its own boot.cfg: it has no vesa command, firmware sets the video mode.
    sed -e 's/vesa [^;]*;//' "${CD_ROOT}/boot.cfg" > "${WORKDIR}/efi/EFI/NetBSD/boot.cfg"
    rm -f "${WORKDIR}/efiboot.img"
    makefs -t msdos -o volume_label=EFIBOOT -s 2880k \
        "${WORKDIR}/efiboot.img" "${WORKDIR}/efi"

    log "Generating the ISO image..."
    ISO_PATH="${ISO_DIR}/${ISO_NAME}"
    ( cd "${WORKDIR}" && makefs -t cd9660 \
        -o 'bootimage=i386;bootxx_cd9660,no-emul-boot' \
        -o 'bootimage=efi;efiboot.img,no-emul-boot,platformid=efi' \
        -o rockridge -o label=GERSHWIN \
        "${ISO_PATH}" "${CD_ROOT}" )
    make_usb_bootable "${ISO_PATH}"
    log "ISO created at: ${ISO_PATH}"
    ls -lh "${ISO_PATH}"
}

# --- Main ---
ISO_NAME="${IMAGE_NAME_PREFIX}-${CHANNEL:+${CHANNEL}-}$(date -u +%Y%m%d%H%M%S)-${ARCH_STR}.iso"

install_gershwin() {
    if [ -n "${GERSHWIN_SYSTEM}" ]; then
        install_gershwin_prebuilt
    else
        build_gershwin_from_source
    fi
}

# BUILD_STEPS runs a part of the build only, for working on this script.
for step in ${BUILD_STEPS:-setup_workspace fetch_sets install_base_system \
    install_packages install_gershwin configure_system configure_gershwin \
    cleanup_root build_stage1 build_root_image \
    build_boot_loaders generate_iso}; do
    "${step}"
done

log "Build complete!"
