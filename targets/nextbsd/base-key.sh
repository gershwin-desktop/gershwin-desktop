#!/bin/sh
#
# Copyright (c) 2026 Simon Peter
#
# SPDX-License-Identifier: BSD-2-Clause
#
# base-key.sh -- prints a hash of everything the base snapshot of build.sh is
# made of: the NextBSD packages, the /etc seed, GNUstep with its patches, and
# the parts of Gershwin's own repositories that are built with it. The CI keeps
# the snapshot under this name, so any change to one of them builds a new one.
#
# usage: base-key.sh <arch> <gershwin-developer ref> [<source branch>]
#
# It may run a moment before the build fetches the same things. A change in
# between ends up in a snapshot under the older hash, which no later run asks
# for.
set -eu

ARCH=$1
DEVELOPER_REF=$2
BRANCH=${3:-}
GERSHWIN=https://github.com/gershwin-desktop
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# The commit of the branch a build takes from repository $1: $BRANCH where it
# exists, the default branch otherwise (checkout.sh).
commit_of() {
    _c=
    [ -z "$BRANCH" ] || _c=$(git ls-remote "$1" "refs/heads/$BRANCH" | cut -f1)
    [ -n "$_c" ] || _c=$(git ls-remote "$1" HEAD | cut -f1)
    [ -n "$_c" ] || { echo "ERROR: no commit found in $1" >&2; exit 1; }
    echo "$_c"
}

# The ids of the given paths of commit $2 in repository $1.
objects_of() {
    _dir=$(mktemp -d "$WORK/XXXXXX")
    git init -q "$_dir"
    git -C "$_dir" fetch -q --depth 1 --filter=blob:none "$1" "$2"
    shift 2
    for _path in "$@"; do
        git -C "$_dir" rev-parse "FETCH_HEAD:$_path"
    done
}

{
    echo "$ARCH $BRANCH"
    # Without comments: a new base takes long, and all its files are new to
    # those who update with zsync.
    sed '/^[[:space:]]*#/d' "$HERE/build.sh" "$HERE/ccache.sh" "$HERE/makefs/build.sh"
    curl -fsSL "https://github.com/nextbsd-redux/nextbsd-pkg/releases/download/continuous-$ARCH/packagesite.pkg"
    commit_of https://github.com/nextbsd-redux/nextbsd-overlays
    objects_of "$GERSHWIN/gershwin-developer.git" "$DEVELOPER_REF" \
        Library/Patches Library/Scripts Library/OSSupport/nextbsd.txt Library/Repositories.csv
    commit_of "$GERSHWIN/gershwin-system.git"
    commit_of "$GERSHWIN/gershwin-assets.git"
    _components=$(commit_of "$GERSHWIN/gershwin-components.git")
    objects_of "$GERSHWIN/gershwin-components.git" "$_components" libminibus plistupdate
} > "$WORK/all"
sha256sum < "$WORK/all" | cut -c1-32
