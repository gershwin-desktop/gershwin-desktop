#!/bin/sh
#
# Build the Gershwin live ISO for OpenBSD.
#
# Runs as root on an OpenBSD host of the same release (CI: vmactions/openbsd-vm).
# To keep the build short it uses existing binaries wherever it can:
#
#   - the OpenBSD release sets as published, plus the errata patches (syspatch)
#     that the build host has installed
#   - the objects of the release's GENERIC.MP kernel, linked once more together
#     with a boot splash (see bootsplash/); no kernel source is compiled
#   - binary packages installed with pkg_add; the list is gershwin-developer's
#     Library/OSSupport/openbsd.txt
#   - the firmware packages of OpenBSD, installed with fw_update
#   - a prebuilt Gershwin /System tree (system.tgz from the gershwin-developer
#     OpenBSD CI job) when GERSHWIN_SYSTEM_TGZ names one; only without it is
#     Gershwin compiled from source inside the image
#
# Layout of the live system: the ISO 9660 file system (Rock Ridge) of the
# medium is the root file system, mounted read-only by the kernel itself.
# /usr and /System are zstd-compressed squashfs images on it (usr.sqfs,
# System.sqfs). OpenBSD has no compressed file system in the kernel, so they
# are mounted through FUSE by squashfuse, which is compiled here as a static
# program for /sbin. /etc/rc sources /etc/rc.live early, which mounts the
# images and copies /dev, /etc, /var, /root, /home and /Local into memory
# file systems (see resources/rc.live).
#
# /usr/local is an image of its own (local.sqfs), mounted on /usr/.local. In its
# place there is a memory file system with a shadow tree: real directories full
# of symbolic links to the files in /usr/.local. That is what makes pkg_add work
# without a union file system, which OpenBSD does not have.
#
# /etc/firmware is not copied: it is on the medium a second time as /firmware
# (the same data, stored once), and the copy of /etc has a symbolic link to it.
# It cannot be in a compressed image, since the boot loader (CPU microcode) and
# the kernel (graphics, Wi-Fi) read it before anything but the medium is mounted.
#
# The image boots from a CD and, written as it is to a USB stick, from there
# too, each with BIOS and UEFI (see resources/usbboot.pl). It never uses swap,
# neither on the medium nor on the disks of the machine.
#
# Environment:
#   CHANNEL              rc | dev, infixed into the ISO name (unset: no infix)
#   GERSHWIN_SYSTEM_TGZ  path of a prebuilt /System tarball (tar.gz)
#   GERSHWIN_REF         gershwin-developer ref: package list, and source when
#                        compiling (default main)
#   GERSHWIN_BRANCH      source-repo branch for checkout.sh, when compiling
#   OPENBSD_MIRROR       default: /etc/installurl or https://cdn.openbsd.org/pub/OpenBSD
#   WORKDIR              default /home/gershwin-build (needs about 8 GB)
#   OUTDIR               default $WORKDIR/iso
#   SPLASH               1 (default) | 0: the stock kernel, without boot splash
#   SPLASH_TEXT          the words on the boot splash (default OpenBSD)
#   STAGES               default "fetch root packages gershwin configure iso"

set -e

HERE=$(cd "$(dirname "$0")" && pwd)
RES="${HERE}/resources"

CHANNEL="${CHANNEL:-}"
GERSHWIN_SYSTEM_TGZ="${GERSHWIN_SYSTEM_TGZ:-}"
GERSHWIN_REF="${GERSHWIN_REF:-main}"
GERSHWIN_BRANCH="${GERSHWIN_BRANCH:-}"
WORKDIR="${WORKDIR:-/home/gershwin-build}"
OUTDIR="${OUTDIR:-${WORKDIR}/iso}"
SPLASH="${SPLASH:-1}"
SPLASH_TEXT="${SPLASH_TEXT:-OpenBSD}"
STAGES="${STAGES:-fetch root packages gershwin configure iso}"

[ "$(uname -s)" = OpenBSD ] || { echo "This script must run on OpenBSD" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || { echo "This script must run as root" >&2; exit 1; }

REL=$(uname -r)                       # 7.8
RELS=$(echo "$REL" | tr -d .)         # 78
ARCH=$(uname -m)                      # amd64
case "$ARCH" in
amd64) ARCH_STR=x86_64 ;;
arm64) ARCH_STR=aarch64 ;;
*) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

