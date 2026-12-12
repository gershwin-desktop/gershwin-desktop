#!/bin/sh
# loginwindow-test.sh — log in as `admin` with no password, from outside the
# guest, by sending keystrokes through the QEMU monitor to the greeter.
#
# Best-effort during bring-up: the exact greeter focus/flow is unverified, so
# this is marked continue-on-error in CI. It captures before/after frames so we
# can see what the login attempt actually did.
set -u

SOCK=tests/mon.sock
mon() { printf '%s\n' "$*" | socat -t2 - "UNIX-CONNECT:$SOCK" >/dev/null 2>&1 || true; }
key() { mon "sendkey $1"; sleep 0.2; }
type_str() {
    s=$1
    while [ -n "$s" ]; do
        ch=$(printf '%.1s' "$s"); s=${s#?}
        case "$ch" in
            ' ') key spc ;;
            *)   key "$ch" ;;
        esac
    done
}

mon "screendump tests/before-login.ppm"
sleep 1
# A flavor that logs in automatically, or is simply fast, is already on the
# desktop here. Keystrokes typed into the desktop select the icon whose name
# matches them, and the selected "System Disk" label no longer OCRs, so the
# desktop gate then fails on a healthy desktop. The Workspace menu bar only
# exists once the session runs, so its presence means there is nothing to log
# into.
if command -v tesseract >/dev/null 2>&1 \
   && { magick tests/before-login.ppm -resize 200% tests/before-login.png 2>/dev/null \
        || convert tests/before-login.ppm -resize 200% tests/before-login.png 2>/dev/null; } \
   && tesseract tests/before-login.png - 2>/dev/null | grep -qE 'W?orkspace'; then
    echo "[loginwindow-test] desktop already up (Workspace menu bar) - not typing"
    exit 0
fi
echo "[loginwindow-test] typing admin / <empty password>"

# Username field (greeter typically focuses it first).
type_str admin
key ret
sleep 1
# Password is empty -> just confirm.
key ret
sleep 5

mon "screendump tests/after-login.ppm"
echo "[loginwindow-test] login keystrokes sent (see before/after-login.ppm)"
