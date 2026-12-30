#!/bin/sh
#
# Build i915guard.kmod for NetBSD/amd64 with clang, on any system:
#
#   build.sh /path/to/usr/src outdir [compiler flags]
#
# The same way as ../bootsplash/build.sh; see there. To test it without Intel
# graphics, name another driver that waits for the root file system:
#   -DGUARD_DRIVER='"name"' -DGUARD_ATTACHMENT='"name_pci"'

set -eu

here=$(cd "$(dirname "$0")" && pwd)
sys=$(cd "$1/sys" && pwd)
mkdir -p "$2/include"
out=$(cd "$2" && pwd)
shift 2

for arch in amd64 i386 x86; do
	ln -sfn "$sys/arch/$arch/include" "$out/include/$arch"
done
ln -sfn "$sys/arch/amd64/include" "$out/include/machine"

clang --target=x86_64--netbsd -c -O2 -std=gnu11 \
    -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare \
    -Wno-pointer-sign -Wno-attributes -Wno-address-of-packed-member \
    -ffreestanding -nostdinc -fno-strict-aliasing -fno-common \
    -fno-stack-protector -fno-pic -fno-omit-frame-pointer \
    -fno-asynchronous-unwind-tables -mcmodel=kernel -mno-red-zone \
    -mno-mmx -mno-sse -mno-avx -msoft-float \
    -D_KERNEL -D_MODULE "$@" \
    -I"$out/include" -isystem "$sys" -isystem "$sys/arch" \
    -isystem "$sys/../common/include" \
    "$here/i915guard.c" -o "$out/i915guard.o"
ld -m elf_x86_64 -nostdlib -r -d -T "$sys/modules/xldscripts/kmodule" \
    -o "$out/i915guard.kmod" "$out/i915guard.o"