if [ -z "${OPENBSD_MIRROR:-}" ]; then
	OPENBSD_MIRROR=$(cat /etc/installurl 2>/dev/null || true)
	OPENBSD_MIRROR="${OPENBSD_MIRROR:-https://cdn.openbsd.org/pub/OpenBSD}"
fi
RELURL="${OPENBSD_MIRROR}/${REL}/${ARCH}"
# The splash knows the consoles of amd64 only
[ "$ARCH" = amd64 ] || SPLASH=0

DIST="${WORKDIR}/dist"
ROOT="${WORKDIR}/root"
SETS="base xbase xshare xfont xserv man"
# Without a prebuilt /System the image compiles Gershwin and needs the compiler
[ -n "$GERSHWIN_SYSTEM_TGZ" ] || SETS="$SETS comp"

# Packages of gershwin-developer's Library/OSSupport/openbsd.txt that the live
# system does not need (build tools), as an extended regular expression
BUILD_ONLY_PKGS="gmake|cmake|git|autoconf|automake|libtool|wget|libXrandr"
OSSUPPORT_URL="https://raw.githubusercontent.com/gershwin-desktop/gershwin-developer/${GERSHWIN_REF}/Library/OSSupport/openbsd.txt"

# Firmware that OpenBSD may not include in its release sets, for the hardware
# of desktop and notebook PCs: every package that the release's kernel for this
# architecture has a driver for, except those for servers and virtual machines
# (amdsev, ice, vmm). In this order: CPU microcode, graphics, cameras, Wi-Fi.
FIRMWARE="amd intel
    amdgpu inteldrm radeondrm
    uvideo
    acx athn bwfm bwi ipw iwi iwm iwn iwx malo mtw otus pgt qwx uath upgt wpi"

# squashfuse: mounts the squashfs images in the live system
SQUASHFUSE_VERSION=0.6.1
SQUASHFUSE_SHA256=7b18a58c40a3161b5c329ae925b72336b5316941f906b446b8ed6c5a90989f8c
SQUASHFUSE_URL="https://github.com/vasi/squashfuse/releases/download/${SQUASHFUSE_VERSION}/squashfuse-${SQUASHFUSE_VERSION}.tar.gz"

log() { echo "==> $*"; }

# Errata patches installed on the build host, oldest first
SYSPATCHES=$(syspatch -l 2>/dev/null | sort | tr '\n' ' ')
SYSPATCHES="${SYSPATCHES% }"
log "Build host: $(sysctl -n kern.version | head -1)"
log "Host errata patches: ${SYSPATCHES:-none}"

in_root() { chroot "$ROOT" /bin/sh -c "$1"; }

has_stage() { case " $STAGES " in *" $1 "*) return 0 ;; esac; return 1; }

