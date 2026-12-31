#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# rpi5-image.sh -- sourced by build.sh (BOARD=rpi5) once the Gershwin rootfs is
# complete: package it as a Raspberry Pi SD card image for every 64-bit Pi:
# the Pi 5 family, the Pi 4 family, the Pi 3, Zero 2 W and Pi 2 B v1.2.
#
# Same layout and boot path as NextBSD's own rpi5 image (nextbsd/nextbsd
# build.sh, BOARD=rpi500), so the two boot identically and fixes travel
# between them: MBR with a FAT32 boot partition (the BCM2712 EEPROM bootloader
# reads config.txt from it and starts kernel8.img directly, from SD, NVMe or
# USB) and a freebsd slice holding a BSD label with a read-write UFS root. The
# partitions start on 4 MiB boundaries (nextbsd/nextbsd#921, #922); packed
# partitions made every UFS block straddle the card's flash pages.
#
# In scope from build.sh: WORK ROOTFS OUT FLAVOR CHANNEL IMG_DATE.

RPI_FIRMWARE_TAG=${RPI_FIRMWARE_TAG:-1.20250430}
RPI_DTBS="bcm2712-rpi-5-b bcm2712d0-rpi-5-b bcm2712-d-rpi-5-b bcm2712-rpi-500
          bcm2712-rpi-cm5-cm4io bcm2712-rpi-cm5-cm5io
          bcm2712-rpi-cm5l-cm4io bcm2712-rpi-cm5l-cm5io
          bcm2711-rpi-4-b bcm2711-rpi-400 bcm2711-rpi-cm4
          bcm2710-rpi-3-b bcm2710-rpi-3-b-plus bcm2710-rpi-cm3
          bcm2710-rpi-zero-2-w bcm2710-rpi-zero-2 bcm2710-rpi-2-b"
KERNEL8_URL=https://github.com/nextbsd/nextbsd-kernel/releases/download/continuous/rpi500-kernel8-arm64.img
# The NEXTBSD kernel as the same kind of Image, for the boards before the Pi 5
# (nextbsd/nextbsd-kernel#481): kernel.RPI5 drops their BCM2837 and BCM2711
# drivers.
KERNEL8_RPI_URL=https://github.com/nextbsd/nextbsd-kernel/releases/download/continuous/rpi-kernel8-arm64.img
UBOOT_URL=https://github.com/nextbsd/nextbsd-kernel-extensions/releases/download/continuous-u-boot
OVERLAYS_URL=https://github.com/nextbsd/nextbsd-kernel-extensions-graphics/releases/download/continuous/rpi5-overlays.tar.gz
IMG_NAME="gershwin-on-${FLAVOR}-${CHANNEL:+${CHANNEL}-}${IMG_DATE}-aarch64-rpi.img"
# Where the partitions and, within the file system, the larger directories start.
# The CI compresses the image in blocks of the same size (xz --block-size in
# *-nextbsd-rpi5.yml): keep them equal. 1 MiB as in the ISO would make the
# download about a quarter larger, 4 MiB about 6%.
ALIGN=4194304

