#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# rootfs-image.sh -- makes the file system image of a rootfs so that the images
# of two builds have as much as possible in common, for zsync to download only
# the rest.
#
# usage: rootfs-image.sh <rootfs> <image> <since> <makefs> <cluster>
#
# makefs writes the files in the order it is given them, and every file that
# grows or shrinks moves all that follow. So what is older than <since> (in
# seconds since the epoch: the moment the build began with what changes from
# build to build) goes first, and what is newer goes last. No file is named
# here. A directory's files stay together, therefore directories are ordered by
# how much of their contents is new, and by name where that is equal.
#
# Every directory that holds a certain amount, with all that is in it, starts at
# a cluster of its own. mkuzip compresses each <cluster> bytes by themselves, so
# a change stays within the directory it was made in. Without this, one file that
# grows changes every cluster behind it. That needs the <makefs> of
# makefs/build.sh.
set -eu

ROOTFS=$1
IMAGE=$2
SINCE=$3
MAKEFS=$4
CLUSTER=$5
# From how many bytes on a directory starts at a cluster. Less to download with
# every step down: 24 MB with 4 MB, 14 with 1 MB, 11 with 256 KB. Below that the
# gaps grow and nothing is gained.
ALIGN_FROM=262144
MANIFEST=$IMAGE.mtree

cd "$ROOTFS"

# A path in the manifest is encoded and has no blanks. The sort key repeats, for
# each directory on the way to a file, its share of new contents and its name.
# \001 and \002 sort before everything a name can hold and in this order, so a
# directory is followed by all that is in it.
tar -cf "$MANIFEST.unsorted" --format=mtree --one-file-system \
    --options '!all,type,uid,gid,mode,flags,link,time,size' .
awk -v since="$SINCE" -v align_from="$ALIGN_FROM" '
    /^#/ { next }
    {
        size = time = 0
        type = ""
        line = $1
        for (i = 2; i <= NF; i++) {
            if ($i ~ /^size=/) { size = substr($i, 6); continue }
            if ($i ~ /^time=/) time = substr($i, 6) + 0
            if ($i ~ /^type=/) type = substr($i, 6)
            line = line " " $i
        }
        if (type == "socket") next
        paths[++count] = $1
        lines[count] = line
        if (type == "dir") { directory[$1]; next }
        for (path = $1; path != "."; sub(/\/[^\/]*$/, "", path)) {
            total[path] += size + 1
            if (time > since) fresh[path] += size + 1
        }
    }
    END {
        for (n = 1; n <= count; n++) {
            depth = split(paths[n], names, "/")
            path = names[1]
            key = ""
            for (i = 2; i <= depth; i++) {
                path = path "/" names[i]
                rank = (path in fresh) ? 1 + fresh[path] / total[path] : 0
                key = key "\002" sprintf("%.6f", rank) names[i]
            }
            if (path in directory && total[path] >= align_from)
                lines[n] = lines[n] " tags=align"
            print key "\001" lines[n]
        }
    }' "$MANIFEST.unsorted" > "$MANIFEST.keyed"
LC_ALL=C sort -o "$MANIFEST.keyed" "$MANIFEST.keyed"
{ echo "#mtree"; cut -d "$(printf '\001')" -f 2- "$MANIFEST.keyed"; } > "$MANIFEST"
rm "$MANIFEST.unsorted" "$MANIFEST.keyed"

# By default the size of the image and the number of inodes follow from the
# contents, and with them the place of everything: one more file could move all
# others. So the size is rounded up (-R) and the bytes per inode are given
# (density), which also leaves inodes for the gaps the alignment makes in their
# numbers. The free space is empty and takes no room in the compressed image.
"$MAKEFS" -t ffs -B little -R 256m \
    -o version=2,label=NBROOT,density=16384,align="$CLUSTER" \
    "$IMAGE" "$MANIFEST"
rm "$MANIFEST"