# --- fetch: release sets, kernel and boot loaders, verified with signify ----
stage_fetch() {
	mkdir -p "$DIST"
	cd "$DIST"
	if [ ! -s ossupport-openbsd.txt ]; then
		log "Fetching the package list from gershwin-developer (${GERSHWIN_REF})"
		ftp -V -o ossupport-openbsd.txt.part "$OSSUPPORT_URL"
		mv ossupport-openbsd.txt.part ossupport-openbsd.txt
	fi
	_f="squashfuse-${SQUASHFUSE_VERSION}.tar.gz"
	if [ ! -s "$_f" ]; then
		log "Fetching $_f"
		ftp -V -o "$_f.part" "$SQUASHFUSE_URL"
		mv "$_f.part" "$_f"
	fi
	[ "$(sha256 -q "$_f")" = "$SQUASHFUSE_SHA256" ] ||
	    { echo "Checksum mismatch for $_f" >&2; exit 1; }
	_files="SHA256.sig bsd.mp cdbr cdboot BOOTX64.EFI BOOTIA32.EFI"
	for _s in $SETS; do _files="$_files ${_s}${RELS}.tgz"; done
	for _f in $_files; do
		[ -s "$_f" ] && continue
		log "Fetching $_f"
		ftp -V -o "$_f.part" "${RELURL}/$_f"
		mv "$_f.part" "$_f"
	done
	log "Verifying the release files"
	# shellcheck disable=SC2086
	signify -C -q -p "/etc/signify/openbsd-${RELS}-base.pub" -x SHA256.sig \
	    $(echo "$_files" | sed 's/SHA256.sig//')

	# The kernel's headers, for the boot splash
	if [ "$SPLASH" = 1 ]; then
		mkdir -p "${DIST}/src"
		cd "${DIST}/src"
		for _f in SHA256.sig sys.tar.gz; do
			[ -s "$_f" ] && continue
			log "Fetching $_f (kernel source)"
			ftp -V -o "$_f.part" "${OPENBSD_MIRROR}/${REL}/$_f"
			mv "$_f.part" "$_f"
		done
		signify -C -q -p "/etc/signify/openbsd-${RELS}-base.pub" -x SHA256.sig sys.tar.gz
	fi

	# The same errata patches as the build host has (see stage_root)
	[ -n "$SYSPATCHES" ] || return 0
	mkdir -p "${DIST}/syspatch"
	cd "${DIST}/syspatch"
	_files=""
	for _p in $SYSPATCHES; do _files="$_files syspatch${RELS}-${_p}.tgz"; done
	for _f in SHA256.sig $_files; do
		[ -s "$_f" ] && [ "$_f" != SHA256.sig ] && continue
		log "Fetching syspatch/$_f"
		ftp -V -o "$_f.part" "${OPENBSD_MIRROR}/syspatch/${REL}/${ARCH}/$_f"
		mv "$_f.part" "$_f"
	done
	log "Verifying the errata patches"
	# shellcheck disable=SC2086
	signify -C -q -p "/etc/signify/openbsd-${RELS}-syspatch.pub" -x SHA256.sig $_files
}

# --- root: unpack the sets into the future root file system -----------------
stage_root() {
	# The tree holds device nodes and setuid programs and is chrooted into
	_fs=$(df -P "$WORKDIR" | awk 'NR==2 {print $6}')
	if mount | grep " on ${_fs} type " | grep -Eq 'nodev|nosuid'; then
		log "Remounting ${_fs} with dev,suid"
		mount -u -o dev,suid "$_fs"
	fi

	if [ -d "$ROOT" ]; then
		log "Removing the previous root tree"
		chflags -R noschg "$ROOT" 2>/dev/null || true
		rm -rf "$ROOT"
	fi
	mkdir -p "$ROOT"
	for _s in $SETS; do
		log "Unpacking ${_s}${RELS}.tgz"
		tar -xzphf "${DIST}/${_s}${RELS}.tgz" -C "$ROOT"
	done
	log "Unpacking /etc"
	tar -xzphf "${ROOT}/var/sysmerge/etc.tgz" -C "$ROOT"
	tar -xzphf "${ROOT}/var/sysmerge/xetc.tgz" -C "$ROOT"

	# Bring the tree to the errata level of the build host. This is more than
	# good practice: errata change the pledge(2) promises, and programs of
	# the plain release then fail on a patched kernel ("pledge: Invalid
	# argument"), so the chroot steps below need matching programs. The live
	# system gets the matching kernel for the same reason.
	for _p in $SYSPATCHES; do
		log "Applying errata patch ${_p}"
		tar -xzphf "${DIST}/syspatch/syspatch${RELS}-${_p}.tgz" -C "$ROOT"
	done

	log "Creating device nodes"
	(cd "${ROOT}/dev" && sh ./MAKEDEV all)

	if [ -n "$SYSPATCHES" ] && sysctl -n kern.version | grep -q 'GENERIC\.MP'; then
		log "Using the build host's patched GENERIC.MP kernel"
		install -o root -g wheel -m 700 /bsd "${ROOT}/bsd"
	else
		install -o root -g wheel -m 700 "${DIST}/bsd.mp" "${ROOT}/bsd"
	fi
	if [ "$SPLASH" = 1 ]; then splash_kernel; fi
	# Package scripts run programs that need libraries from /usr/local/lib
	mkdir -p "${ROOT}/usr/local/lib"
	in_root "ldconfig /usr/X11R6/lib /usr/local/lib"
}

