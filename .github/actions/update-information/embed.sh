#!/bin/sh
#
# SPDX-License-Identifier: BSD-2-Clause
# Copyright (c) 2026 Simon Peter
#
# usage: embed.sh <iso> <owner/repository> <release tag>
#
# Writes the update information of the AppImage specification into an ISO:
#
#   gh-releases-zsync|<owner>|<repository>|<tag>|<name of the .zsync file>
#
# https://github.com/AppImage/AppImageSpec/blob/master/draft.md#update-information
#
# The specification puts it at byte 33651 of an ISO: the Application Use field
# of the Primary Volume Descriptor, 512 bytes that ISO 9660 leaves to
# applications. No boot loader or file system reads them, and no checksum
# covers them, so nothing else in the image changes. Done to the finished ISO
# because the makefs of the BSDs has no option for this field.

set -eu

iso=$1
repository=$2
tag=$3

descriptor=32768
field=$((descriptor + 883))
size=512

fail() {
  echo "embed.sh: $iso: $*" >&2
  exit 1
}

# Bytes <offset> to <offset> + <count>, without the NULs a shell cannot hold.
bytes() {
  dd if="$iso" bs=1 skip="$1" count="$2" 2>/dev/null | tr -d '\0'
}

# Type 1 is the Primary Volume Descriptor.
[ "$(dd if="$iso" bs=1 skip=$descriptor count=6 2>/dev/null | od -An -tx1 | tr -d ' \n')" = 014344303031 ] ||
  fail "not an ISO 9660 image"

# Something else may keep its data here, such as the checksum of implantisomd5.
[ -z "$(bytes $field $size | tr -d ' ')" ] || fail "the Application Use field is in use"

# The next build has another date in its name, all else stays the same.
name=$(basename "$iso")
pattern=$(printf '%s\n' "$name" | sed 's/-[0-9]\{14\}-/-*-/')
[ "$pattern" != "$name" ] || fail "no date of the form YYYYMMDDhhmmss in the name"

information="gh-releases-zsync|${repository%%/*}|${repository#*/}|$tag|$pattern.zsync"
# Readers take the text up to the first NUL.
[ ${#information} -lt $size ] || fail "the update information is too long"

{
  printf '%s' "$information"
  dd if=/dev/zero bs=1 count=$((size - ${#information})) 2>/dev/null
} | dd of="$iso" bs=1 seek=$field conv=notrunc 2>/dev/null

[ "$(bytes $field $size)" = "$information" ] || fail "the update information was not written"
echo "$name: $information"
