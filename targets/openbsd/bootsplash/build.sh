#!/bin/sh
#
# Link an OpenBSD/amd64 GENERIC.MP kernel with the boot splash.
#
#   sh build.sh SYSDIR KITDIR OUTPUT [words to show]
#
# SYSDIR is the kernel source of the release (the sys directory of its
# sys.tar.gz; only headers are used), KITDIR the GENERIC.MP directory of the
# relink kit in the release's base set (usr/share/relink/kernel.tgz). Runs on
# OpenBSD as well as on other systems that have clang and ld.lld. Everything
# in the kernel but one object is the release's own code.

set -e

[ $# -ge 3 ] || { sed -n '3,12s/^# \{0,1\}//p' "$0" >&2; exit 1; }
HERE=$(cd "$(dirname "$0")" && pwd)
SYS=$(cd "$1" && pwd)
KIT=$(cd "$2" && pwd)
case "$3" in /*) OUT=$3 ;; *) OUT=$(pwd)/$3 ;; esac
TEXT="${4:-OpenBSD}"

if [ "$(uname -s)" = OpenBSD ]; then
	CC="${CC:-cc}" LD="${LD:-ld}" NM="${NM:-nm}"
else
	CC="${CC:-clang --target=amd64-unknown-openbsd}" LD="${LD:-ld.lld}" NM="${NM:-nm}"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/bootsplash.XXXXXXXX")
trap 'rm -rf "$TMP"' EXIT

ln -s "$SYS/arch/amd64/include" "$TMP/machine"
ln -s "$SYS/arch/amd64/include" "$TMP/amd64"
# config(8) writes this header; it changes the layout of struct rasops_info
if $NM "$KIT/rasops.o" | grep -q rasops_rotate_font; then _rot=1; else _rot=0; fi
echo "#define NRASOPS_ROTATION $_rot" >"$TMP/rasops_glue.h"
# as a C string
_text=$(printf %s "$TEXT" | sed 's/[\\"]/\\&/g')
printf '#define BS_TEXT "%s"\n' "$_text" >"$TMP/text.h"

# The options and flags of the kernel's own Makefile
# shellcheck disable=SC2046,SC2086
$CC -nostdinc -I"$TMP" -I"$SYS" -I"$SYS/arch" -I"$HERE/../../netbsd/bootsplash" \
    -include "$TMP/text.h" \
    $(sed -n 's/^IDENT=//p' "$KIT/Makefile") -DMAXUSERS=80 -D_KERNEL \
    -Wall -Wno-pointer-sign -Wno-address-of-packed-member \
    -Wno-unused-but-set-variable -Wno-constant-conversion \
    -mcmodel=kernel -mno-red-zone -mno-sse2 -mno-sse -mno-3dnow -mno-mmx \
    -msoft-float -fno-omit-frame-pointer -ffreestanding -fno-pie \
    -mretpoline-external-thunk -fcf-protection=branch -fno-stack-protector \
    -O2 -c "$HERE/bootsplash.c" -o "$TMP/bootsplash.o"

# gap.o, swapgeneric.o and vers.o come with the kit; the order of the objects
# is random, as in the kernel's Makefile.
cd "$KIT"
_wrap=""
for _f in rasops_init cnpollc wsdisplayread wsdisplayioctl wsdisplay_switch \
    wsdisplay_kbdinput; do
	_wrap="$_wrap --wrap=$_f"
done
awk '/^OBJS=/ {on = 1; sub(/^OBJS=/, "")}
    on {line = $0; more = sub(/\\$/, "", line); n = split(line, f, " ")
	for (i = 1; i <= n; i++) print f[i]
	if (!more) exit}' Makefile >"$TMP/objs"
printf '%s\n' param.o ioconf.o vers.o swapgeneric.o "$TMP/bootsplash.o" >>"$TMP/objs"
sort -R "$TMP/objs" >"$TMP/lorder"
# shellcheck disable=SC2046,SC2086
$LD -T ld.script -X --warn-common -no-pie $_wrap -o "$TMP/bsd" \
    locore0.o gap.o $(cat "$TMP/lorder")
# Without the debug information; ctfstrip keeps the types for the debugger
if command -v ctfstrip >/dev/null; then
	ctfstrip -S -o "$TMP/bsd.s" "$TMP/bsd"
else
	${STRIP:-llvm-strip} -S -o "$TMP/bsd.s" "$TMP/bsd"
fi
mv "$TMP/bsd.s" "$TMP/bsd"
[ "$($NM "$TMP/bsd" | grep -c ' [Tt] __wrap_')" -eq 6 ] ||
    { echo "The splash is not in the kernel" >&2; exit 1; }
cp "$TMP/bsd" "$OUT"