# --- splash: link the kernel's own objects with the boot splash --------------
# The objects are the kit in the base set with which an installed system links
# itself a new kernel at every boot. Errata patches replace some of them.
splash_kernel() {
	_relink="${ROOT}/usr/share/relink"
	_kit="${WORKDIR}/kernel"
	log "Linking the kernel with the boot splash"
	rm -rf "$_kit"
	mkdir -p "${_kit}/src"
	tar -xzf "${_relink}/kernel.tgz" -C "$_kit"
	if [ -d "${_relink}/kernel/GENERIC.MP" ]; then
		cp "${_relink}/kernel/GENERIC.MP/"* "${_kit}/GENERIC.MP/"
	fi
	tar -xzf "${DIST}/src/sys.tar.gz" -C "${_kit}/src"
	TMPDIR="$WORKDIR" sh "${HERE}/bootsplash/build.sh" "${_kit}/src/sys" \
	    "${_kit}/GENERIC.MP" "${_kit}/bsd" "$SPLASH_TEXT"
	install -o root -g wheel -m 700 "${_kit}/bsd" "${ROOT}/bsd"
	rm -rf "$_kit"
}

# --- packages: pkg_add inside the tree ---------------------------------------
stage_packages() {
	cp /etc/resolv.conf "${ROOT}/etc/resolv.conf"
	echo "$OPENBSD_MIRROR" >"${ROOT}/etc/installurl"
	# The package list is gershwin-developer's own (Library/OSSupport/openbsd.txt
	# at the ref the system was built from), minus what is only needed to
	# compile Gershwin and libXrandr, which OpenBSD has in the xbase set.
	_pkgs=$(sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "${DIST}/ossupport-openbsd.txt" |
	    grep -Ev "^(${BUILD_ONLY_PKGS})(-[0-9].*)?\$" | tr '\n' ' ')
	[ -n "$_pkgs" ] || { echo "Empty package list" >&2; exit 1; }
	log "Installing packages: $_pkgs"
	in_root "http_proxy='${http_proxy:-}' https_proxy='${https_proxy:-}' pkg_add -I $_pkgs"
	in_root "ldconfig /usr/X11R6/lib /usr/local/lib"

	# fw_update verifies the packages with the release's firmware key. It takes
	# the release from the boot messages, which the image does not have.
	log "Installing firmware:" $FIRMWARE
	sysctl -n kern.version >"${ROOT}/tmp/dmesg"
	in_root "http_proxy='${http_proxy:-}' https_proxy='${https_proxy:-}' fw_update -v -D /tmp/dmesg $(echo $FIRMWARE)"
	rm -f "${ROOT}/tmp/dmesg"
	# fw_update succeeds even when it has not found a package
	for _fw in $FIRMWARE; do
		ls -d "${ROOT}/var/db/pkg/${_fw}-firmware-"* >/dev/null ||
		    { echo "Firmware for ${_fw} is not installed" >&2; exit 1; }
	done
}

# --- gershwin: prebuilt /System, or compile ----------------------------------
stage_gershwin() {
	# /Developer holds the sources, as in the images of the other systems.
	# --depth 1 and SHALLOW=1: the image keeps the sources but not their git
	# history, which is several hundred MB nobody on a live system reads.
	log "Cloning the Gershwin sources (gershwin-developer ${GERSHWIN_REF})"
	in_root "http_proxy='${http_proxy:-}' https_proxy='${https_proxy:-}' pkg_add -I git"
	in_root "rm -rf /Developer && git clone --depth 1 -b '${GERSHWIN_REF}' https://github.com/gershwin-desktop/gershwin-developer.git /Developer"
	if [ -n "$GERSHWIN_SYSTEM_TGZ" ]; then
		in_root "SHALLOW=1 PINNED=1 BRANCH='${GERSHWIN_BRANCH}' /Developer/Library/Scripts/checkout.sh"
		log "Installing the prebuilt Gershwin system from $GERSHWIN_SYSTEM_TGZ"
		rm -rf "${ROOT}/System"
		tar -xzpf "$GERSHWIN_SYSTEM_TGZ" -C "$ROOT"
		chown -R root:wheel "${ROOT}/System"
	else
		log "Compiling Gershwin (ref ${GERSHWIN_REF}); this takes a long time"
		in_root "/Developer/Library/Scripts/bootstrap.sh"
		in_root "SHALLOW=1 PINNED=1 BRANCH='${GERSHWIN_BRANCH}' /Developer/Library/Scripts/checkout.sh"
		in_root "cd /Developer && make install"
	fi
	[ -x "${ROOT}/System/Library/Tools/LoginWindow" ] ||
	    { echo "No LoginWindow in the Gershwin system" >&2; exit 1; }

	log "Checking that every Gershwin binary finds its shared libraries"
	cat >"${ROOT}/tmp/lddcheck.sh" <<'EOF'
. /System/Library/Makefiles/GNUstep.sh
find /System -type f -perm -0100 -size +8 2>/dev/null | while read -r f; do
	ldd "$f" 2>&1 | sed -n "s|.*can't load library '\\(.*\\)'.*|$f: \\1|p"
done
EOF
	_missing=$(in_root "sh /tmp/lddcheck.sh" | sort -u)
	rm -f "${ROOT}/tmp/lddcheck.sh"
	if [ -n "$_missing" ]; then
		echo "$_missing" | head -50
		echo "Unresolved shared libraries: add the packages to gershwin-developer Library/OSSupport/openbsd.txt" >&2
		exit 1
	fi
}