# First 4 bytes of a flattened device tree; the firmware silently skips a blob
# without them, which shows up as a board that boots to nothing.
assert_fdt() {
    _m=$(dd if="$1" bs=1 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$_m" = d00dfeed ] || { echo "ERROR: $1 is not a flattened device tree (magic $_m)" >&2; exit 1; }
}

# An installed system boots through U-Boot and loader.efi, and the loader has
# to pick the board kernel the arm64 NextBSD-kernel package ships, not the
# generic one (nextbsd/nextbsd#687).
if [ ! -f "$ROOTFS/boot/kernel.RPI5/kernel" ]; then
    echo "ERROR: the arm64 NextBSD-kernel package shipped no /boot/kernel.RPI5/kernel" >&2
    exit 1
fi
mkdir -p "$ROOTFS/boot/loader.conf.d"
cat > "$ROOTFS/boot/loader.conf.d/rpi5.conf" <<'EOF'
# Raspberry Pi 5 family (nextbsd/nextbsd#687): U-Boot starts loader.efi, which
# boots this board's kernel from the NextBSD-kernel package.
kernel="kernel.RPI5"
EOF

# Ask NextBSD to grow / to fill the card on the first boot: launchctl's boot
# pass grows the slice, the partition and UFS, then removes the file (opt-in,
# like growfs_enable on FreeBSD; nextbsd/nextbsd#921).
: > "$ROOTFS/growfs-pending"

# Files by age and directories at a boundary, as in the ISO, so that zsync has
# little to download from one image to the next. rootfs-image.sh says how.
#
# Read-write root: unlike the live ISO there is no union overlay, so it needs
# room to write into, about 1.5 GB until it is grown to fill the card. Much of
# that are the gaps before the directories, which are free. 3584m (-M, at least)
# is the most that still fits a 4 GB card with the boot partition.
#
# 1 MiB is from where on a directory starts at a boundary. With 4 MiB, 41 MB
# instead of 32 MB are to download after changes to some applications. Below
# 1 MiB there would be so many gaps that the image no longer fits that card.
echo "==> rpi5: makefs ffs (read-write root)"
sh "$CWD/rootfs-image.sh" "$ROOTFS" "$WORK/rootfs.ufs" "$BASE_FINISHED" \
    "$WORK/makefs" "$ALIGN" 1048576 -M 3584m -o label=ROOTFS,softupdates=1
# makefs is a patched one, and this file system is written to for years.
_md=$(mdconfig -a -t vnode -o readonly -f "$WORK/rootfs.ufs")
_fsck=$(fsck_ffs -fn "/dev/$_md" 2>&1) && _rc=0 || _rc=$?
mdconfig -d -u "$_md"
echo "$_fsck"
# With -n, fsck answers "no" to each repair it would make. One question is not
# about a repair: directories can note their depth, which makefs leaves out and
# newfs does not.
if [ "$_rc" -ne 0 ] || echo "$_fsck" | grep '? no' \
    | grep -qv '^UPDATE FILESYSTEM TO TRACK DIRECTORY DEPTH?'; then
    echo "ERROR: fsck_ffs finds fault with rootfs.ufs" >&2
    exit 1
fi
# TRIM lets the card's flash translation layer reuse freed blocks; makefs cannot
# set the flag, tunefs can on the image file.
tunefs -t enable "$WORK/rootfs.ufs"
tunefs -p "$WORK/rootfs.ufs" 2>&1 | grep -q '^tunefs: trim: (-t) *enabled$' \
    || { echo "ERROR: TRIM not enabled on rootfs.ufs" >&2; exit 1; }

echo "==> rpi5: staging the FAT boot partition"
BOOTSTAGE="$WORK/rpi-boot"
rm -rf "$BOOTSTAGE"
mkdir -p "$BOOTSTAGE/EFI/BOOT" "$BOOTSTAGE/overlays"

# kernel8.img is the kernel wrapped in an arm64 Linux Image header, which is
# what the firmware enters; no package ships it, NextBSD publishes it.
# kernel8-rpi.img is the one for the boards before the Pi 5; config.txt picks
# by board.
fetch -o "$BOOTSTAGE/kernel8.img" "$KERNEL8_URL"
fetch -o "$BOOTSTAGE/kernel8-rpi.img" "$KERNEL8_RPI_URL"
for k in kernel8.img kernel8-rpi.img; do
    _m=$(dd if="$BOOTSTAGE/$k" bs=1 skip=56 count=4 2>/dev/null | od -An -tx1 | tr -d ' \n')
    [ "$_m" = 41524d64 ] || { echo "ERROR: $k has no arm64 Image header (magic $_m)" >&2; exit 1; }
done

fetch -o "$WORK/u-boot.bin.sha256" "$UBOOT_URL/u-boot.bin.sha256"
fetch -o "$BOOTSTAGE/u-boot.bin" "$UBOOT_URL/u-boot.bin"
_want=$(awk '{print $1; exit}' "$WORK/u-boot.bin.sha256")
_got=$(sha256 -q "$BOOTSTAGE/u-boot.bin")
[ "$_got" = "$_want" ] || { echo "ERROR: u-boot.bin sha256 $_got, expected $_want" >&2; exit 1; }

if [ -f "$ROOTFS/boot/loader_lua.efi" ]; then
    cp "$ROOTFS/boot/loader_lua.efi" "$BOOTSTAGE/EFI/BOOT/BOOTAA64.EFI"
elif [ -f "$ROOTFS/boot/loader.efi" ]; then
    cp "$ROOTFS/boot/loader.efi" "$BOOTSTAGE/EFI/BOOT/BOOTAA64.EFI"
else
    echo "ERROR: no loader.efi in the rootfs" >&2
    exit 1
fi

# No device_tree= in config.txt: the firmware picks the blob for the board it
# runs on, which lets one image serve the whole Pi 5 family.
for d in $RPI_DTBS; do
    fetch -o "$BOOTSTAGE/$d.dtb" \
        "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/$d.dtb"
    assert_fdt "$BOOTSTAGE/$d.dtb"
done
fetch -o "$BOOTSTAGE/LICENCE.broadcom" \
    "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/LICENCE.broadcom"

# The GPU firmware the older boards load from the FAT: start4/fixup4 for the
# Pi 4 EEPROM ("Firmware not found" without them), bootcode.bin and
# start/fixup for the boot ROM of the Pi 3, Zero 2 W and Pi 2. The Pi 5 has
# its firmware built in and ignores these files.
for f in start4.elf fixup4.dat bootcode.bin start.elf fixup.dat; do
    fetch -o "$BOOTSTAGE/$f" \
        "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/$f"
    [ -s "$BOOTSTAGE/$f" ] || { echo "ERROR: $f is empty" >&2; exit 1; }
done
# disable-bt puts the PL011 UART on GPIO 14/15 for the serial console of the
# boards with Bluetooth, as FreeBSD's Pi image does.
fetch -o "$BOOTSTAGE/overlays/disable-bt.dtbo" \
    "https://raw.githubusercontent.com/raspberrypi/firmware/${RPI_FIRMWARE_TAG}/boot/overlays/disable-bt.dtbo"
assert_fdt "$BOOTSTAGE/overlays/disable-bt.dtbo"

# The Pi 4 SD slot (emmc2) gets its 1.8 V I/O supply from a regulator behind
# the firmware GPIO expander, which the kernel cannot switch; bcm2835_sdhci
# still offers UHS-I, the card switches to 1.8 V and stops answering
# (CMD2 timeout, no root disk). A fixed 3.3 V vqmmc-supply keeps the slot at
# 3.3 V until the kernel stops offering 1.8 V it cannot deliver.
cat > "$WORK/nextbsd-sd-3v3.dts" <<'EOF'
/dts-v1/;
/plugin/;

/ {
	compatible = "brcm,bcm2711";

	fragment@0 {
		target-path = "/";
		__overlay__ {
			nb_sd_io_3v3: nextbsd-sd-io-3v3 {
				compatible = "regulator-fixed";
				regulator-name = "nextbsd-sd-io-3v3";
				regulator-min-microvolt = <3300000>;
				regulator-max-microvolt = <3300000>;
				regulator-always-on;
			};
		};
	};

	fragment@1 {
		target = <&emmc2>;
		__overlay__ {
			vqmmc-supply = <&nb_sd_io_3v3>;
			no-1-8-v;
		};
	};
};
EOF
dtc -@ -I dts -O dtb -o "$BOOTSTAGE/overlays/nextbsd-sd-3v3.dtbo" "$WORK/nextbsd-sd-3v3.dts"
assert_fdt "$BOOTSTAGE/overlays/nextbsd-sd-3v3.dtbo"

# NextBSD's own overlays enable the v3d and vc4 KMS nodes its display drivers
# bind to; without them the desktop has no KMS display.
fetch -o "$WORK/rpi5-overlays.tar.gz" "$OVERLAYS_URL"
tar -C "$BOOTSTAGE/overlays" -xzf "$WORK/rpi5-overlays.tar.gz"
rm -f "$BOOTSTAGE/overlays"/*.dts
for o in "$BOOTSTAGE/overlays"/*.dtbo; do
    [ -e "$o" ] || { echo "ERROR: rpi5-overlays.tar.gz held no .dtbo" >&2; exit 1; }
    assert_fdt "$o"
done

# The [pi5] lines are NextBSD's rpi5 config.txt; see nextbsd/nextbsd build.sh
# for why each is there (hotplug forcing, framebuffers, KMS overlays, PCIe).
# Every board starts its kernel directly with the same cmdline.txt; there is
# no U-Boot or loader on the way. [pi4] also matches the 400 and CM4, [pi3]
# the 3B+, 3A+ and CM3; the Pi 2 must be a v1.2, the 64-bit one.
cat > "$BOOTSTAGE/config.txt" <<'EOF'
[all]
arm_64bit=1
enable_uart=1
max_framebuffers=2
display_auto_detect=1
hdmi_force_hotplug=1
cmdline=cmdline.txt
# Boards on the firmware framebuffer (Pi 4 and older) otherwise draw the
# desktop inside a black border; KMS on the Pi 5 ignores it.
disable_overscan=1

[pi5]
kernel=kernel8.img
usb_max_current_enable=1
dtoverlay=nextbsd-v3d
dtoverlay=nextbsd-vc4-kms
dtparam=pciex1
# The Pi 5 firmware framebuffer defaults to 16 bpp, which turns the #BEBEBE
# boot splash green-gray until the display driver takes over in 32 bpp.
framebuffer_depth=32
framebuffer_ignore_alpha=1

[pi4]
kernel=kernel8-rpi.img
dtoverlay=disable-bt
dtoverlay=nextbsd-sd-3v3

[pi3]
kernel=kernel8-rpi.img
dtoverlay=disable-bt

[pi02]
kernel=kernel8-rpi.img
dtoverlay=disable-bt

[pi2]
kernel=kernel8-rpi.img

[all]
EOF

# Root by this build's UFS id rather than the ufs/ROOTFS label every NextBSD Pi
# image carries, so a Pi with a second NextBSD medium attached mounts the right
# root (nextbsd/nextbsd#757). fs_id is 0x90 into the superblock at 64 KiB.
UFSID=$(od -An -tx4 -j $((65536 + 144)) -N8 "$WORK/rootfs.ufs" | awk 'NF == 2 {printf "%s%s", $1, $2}')
_magic=$(od -An -tx4 -j $((65536 + 1372)) -N4 "$WORK/rootfs.ufs" | tr -d ' ')
if [ "$_magic" != 19540119 ] || [ -z "$UFSID" ] || [ "$UFSID" = 0000000000000000 ]; then
    echo "ERROR: no UFS2 superblock in rootfs.ufs (magic ${_magic:-none})" >&2
    exit 1
fi
# bootsplash_style=grey: the grey splash LoginWindow takes over from. The
# NextBSD-bootloader-gershwin package sets it in loader.conf.d, which no
# loader reads on this path; a name=value here becomes a kenv variable, which
# is where the kernel looks for it.
# hw.usb.no_boot_wait=1: USB otherwise holds the root mount until every hub
# and device has been probed, about 2 s on a Pi 5 with a keyboard and mouse,
# even when root is on the SD card. A root on a USB stick still mounts:
# mountroot waits up to vfs.mountroot.timeout for the ufsid device to appear.
# The firmware puts about 360 bytes in front of this line and kernels before
# nextbsd-kernel's 2048-byte cmdline buffer cut off what passes 512, so keep
# it short.
echo "FreeBSD: -M vfs.root.mountfrom=ufs:/dev/ufsid/$UFSID vfs.mountroot.timeout=30 bootsplash_style=grey hw.usb.no_boot_wait=1" > "$BOOTSTAGE/cmdline.txt"

# sectors_per_cluster=1 keeps makefs above the cluster count that makes it
# FAT32; it would silently fall back to FAT16, which the bootloader ignores.
echo "==> rpi5: makefs msdos (100 MB boot partition)"
makefs -t msdos -o fat_type=32 -o sectors_per_cluster=1 -o volume_label=NEXTBSD \
    -s 102400k "$WORK/rpiboot.img" "$BOOTSTAGE"

# mkimg's bsd scheme rounds partition starts up to -P, its mbr scheme ignores
# -P, so the MBR starts are given as absolute byte offsets.
echo "==> rpi5: mkimg (MBR: FAT32 boot + freebsd slice, 4 MiB aligned)"
FAT_START=$ALIGN
FAT_BYTES=$(wc -c < "$WORK/rpiboot.img" | tr -d ' ')
SLICE_START=$(( (FAT_START + FAT_BYTES + ALIGN - 1) / ALIGN * ALIGN ))
mkimg -s bsd -f raw -P "$ALIGN" -p freebsd-ufs:="$WORK/rootfs.ufs" -o "$WORK/rootslice.img"
mkimg -s mbr -f raw \
    -p fat32lba:="$WORK/rpiboot.img:$FAT_START" \
    -p freebsd:="$WORK/rootslice.img:$SLICE_START" \
    -o "$WORK/$IMG_NAME"

# Check the layout that was written rather than the arithmetic: MBR entries at
# 446 + 16n with the start LBA at +8; partition a of the BSD label (sector 1 of
# the slice) has its offset at 148 + 4.
_lba() { od -An -tu4 -j "$2" -N4 "$1" | tr -d ' '; }
_fat=$(_lba "$WORK/$IMG_NAME" $((446 + 8)))
_slice=$(_lba "$WORK/$IMG_NAME" $((446 + 16 + 8)))
_ufs=$(_lba "$WORK/rootslice.img" $((512 + 148 + 4)))
for _s in "$_fat" "$_slice" "$_ufs"; do
    if [ -z "$_s" ] || [ "$_s" -eq 0 ] || [ $((_s % (ALIGN / 512))) -ne 0 ]; then
        echo "ERROR: partition not 4 MiB aligned (FAT $_fat, slice $_slice, UFS +$_ufs sectors)" >&2
        exit 1
    fi
done
echo "    FAT at sector $_fat, freebsd slice at $_slice, UFS $_ufs sectors into the slice"

# A fast zstd here, not the published xz: the CI recompresses it to .img.xz on
# the runner, which has more CPUs than the build VM.
echo "==> rpi5: zstd"
rm -f "$WORK/rootslice.img" "$WORK/rpiboot.img" "$WORK/rootfs.ufs"
zstd -3 -T0 --rm -o "$OUT/$IMG_NAME.zst" "$WORK/$IMG_NAME"
ls -lh "$OUT/$IMG_NAME.zst"
echo "==> DONE: $IMG_NAME.zst"
