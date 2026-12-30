#!/bin/sh
#
# Build mtrrsync.kmod for NetBSD/amd64 with clang, on any system:
#
#   build.sh /path/to/usr/src outdir
#
# The same way as ../bootsplash/build.sh; see there. The kernel's mtrr_i686.c
# is taken from the source tree and patched.

set -eu

here=$(cd "$(dirname "$0")" && pwd)
sys=$(cd "$1/sys" && pwd)
mkdir -p "$2/include"
out=$(cd "$2" && pwd)

for arch in amd64 i386 x86; do
	ln -sfn "$sys/arch/$arch/include" "$out/include/$arch"
done
ln -sfn "$sys/arch/amd64/include" "$out/include/machine"
: > "$out/include/opt_multiprocessor.h"

cp "$sys/arch/x86/x86/mtrr_i686.c" "$out/include/mtrr_i686.c"
patch -s "$out/include/mtrr_i686.c" "$here/mtrr_i686.patch"

clang --target=x86_64--netbsd -c -O2 -std=gnu11 \
    -Wall -Wextra -Wno-unused-parameter -Wno-sign-compare \
    -Wno-pointer-sign -Wno-attributes -Wno-address-of-packed-member \
    -ffreestanding -nostdinc -fno-strict-aliasing -fno-common \
    -fno-stack-protector -fno-pic -fno-omit-frame-pointer \
    -fno-asynchronous-unwind-tables -mcmodel=kernel -mno-red-zone \
    -mno-mmx -mno-sse -mno-avx -msoft-float \
    -D_KERNEL -D_MODULE -DSYSCTL_INCLUDE_DESCR \
    -I"$out/include" -isystem "$sys" -isystem "$sys/arch" \
    -isystem "$sys/../common/include" \
    "$here/mtrrsync.c" -o "$out/mtrrsync.o"
ld -m elf_x86_64 -nostdlib -r -d -T "$sys/modules/xldscripts/kmodule" \
    -o "$out/mtrrsync.kmod" "$out/mtrrsync.o"