# --- configure: users, services, live boot hook ------------------------------
stage_configure() {
	log "Configuring the live system"

	echo gershwin >"${ROOT}/etc/myname"
	# Programs such as sudo look up the name of the machine; without this
	# they wait for the name server
	printf '127.0.0.1\tlocalhost gershwin\n::1\t\tlocalhost gershwin\n' >"${ROOT}/etc/hosts"
	# fsck and mount refuse an empty fstab
	echo "# Gershwin live system: no disk file systems" >"${ROOT}/etc/fstab"
	rm -f "${ROOT}/etc/resolv.conf"

	# The built-in admin account (no password), as dscli creates it elsewhere.
	# OpenBSD has no name service switch, so it is a real passwd entry too.
	in_root "groupinfo -e admin || groupadd -g 5000 admin"
	in_root "userinfo -e admin || useradd -u 5000 -g admin -G wheel,operator -c Administrator -d /Local/Users/admin -s /bin/sh -p '' admin"
	# dscli init writes the directory plists; on OpenBSD it stops with an
	# error after that, at the sudoers step it has no rule for
	in_root ". /System/Library/Makefiles/GNUstep.sh && dscli init" || true
	[ -f "${ROOT}/Local/Library/DirectoryServices/Users.plist" ] ||
	    { echo "dscli init did not create the directory" >&2; exit 1; }
	mkdir -p "${ROOT}/Local/Users/admin" "${ROOT}/Local/Library/Preferences"
	chown 5000:5000 "${ROOT}/Local/Users/admin"
	cat >"${ROOT}/Local/Library/Preferences/LoginWindow.plist" <<'EOF'
{
    lastLoggedInUser = admin;
    lastSession = "/System/Library/Scripts/Gershwin.sh";
}
EOF
	echo "permit nopass keepenv :admin" >"${ROOT}/etc/doas.conf"

	# The same for sudo. The file is the one that dscli init writes on other
	# systems; like there, sudo finds the Gershwin tools and their libraries.
	[ -u "${ROOT}/usr/local/bin/sudo" ] ||
	    { echo "sudo is not installed: is it in ${OSSUPPORT_URL}?" >&2; exit 1; }
	mkdir -p "${ROOT}/etc/sudoers.d"
	rm -f "${ROOT}/etc/sudoers.d/gershwin"
	_path=$(in_root ". /System/Library/Makefiles/GNUstep.sh && echo \"\$PATH\"")
	cat >"${ROOT}/etc/sudoers.d/gershwin" <<EOF
# Gershwin live system: members of admin run everything without a password
Defaults secure_path="${_path}"
Defaults env_keep += "LD_LIBRARY_PATH GNUSTEP_MAKEFILES GNUSTEP_USER_ROOT GNUSTEP_LOCAL_ROOT GNUSTEP_NETWORK_ROOT GNUSTEP_SYSTEM_ROOT LIBRARY_COMBO GNUSTEP_HOST GNUSTEP_HOST_CPU GNUSTEP_HOST_OS GNUSTEP_HOST_VENDOR"
%admin ALL = (ALL) NOPASSWD: SETENV: ALL
EOF
	chown root:wheel "${ROOT}/etc/sudoers.d/gershwin"
	chmod 440 "${ROOT}/etc/sudoers.d/gershwin"
	# The package's own sudoers does not read that directory
	grep -q '^[@#]includedir /etc/sudoers.d' "${ROOT}/etc/sudoers" ||
	    echo "@includedir /etc/sudoers.d" >>"${ROOT}/etc/sudoers"
	in_root "visudo -c"
	in_root "su -l admin -c 'sudo -n id -u'" | grep -qx 0 ||
	    { echo "sudo does not work for admin" >&2; exit 1; }

	# LoginWindow authenticates through PAM service "login"; OpenBSD itself
	# does not use PAM, so this policy concerns LoginWindow only.
	mkdir -p "${ROOT}/etc/pam.d"
	_pamdir=$(dirname "$(find "${ROOT}/usr/local/lib" -name 'pam_permit.so*' | head -1)")
	_pamdir="${_pamdir#"${ROOT}"}"
	for _svc in login other; do
		cat >"${ROOT}/etc/pam.d/${_svc}" <<EOF
auth      required  ${_pamdir}/pam_permit.so
account   required  ${_pamdir}/pam_permit.so
session   required  ${_pamdir}/pam_permit.so
password  required  ${_pamdir}/pam_permit.so
EOF
	done

	# LoginWindow.sh makes these setuid at every start so that users can shut
	# down from the menu; on the read-only medium it has to be done here
	for _bin in halt reboot shutdown; do
		chmod 5755 "${ROOT}/sbin/${_bin}"
	done

	# LoginWindow starts the X server as /usr/local/bin/Xorg
	ln -sf /usr/X11R6/bin/Xorg "${ROOT}/usr/local/bin/Xorg"

	install -o root -g wheel -m 555 "${RES}/rc.d/loginwindow" "${RES}/rc.d/gdomap" "${ROOT}/etc/rc.d/"
	install -o root -g wheel -m 555 "${RES}/loginwindow-start" \
	    "${ROOT}/usr/local/libexec/gershwin-loginwindow-start"
	cat >"${ROOT}/etc/rc.conf.local" <<'EOF'
# Gershwin live system
library_aslr=NO
pkg_scripts="messagebus avahi_daemon cupsd gdomap loginwindow"
EOF
	# The audio drivers start at half of their (logarithmic) range, which is
	# barely audible on many notebooks
	cat >"${ROOT}/etc/rc.local" <<'EOF'
# Gershwin live system: sound on, at a volume one can hear
sndioctl -q output.mute=0 >/dev/null 2>&1
sndioctl -q output.level=0.75 >/dev/null 2>&1
EOF
	grep -q allowaperture "${ROOT}/etc/sysctl.conf" 2>/dev/null ||
	    cat >>"${ROOT}/etc/sysctl.conf" <<'EOF'
# X on machines without a DRM driver (vesa)
machdep.allowaperture=2
EOF
	# A short boot> prompt: any key stops the timeout, then "boot -s" starts
	# in single user mode. The boot loader only counts full clock seconds, so
	# 2 means one to two seconds; 1 could be over before a key is pressed.
	cat >"${ROOT}/etc/boot.conf" <<'EOF'
set image /bsd
set timeout 2
EOF

	# The live hook. /etc/rc unmounts everything but the root and then mounts
	# what fstab lists; the live system creates its memory file systems at
	# that point instead.
	install -o root -g wheel -m 644 "${RES}/rc.live" "${ROOT}/etc/rc.live"
	install -o root -g wheel -m 555 "${RES}/shadowtree.pl" "${ROOT}/usr/libexec/gershwin-shadowtree"
	if ! grep -q rc.live "${ROOT}/etc/rc"; then
		sed 's|^umount -a >/dev/null 2>&1$|. /etc/rc.live|' "${ROOT}/etc/rc" >"${ROOT}/etc/rc.new"
		grep -q '^\. /etc/rc.live$' "${ROOT}/etc/rc.new" ||
		    { echo "Could not hook rc.live into /etc/rc" >&2; exit 1; }
		cat "${ROOT}/etc/rc.new" >"${ROOT}/etc/rc"
		rm -f "${ROOT}/etc/rc.new"
	fi
	# No disk file systems to check
	: >"${ROOT}/fastboot"
	ln -sf /usr/share/zoneinfo/UTC "${ROOT}/etc/localtime"

	# Nothing can be relinked on a read-only system, and the installer
	# leftovers are not needed
	rm -rf "${ROOT}/usr/share/relink" "${ROOT}/var/sysmerge" "${ROOT}/etc/rc.firsttime"
	rm -rf "${ROOT}/tmp/"* "${ROOT}/var/tmp/"*
	rm -f "${ROOT}/var/run/LoginWindow.autologin"
	mkdir -p "${ROOT}/Volumes" "${ROOT}/Network"

	# GitHub release assets are limited to 2 GB and nothing on the medium is
	# compressed. An image made from the prebuilt /System has no compiler,
	# so the static libraries and headers of the packages (about 1 GB) are
	# of no use there.
	if [ -n "$GERSHWIN_SYSTEM_TGZ" ]; then
		log "Removing static libraries, headers and package documentation"
		find "${ROOT}/usr/lib" "${ROOT}/usr/X11R6/lib" "${ROOT}/usr/local/lib" \
		    -type f -name '*.a' -exec rm -f {} +
		rm -rf "${ROOT}/usr/local/include" "${ROOT}/usr/X11R6/include" \
		    "${ROOT}/usr/local/share/doc" "${ROOT}/usr/local/share/gtk-doc" \
		    "${ROOT}/usr/local/share/gir-1.0"
	fi
}

