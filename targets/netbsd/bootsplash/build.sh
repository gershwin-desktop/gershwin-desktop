#!/bin/sh
#
# Build bootsplash.kmod for NetBSD/amd64 with clang, on any system:
#
#   build.sh /path/to/usr/src outdir
#
# The source tree (syssrc.tgz) has to be the one of the release the module is
# for: a NetBSD kernel only loads modules of its own version. The flags are
# those of NetBSD's bsd.kmodule.mk and Makefile.amd64.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
sys=$(cd "$1/sys" && pwd)
mkdir -p "$2/include"
out=$(cd "$2" && pwd)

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
    -D_KERNEL -D_MODULE -DSYSCTL_INCLUDE_DESCR \
    -I"$out/include" -I"$here" -isystem "$sys" -isystem "$sys/arch" \
    -isystem "$sys/../common/include" \
    "$here/bootsplash.c" -o "$out/bootsplash.o"
ld -m elf_x86_64 -nostdlib -r -d -T "$sys/modules/xldscripts/kmodule" \
    -o "$out/bootsplash.kmod" "$out/bootsplash.o"
