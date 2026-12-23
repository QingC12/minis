#!/bin/sh
# [T-aojit-bundle] Offline install of a package bundled with Minis.
#
# usage: install.sh <apk dir> <package> <apk file>...
#
# The .apk files next to this script are the original signed Alpine 3.21
# packages for the package and its whole dependency closure (the same build
# the AOJIT catalog pins, python3=3.12.16-r0 and so on). apk add --no-network
# installs them from disk, so Fix works offline and never 404s when the
# repository moves on.
#
# `apk add <file>` would pin every file by checksum in /etc/apk/world; the
# world file is put back and the package name appended instead, so later
# installs and upgrades stay free to replace it.
#
# exit: 0 installed, 10 usage / missing file, 11 apk add failed
set -u
[ $# -ge 3 ] || { echo "usage: install.sh <apk dir> <package> <apk file>..."; exit 10; }
DIR=$1; PKG=$2; shift 2
WORLD=/etc/apk/world
BACKUP=/var/cache/minis-aojit/world.bak

files=""
for f in "$@"; do
    [ -f "$DIR/$f" ] || { echo "ERROR: missing bundled package: $f"; exit 10; }
    files="$files $DIR/$f"
done

mkdir -p /var/cache/minis-aojit || exit 10
cp "$WORLD" "$BACKUP" 2>/dev/null || : > "$BACKUP"

restore_world() {
    cp "$BACKUP" "$WORLD" 2>/dev/null || : > "$WORLD"
    grep -qx "$PKG" "$WORLD" 2>/dev/null || echo "$PKG" >> "$WORLD"
    rm -f "$BACKUP"
}

out=$(apk add --no-network $files 2>&1); rc=$?
echo "$out"
restore_world
[ $rc -eq 0 ] || exit 11
exit 0