# --- iso: BIOS + UEFI bootable ISO 9660 image, for CD and USB stick ----------
# Compile squashfuse on the build host as a static program: in the live
# system it has to run before /usr, and with it every shared library, exists.
build_squashfuse() {
	_src="${WORKDIR}/squashfuse-${SQUASHFUSE_VERSION}"
	if [ ! -x "${_src}/squashfuse" ]; then
		log "Compiling squashfuse ${SQUASHFUSE_VERSION}"
		[ -e /usr/local/lib/libzstd.a ] || pkg_add -I zstd
		rm -rf "$_src"
		tar -xzf "${DIST}/squashfuse-${SQUASHFUSE_VERSION}.tar.gz" -C "$WORKDIR"
		# Two OpenBSD specifics, see the patch: directory entries must
		# not carry offsets, and files are read without being opened
		patch -s -d "$_src" -p0 <"${RES}/squashfuse-openbsd.patch"
		(cd "$_src" &&
		    ./configure --disable-demo --disable-shared \
		        --without-lzo --without-lz4 --without-xz \
		        CPPFLAGS="-I/usr/local/include -DSQFS_BROKEN_DIR_OFFSETS=1 -DSQFS_READ_WITHOUT_OPEN=1" \
		        LDFLAGS="-L/usr/local/lib" >configure.log 2>&1 &&
		    make squashfuse LDFLAGS="-L/usr/local/lib -all-static" >make.log 2>&1) ||
		    { tail -30 "${_src}/configure.log" "${_src}/make.log" >&2; exit 1; }
	fi
	install -m 555 "${_src}/squashfuse" "${ROOT}/sbin/squashfuse"
}

