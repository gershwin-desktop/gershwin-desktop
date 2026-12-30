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

ocr() {
    command -v tesseract >/dev/null 2>&1 || return 1
    magick "$1" -resize 200% "$1.png" 2>/dev/null || convert "$1" -resize 200% "$1.png" 2>/dev/null || return 1
    tesseract "$1.png" - 2>/dev/null
}

# A flavor that logs in automatically, or is simply fast, is already on the
# desktop here, or on its way there. Keystrokes typed into the desktop select
# the icon whose name matches them, and the selected "System Disk" label no
# longer OCRs, so the desktop gate then fails on a healthy desktop; typed into
# Setup Assistant, which opens in front at the first login, "admin" and Enter
# press its Continue button. A menu bar ("Filer", or "Setup Assistant")
# only exists once the session runs, so its presence means there is nothing to
# log into. A frame that shows neither the greeter's controls nor a menu bar is
# a session still starting or a greeter not yet drawn: wait for one of the two,
# and after a minute type anyway, as this step always did.
END=$(( $(date +%s) + 60 ))
while :; do
    mon "screendump tests/before-login.ppm"
    sleep 1
    text=$(ocr tests/before-login.ppm) || break
    if printf '%s' "$text" | grep -qE 'Filer|Workspace|Setup[[:space:]]*Assistant'; then
        echo "[loginwindow-test] desktop already up (menu bar) - not typing"
        exit 0
    fi
    printf '%s' "$text" | grep -qiE 'Log[[:space:]]+In([^[:alpha:]]|$)|Shut[[:space:]]*Down|Username|Restart' && break
    [ "$(date +%s)" -lt "$END" ] || { echo "[loginwindow-test] neither greeter nor desktop recognized after 60s"; break; }
    sleep 3
done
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
