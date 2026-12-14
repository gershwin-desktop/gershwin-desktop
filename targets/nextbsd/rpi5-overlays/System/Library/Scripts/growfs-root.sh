#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# growfs-root.sh -- run once at boot by launchd
# (io.github.gershwin-desktop.growfs-root): grow the root file system to fill
# the card the Raspberry Pi image was written to. The image is only as large
# as its contents, so on a bigger card the rest would stay unused. NextBSD has
# no rc.d, so FreeBSD's growfs rc script does not run here.
#
# The disk, slice and partition come from the root mount at run time; the
# card is sdda0 or mmcsd0 depending on the driver. Everything is grown online
# (UFS with soft-updates), outermost partition first, each end kept on a
# 4 MiB boundary like the image's own layout (nextbsd/nextbsd#921).
#
# Once the root file system fills its partition the marker is written, and
# later boots stop at the marker check.

set -u

TAG=growfs-root
MARKER=/var/db/growfs-root.done
ALIGN=4m
ALIGN_BYTES=4194304

log() {
    logger -t "$TAG" -p daemon.notice "$*"
    echo "$TAG: $*" >&2
}

fail() {
    logger -t "$TAG" -p daemon.err "ERROR: $*"
    echo "$TAG: ERROR: $*" >&2
    exit 1
}

[ -e "$MARKER" ] && exit 0

# --- the provider root is mounted from ------------------------------------
rootdev=$(mount -p | awk '$2 == "/" { print $1 }')
[ "$(echo "$rootdev" | wc -l | tr -d ' ')" = 1 ] && [ -n "$rootdev" ] \
    || fail "cannot tell which device / is mounted from (mount -p: '$rootdev')"
case "$rootdev" in
    /dev/ufsid/* | /dev/ufs/* | /dev/gpt/* | /dev/label/*)
        # A label: glabel names the provider underneath it.
        provider=$(glabel status -s | awk -v l="${rootdev#/dev/}" '$1 == l { print $3 }')
        ;;
    /dev/*)
        provider=${rootdev#/dev/}
        ;;
    *)
        fail "/ is mounted from $rootdev, which is not a device"
        ;;
esac
[ -n "$provider" ] && [ "$(echo "$provider" | wc -l | tr -d ' ')" = 1 ] \
    || fail "no unique provider under $rootdev (glabel status: '$provider')"

# --- the partition chain from the disk down to that provider ---------------
# gpart status lists every partition with the provider it lives in; walk up
# until the provider is a disk. chain holds "geom:partition" pairs, outermost
# first.
chain=
p=$provider
while :; do
    parent=$(gpart status -s | awk -v n="$p" '$1 == n { print $3 }')
    [ -n "$parent" ] || break
    [ "$(echo "$parent" | wc -l | tr -d ' ')" = 1 ] \
        || fail "partition $p is listed more than once by gpart status"
    chain="$parent:$p${chain:+ $chain}"
    p=$parent
done
[ -n "$chain" ] || fail "/ ($provider) is not on a partition gpart knows"
set -- $chain
[ $# -le 2 ] || fail "unexpected partition nesting under / ($chain)"

# One line per field of a partition in "gpart list <geom>".
part_field() {
    gpart list "$1" | awk -v n="$2" -v f="$3" '
        $1 ~ /^[0-9]+\.$/ && $2 == "Name:" { inpart = ($3 == n) }
        inpart && $1 == f":" { print $2; exit }'
}

geom_field() {
    gpart list "$1" | awk -v f="$2" '$1 == f":" { print $2; exit }'
}

# Bytes free after partition $2 inside geom $1; empty when gpart does not
# say. (Called in $(...), where fail would only end the subshell.)
free_after() {
    _last=$(geom_field "$1" last)
    _end=$(part_field "$1" "$2" end)
    _ss=$(gpart list "$1" | awk '$1 == "Sectorsize:" { print $2; exit }')
    case "$_last:$_end:$_ss" in
        *::* | :* | *: | *[!0-9:]*) return ;;
    esac
    echo $(( (_last - _end) * _ss ))
}

# --- restore the GEOM debug flags however this ends -------------------------
oldflags=$(sysctl -n kern.geom.debugflags) \
    || fail "cannot read kern.geom.debugflags"
restore_flags() {
    sysctl kern.geom.debugflags="$oldflags" >/dev/null \
        || logger -t "$TAG" -p daemon.err "ERROR: could not restore kern.geom.debugflags=$oldflags"
}
trap restore_flags EXIT
trap 'exit 1' INT TERM HUP

# --- grow each partition that has room after it, outermost first -----------
flagged=
for link in $chain; do
    geom=${link%%:*}
    part=${link#*:}
    free=$(free_after "$geom" "$part")
    case "$free" in
        '' | *[!0-9]*) fail "gpart list $geom has no last/end/Sectorsize for $part" ;;
    esac
    if [ "$free" -lt "$ALIGN_BYTES" ]; then
        continue
    fi
    index=$(part_field "$geom" "$part" index)
    case "$index" in
        '' | *[!0-9]*) fail "gpart list $geom has no index for $part" ;;
    esac
    if [ -z "$flagged" ]; then
        # The partitions are in use (root is mounted from them); GEOM refuses
        # to change an open provider's table without this flag.
        sysctl kern.geom.debugflags=16 >/dev/null \
            || fail "cannot set kern.geom.debugflags=16"
        flagged=1
    fi
    log "growing $part (index $index of $geom) by $((free / 1048576)) MiB"
    out=$(gpart resize -a "$ALIGN" -i "$index" "$geom" 2>&1) \
        || fail "gpart resize -i $index $geom: $out"
done

# --- grow the file system into the partition --------------------------------
# growfs -N reports without writing; "equal to the current filesystem size"
# means the file system already fills its partition.
check=$(growfs -N / 2>&1) || fail "growfs -N /: $check"
case "$check" in
    *"is equal to the current filesystem size"*)
        ;;
    *)
        log "growing the root file system"
        out=$(growfs -y / 2>&1) || fail "growfs -y /: $out"
        ;;
esac

touch "$MARKER" || fail "cannot write $MARKER"
log "done: $(df -h / | awk 'NR == 2 { print $2 " total, " $4 " free" }')"