stage_iso() {
	command -v xorriso >/dev/null || pkg_add -I xorriso
	command -v mksquashfs >/dev/null || pkg_add -I squashfs-tools

	build_squashfuse
	# One FUSE device per mounted image; MAKEDEV all creates only fuse0
	[ -e "${ROOT}/dev/fuse1" ] || mknod -m 600 "${ROOT}/dev/fuse1" c 92 1

	# /usr, /usr/local, /System and /Developer go on the medium as compressed
	# images, and /usr, /System and /Developer as empty directories to mount
	# them on. The mount points below /usr have to be in its image.
	_img="${WORKDIR}/img"
	rm -rf "$_img"
	mkdir -p "${_img}/empty"
	for _d in usr usr/local System Developer; do
		log "Compressing /${_d}"
		_sqfs="${_img}/${_d##*/}.sqfs"
		set --
		[ "$_d" = usr ] &&
		    set -- -p "local d 755 0 0" -p ".local d 755 0 0" -e local
		mksquashfs "${ROOT}/${_d}" "$_sqfs" -comp zstd \
		    -Xcompression-level 19 -b 262144 -noappend -no-progress \
		    "$@" >/dev/null
		ls -l "$_sqfs"
	done
	perl "${RES}/shadowtree.pl" list "${ROOT}/usr/local" >"${_img}/local.list"

	# El Torito boot images: cdbr (BIOS; loads /cdboot) and a FAT image
	# holding the EFI boot loaders, as on the OpenBSD install media
	install -m 644 "${DIST}/cdbr" "${ROOT}/cdbr"
	install -m 644 "${DIST}/cdboot" "${ROOT}/cdboot"
	install -m 644 "${DIST}/BOOTX64.EFI" "${WORKDIR}/bootx64.efi"
	install -m 644 "${DIST}/BOOTIA32.EFI" "${WORKDIR}/bootia32.efi"
	# Without their progress messages
	perl "${RES}/bootquiet.pl" cdbr "${ROOT}/cdbr"
	perl "${RES}/bootquiet.pl" cdboot "${ROOT}/cdboot"
	perl "${RES}/bootquiet.pl" efi64 "${WORKDIR}/bootx64.efi"
	perl "${RES}/bootquiet.pl" efi32 "${WORKDIR}/bootia32.efi"
	log "Creating the EFI boot image"
	_efi="${WORKDIR}/eficdboot"
	_mnt="${WORKDIR}/efimnt"
	rm -f "$_efi"
	dd if=/dev/zero of="$_efi" bs=512 count=2880 2>/dev/null
	_vnd=$(vnconfig "$_efi")
	newfs_msdos -F 12 -L EFISYS "/dev/r${_vnd}c" >/dev/null
	mkdir -p "$_mnt"
	mount -t msdos "/dev/${_vnd}c" "$_mnt"
	mkdir -p "${_mnt}/efi/boot"
	cp "${WORKDIR}/bootx64.efi" "${_mnt}/efi/boot/bootx64.efi"
	cp "${WORKDIR}/bootia32.efi" "${_mnt}/efi/boot/bootia32.efi"
	umount "$_mnt"
	vnconfig -u "$_vnd"
	install -m 644 "$_efi" "${ROOT}/eficdboot"

	# The boot loaders read plain ISO 9660 names, not Rock Ridge: -l -d -N
	# keep /etc/boot.conf from being stored as BOOT.CON;1, and
	# -relaxed-filenames keeps the "-" in the names of Intel's microcode files
	mkdir -p "$OUTDIR"
	rm -f "${OUTDIR}"/*.iso
	ISO="${OUTDIR}/gershwin-on-openbsd-${CHANNEL:+${CHANNEL}-}$(date -u +%Y%m%d%H%M%S)-${ARCH_STR}.iso"
	log "Writing $ISO"
	xorriso -as mkisofs -quiet \
	    -R -l -d -N -relaxed-filenames -V GERSHWIN -A "Gershwin on OpenBSD ${REL}" \
	    -b cdbr -no-emul-boot -c boot.catalog \
	    -eltorito-alt-boot -e eficdboot -no-emul-boot \
	    -graft-points -m "${ROOT}/usr" -m "${ROOT}/System" -m "${ROOT}/Developer" \
	    -o "$ISO" "$ROOT" \
	    "firmware=${ROOT}/etc/firmware" \
	    "usr=${_img}/empty" "System=${_img}/empty" "Developer=${_img}/empty" \
	    "usr.sqfs=${_img}/usr.sqfs" "System.sqfs=${_img}/System.sqfs" \
	    "Developer.sqfs=${_img}/Developer.sqfs" \
	    "local.sqfs=${_img}/local.sqfs" "local.list=${_img}/local.list"

	# Boot sector, GPT and disk label, so that the same image also boots
	# from a USB stick
	cc -m32 -c -o "${WORKDIR}/usbmbr.o" "${RES}/usbmbr.S"
	objcopy -O binary -j .text "${WORKDIR}/usbmbr.o" "${WORKDIR}/usbmbr.bin"
	perl "${RES}/usbboot.pl" "$ISO" "${WORKDIR}/usbmbr.bin"
	ls -l "$ISO"
}

for _stage in fetch root packages gershwin configure iso; do
	has_stage "$_stage" && "stage_${_stage}"
done
log "Done"
