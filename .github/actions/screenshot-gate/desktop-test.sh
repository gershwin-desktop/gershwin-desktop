#!/bin/sh
# desktop-test.sh — the interactive desktop gate, driven entirely from OUTSIDE
# the guest over the QEMU monitor (screendump + sendkey, the mouse only to dismiss a crash panel; nothing
# installed in-guest). Each numbered step is a gate. In HARD mode (rc) the first
# failure exits non-zero and blocks the publish. In SOFT mode (dev, GATE_SOFT=true)
# failures are recorded to screenshot/gate-failures.txt (the publish step lists
# them as red text under the screenshot in the release body) and the job still
# succeeds so the dev ISO ships (we investigate from the release).
#
#   1. desktop rendered  — OCR must find BOTH "System Disk" and the menu bar of
#                          the application in front: "Filer", or "Setup
#                          Assistant" where it opens at the first login
#   2. discover Command  — probe sendkey modifiers. With Setup Assistant in
#                          front, Cmd+Q must bring up its "Are you sure you want
#                          to quit" question, which is then confirmed; otherwise
#                          Cmd+Shift+R must open the Run… dialog ("Type the
#                          command to execute:")
#   3. close everything  — Cmd+W a few times
#   4. open About        — Cmd+Space, type "about this", Enter, which picks it in
#                          Menu's search. Where the search does not list it (the
#                          rc images, whose uitest opens it): Cmd+Shift+R, type
#                          "uitest aboutcomputer", Enter
#   5. About is up       — OCR must find "About This Computer" AND the menu bar
#                          (it must still be present at capture time): "Filer",
#                          or the clock at its right end while Menu's own About
#                          window is in front and the bar shows no menus
#   6. capture           — screendump THIS frame -> screenshot/gershwin-on-<flavor>.png,
#                          the ONLY published screenshot (About This Computer + desktop)
#
# The Command modifier and the About-opening command are the two things that can
# only be confirmed on a real boot, so step 2 auto-probes the modifier and each
# failure prints a precise, actionable reason (wrong modifier vs. uitest/-d).
set -u

SOCK=tests/mon.sock
DESKTOP_DEADLINE=120
ABOUT_DEADLINE=25
CMD="${GATE_ABOUT_CMD:-uitest aboutcomputer}"            # run via the Run… dialog
MODS="${GATE_CMD_MODS:-alt meta_l altgr meta_r ctrl}"    # GNUstep Command modifier — probed
FLAVOR="${GATE_FLAVOR:-desktop}"                         # which flavor we're testing (from the caller workflow)
SHOT="screenshot/gershwin-on-${FLAVOR}.png"              # the ONE published screenshot
SOFT="${GATE_SOFT:-false}"                               # dev channel: don't block — publish anyway,
                                                         # stamp the failed checks onto the screenshot in red

mon()  { printf '%s\n' "$*" | socat -t2 - "UNIX-CONNECT:$SOCK" >/dev/null 2>&1 || true; }
key()  { mon "sendkey $1"; sleep 0.25; }
park() {   # shove the (relative PS/2) pointer hard into the bottom-right corner so
    # it doesn't sit over the centred About window in the published screenshot.
    mon "mouse_move 20000 20000"; sleep 0.4;
}
click() { mon "mouse_button 1"; sleep 0.2; mon "mouse_button 0"; sleep 0.2; }   # where the pointer is
dump() { mon "screendump $1"; sleep 0.6; }
ocr()  {   # OCR the whole frame (reads the menu bar: "Filer", etc.)
    command -v tesseract >/dev/null 2>&1 || return 1
    magick "$1" -resize 200% "$1.png" 2>/dev/null || convert "$1" -resize 200% "$1.png" 2>/dev/null || return 1
    tesseract "$1.png" - 2>/dev/null | tr -d '\r'
}
ocr_corner() {   # OCR just the top-right corner where the "System Disk" volume
    # icon lives. Its ~11px label is invisible to a full-frame OCR pass but reads
    # cleanly cropped, greyscaled and upscaled hard. CRITICAL: the crop must start
    # BELOW the menu bar (+0+28) — if it includes the top row, tesseract locks onto
    # the big "CPU/RAM/clock" menu-bar text and drops the tiny label entirely. With
    # the menu bar excluded, --psm 6 (single uniform block) reads "System Disk"
    # reliably; the default psm 3 and the sparse modes (psm 11/12) do not. Verified
    # against real captured frames.
    command -v tesseract >/dev/null 2>&1 || return 1
    magick "$1" -gravity NorthEast -crop 42%x14%+0+28 +repage -colorspace Gray -resize 400% "$1.ne.png" 2>/dev/null \
      || convert "$1" -gravity NorthEast -crop 42%x14%+0+28 +repage -colorspace Gray -resize 400% "$1.ne.png" 2>/dev/null || return 1
    tesseract "$1.ne.png" - --psm 6 2>/dev/null | tr -d '\r'
}
ocr_bar() {   # OCR the right end of the menu bar: the status items and the clock.
    # They are there whichever application is in front, also while Menu's own
    # About This Computer window is and the bar shows no menus at all. A fixed
    # width, because the status items do not grow with the screen.
    command -v tesseract >/dev/null 2>&1 || return 1
    magick "$1" -gravity NorthEast -crop 380x24+0+0 +repage -colorspace Gray -resize 400% "$1.bar.png" 2>/dev/null \
      || convert "$1" -gravity NorthEast -crop 380x24+0+0 +repage -colorspace Gray -resize 400% "$1.bar.png" 2>/dev/null || return 1
    tesseract "$1.bar.png" - --psm 7 2>/dev/null | tr -d '\r'
}
has() { printf '%s' "$2" | grep -qiE "$1"; }             # has REGEX TEXT
# The file manager's name in the menu bar. The rc images still ship Workspace,
# the dev images Filer.
FILE_MANAGER='Filer|Workspace'
type_str() {
    s=$1
    while [ -n "$s" ]; do
        ch=$(printf '%.1s' "$s"); s=${s#?}
        case "$ch" in ' ') key spc ;; *) key "$ch" ;; esac
    done
}
relogin() {   # re-submit the greeter login. The loginwindow step fires its
    # keystrokes once, early — if the greeter wasn't interactive yet (a slow
    # flavor can pass boot-test on a not-quite-ready frame), 'admin' half-lands
    # and never submits. Clear the field, retype admin, and submit via BOTH the
    # Enter and Tab->Enter flows. Only ever called while the greeter is still
    # on-screen (see the OCR guard below), so it can't disturb a live desktop.
    n=0; while [ "$n" -lt 24 ]; do key backspace; n=$((n + 1)); done
    type_str admin
    key ret; sleep 0.6; key tab; sleep 0.3; key ret; sleep 0.6; key ret
}
save_shot() {   # copy $1 (or a fresh screendump) to the published $SHOT
    if [ -n "${1:-}" ] && [ -s "${1:-}" ]; then cp "$1" tests/desktop.ppm 2>/dev/null || true
    else mon "screendump tests/desktop.ppm"; sleep 1; fi
    magick tests/desktop.ppm "$SHOT" 2>/dev/null || convert tests/desktop.ppm "$SHOT" 2>/dev/null || true
}

# --- failure handling ---------------------------------------------------------
# Hard mode (rc): the first failed check exits non-zero and blocks the publish.
# Soft mode (dev, GATE_SOFT=true): failed checks are recorded and stamped onto the
# published screenshot in red, but the job still succeeds so the dev ISO ships.
FAILS=""; LAST=""
add_fail() { FAILS="${FAILS}${FAILS:+; }$1"; }
write_failures() {   # record the failed checks (one per line) for the publish step
    # to render under the screenshot in the release body. The screenshot itself is
    # left clean — the failure list is text, not baked into the image.
    mkdir -p screenshot
    : > screenshot/gate-failures.txt
    [ -n "$FAILS" ] && printf '%s' "$FAILS" | tr ';' '\n' | sed 's/^ *//; /^$/d' \
        > screenshot/gate-failures.txt
}
finish() {   # capture the final frame, record failures, exit
    save_shot "$LAST"
    write_failures
    if [ -n "$FAILS" ]; then
        echo "[desktop-test] FAILURES: $FAILS"
        if [ "$SOFT" = "true" ]; then
            echo "[desktop-test] SOFT mode — published; failures recorded for the release body (job not blocked)."
            exit 0
        fi
        exit 1
    fi
    echo "[desktop-test] PASS: 'About This Computer' + menu bar present — wrote $SHOT (the published screenshot)"
    exit 0
}
gate_fail() {   # $1 = short label (goes on the screenshot), $2 = detail (log only)
    add_fail "$1"
    echo "[desktop-test] FAIL: $1 — $2"
    [ "$SOFT" = "true" ] || finish   # hard mode: stop at the first failure
}

search_open() {   # Menu's search box is still up: its field holds what was typed,
    # in lower case on a line of its own. The result row below it reads
    # "About This Computer" as well, so that title alone is not the window.
    printf '%s\n' "$1" | grep -qE '^[^[:alpha:]]*about this[^[:alpha:]]*$'
}
wait_about() {   # poll for the About window AND the menu bar in the SAME frame;
    # sets about, menu and LAST. $1 = prefix of the frame files.
    END=$(( $(date +%s) + ABOUT_DEADLINE )); i=0
    while [ "$(date +%s)" -lt "$END" ]; do
        i=$((i + 1)); f="tests/$1-$(printf '%03d' "$i").ppm"; dump "$f"
        [ -s "$f" ] || { sleep 2; continue; }
        LAST="$f"; text=$(ocr "$f"); about=0; menu=0
        has 'About[[:space:]]*This[[:space:]]*Computer' "$text" && ! search_open "$text" && about=1
        if has "$FILE_MANAGER" "$text"; then menu=1
        elif [ "$about" -eq 1 ] && has '[0-9]{1,2}[:.][0-9]{2}' "$(ocr_bar "$f")"; then menu=1; fi
        echo "[desktop-test]   frame $i: About=$about Menu bar=$menu"
        { [ "$about" -eq 1 ] && [ "$menu" -eq 1 ]; } && break
        sleep 2
    done
}

mkdir -p tests screenshot

# --- 1. desktop rendered: "System Disk" AND the menu bar ----------------------
echo "[desktop-test] 1/5 waiting for the desktop — 'System Disk' AND 'Filer' or 'Setup Assistant' (<= ${DESKTOP_DEADLINE}s)"
END=$(( $(date +%s) + DESKTOP_DEADLINE )); i=0; up=0; sa=0; text=""; corner=""; f=""
while [ "$(date +%s)" -lt "$END" ]; do
    i=$((i + 1)); f="tests/desk-$(printf '%03d' "$i").ppm"; dump "$f"
    [ -s "$f" ] || { sleep 3; continue; }
    text=$(ocr "$f"); corner=$(ocr_corner "$f"); d=0; w=0
    # "Filer" is menu-bar text -> full-frame OCR; "System Disk" is the small
    # top-right icon label -> corner OCR (full frame can't read it).
    { has 'System[[:space:]]*Disk' "$corner" || has 'System[[:space:]]*Disk' "$text"; } && d=1
    # The Command glyph left of the application's name can swallow its first
    # letters ("ler File Edit View"): the menu that follows settles it.
    has "$FILE_MANAGER|(ler|kspace)[[:space:]]+File[[:space:]]+Edit" "$text" && w=1
    # Setup Assistant opens in front at the first login and the menu bar then
    # shows its menus, not Filer's: the desktop is up all the same.
    sa=0; [ "$w" -eq 0 ] && has 'Setup[[:space:]]*Assistant' "$text" && { sa=1; w=1; }
    echo "[desktop-test]   frame $i: System Disk=$d Filer=$w Setup Assistant=$sa"
    { [ "$d" -eq 1 ] && [ "$w" -eq 1 ]; } && { up=1; break; }
    # If the greeter's own controls are still on screen, the first login attempt
    # didn't take — re-submit admin. Guarded on greeter text so it NEVER fires on
    # a desktop that's merely still rendering (that shows no such labels), and on
    # Filer's menu bar being absent: a dialog on the desktop can carry
    # greeter-like words (e.g. "Critical Error in LoginWindow"), and typing into
    # the desktop selects the System Disk icon, whose label then no longer OCRs.
    if [ "$w" -eq 0 ] && has 'Log[[:space:]]+In([^[:alpha:]]|$)|Shut[[:space:]]*Down|Username|Restart' "$text"; then
        echo "[desktop-test]   greeter still up — re-attempting admin login"
        relogin
    fi
    sleep 3
done
LAST="$f"
if [ "$up" -ne 1 ]; then
    echo "[desktop-test]   full-frame OCR:"; printf '%s\n' "${text:-<none>}" | sed 's/^/[ocr] /'
    echo "[desktop-test]   corner OCR:";     printf '%s\n' "${corner:-<none>}" | sed 's/^/[ocr-ne] /'
    gate_fail "desktop not rendered" "'System Disk'+'Filer' not both OCR'd within ${DESKTOP_DEADLINE}s"
else
    echo "[desktop-test] 1/5 PASS: desktop is up"
fi

# --- 1b. an application that crashed at login ----------------------------------
# GNUstep's "Critical Error in <application>" panel has one button, Abort, which
# is its default: Enter dismisses it and the rest of the desktop can still be
# checked and photographed. The crash itself is a failure of the image, recorded
# with the application's name (Setup Assistant, seen on NetBSD under KVM).
if has 'Critical[[:space:]]*Error[[:space:]]*in' "$text"; then
    crashed=$(printf '%s' "$text" | tr '\n' ' ' | sed -n 's/.*Critical[[:space:]]*Error[[:space:]]*in[[:space:]]*\([[:alnum:]]*\).*/\1/p')
    printf '%s\n' "$text" | sed 's/^/[ocr] /'
    gate_fail "${crashed:-an application} crashed at login" "a 'Critical Error in ${crashed:-?}' panel is up"
    # The panel belongs to an application that never became the active one,
    # so nothing has the keyboard: the menu bar shows no menus. The pointer
    # still rests where it started, in the middle of the screen and so on the
    # centred panel, off its button: a click there gives the panel the
    # keyboard, Enter aborts, and a second click, now on the desktop, makes
    # Filer the active application for the steps that follow.
    click; sleep 1
    key ret; sleep 3
    click; sleep 2
    sa=0
fi

# --- 2. discover the Command modifier -----------------------------------------
MOD=""; RUN_KEYS=""
# With Setup Assistant in front the Run… chord would go to it, so probe with
# Cmd+Q instead: the right modifier brings up "Are you sure you want to quit
# Setup Assistant?", whose default button (Enter) quits it and leaves Filer
# in front. A wrong one types a letter into a page with no text field.
if [ "$sa" -eq 1 ]; then
    echo "[desktop-test] 2/5 probing Command modifier (Cmd+Q must ask to quit Setup Assistant)"
    # Setup Assistant is on screen before it takes the keyboard: on a fast (KVM)
    # VM the first round can come too early and no candidate does anything, so
    # go through the candidates up to three times, a few seconds apart.
    round=0
    while [ -z "$MOD" ] && [ "$round" -lt 3 ]; do
    round=$((round + 1)); sleep 5
    for cand in $MODS; do
        mon "sendkey ${cand}-q"
        # The question can take a few seconds to be drawn on a slow (TCG) VM;
        # seen late it would be credited to the next candidate.
        n=0; asked=0
        while [ "$n" -lt 4 ] && [ "$asked" -eq 0 ]; do
            sleep 1.5; n=$((n + 1)); f="tests/quit-${cand}-${n}.ppm"; dump "$f"
            has 'want[[:space:]]*to[[:space:]]*quit|quit[[:space:]]*Setup' "$(ocr "$f")" && asked=1
        done
        if [ "$asked" -eq 1 ]; then
            MOD="$cand"; RUN_KEYS="${cand}-shift-r"
            echo "[desktop-test]   Command modifier = '$cand' — quitting Setup Assistant"
            key ret
            n=0; while [ "$n" -lt 10 ]; do
                sleep 2; n=$((n + 1)); f="tests/quit-done-$(printf '%02d' "$n").ppm"; dump "$f"
                [ -s "$f" ] || continue
                LAST="$f"; has "$FILE_MANAGER" "$(ocr "$f")" && break
            done
            break
        fi
        echo "[desktop-test]   '${cand}-q' did not ask to quit Setup Assistant (round $round)"
    done
    done
else
echo "[desktop-test] 2/5 probing Command modifier (Cmd+Shift+R must open the Run… dialog)"
# Run… uses NSCommandKeyMask|NSShiftKeyMask + "R" (Filer's Tools menu), so
# the chord is Cmd+SHIFT+R. Probe each candidate Command modifier WITH shift.
for cand in $MODS; do
    key esc; key esc
    combo="${cand}-shift-r"
    mon "sendkey $combo"; sleep 1.2
    f="tests/run-${cand}.ppm"; dump "$f"
    t=$(ocr "$f")
    if has 'command to execute|Type the command' "$t"; then
        MOD="$cand"; RUN_KEYS="$combo"
        echo "[desktop-test]   Command modifier = '$cand' — '$combo' opened the Run… dialog"; key esc; break
    fi
    echo "[desktop-test]   '$combo' did not open Run… (OCR: $(printf '%s' "$t" | tr '\n' ' ' | grep -oiE 'run|cancel|command' | tr '\n' ',' | sed 's/,$//'))"
done
fi
if [ -z "$MOD" ]; then
    echo "[desktop-test]   -> the QEMU keyname for GNUstep's Command modifier is wrong (see run-*.ppm and quit-*.ppm in boot-artifacts),"
    echo "[desktop-test]      or the detection missed the dialog. Set GATE_CMD_MODS and re-run."
    gate_fail "Command modifier not found" "no modifier opened the Run… dialog or asked to quit Setup Assistant (tried: $MODS)"
fi

# --- 3 & 4. close windows, then open About This Computer (needs the modifier) --
if [ -n "$MOD" ]; then
    echo "[desktop-test] 3/5 closing open windows (Cmd+W x5)"
    n=0; while [ "$n" -lt 5 ]; do mon "sendkey ${MOD}-w"; sleep 0.4; n=$((n + 1)); done
fi

search_about() {   # Menu's search (Cmd+Space) finds its menu items by title, the
    # system menu's first, and Enter chooses the highlighted one. Keyboard only,
    # like the rest of this gate. Fails when the search does not list About.
    key esc
    mon "sendkey ${MOD}-spc"; sleep 1.5
    type_str "about this"; sleep 1.5
    # Enter only once the result row is listed (the first search of a session
    # takes a moment), and again while the box stays up.
    n=0; listed=0
    while [ "$n" -lt 8 ]; do
        n=$((n + 1)); f="tests/search-$(printf '%03d' "$n").ppm"; dump "$f"
        text=$(ocr "$f")
        search_open "$text" || break
        if has 'About[[:space:]]*This[[:space:]]*Computer' "$text"; then
            echo "[desktop-test]   search lists About This Computer — Enter"
            key ret; listed=1
        fi
        sleep 2
    done
    [ "$listed" -eq 1 ]
}

# --- 5. About This Computer up AND the menu bar STILL present -----------------
# Require BOTH "About This Computer" and the menu bar in the SAME (final) frame.
# The menu bar was checked in step 1, but it can crash/vanish between then and
# the capture (gershwin-desktop/gershwin-components#98) — we must never publish
# a menu-less screenshot, and a menu that dies after login must fail here.
about=0; menu=0
if [ -n "$MOD" ]; then
    echo "[desktop-test] 4/5 opening About This Computer (${MOD}-spc -> 'about this' in Menu's search)"
    # Twice, as the first keys can come before Menu takes them.
    if search_about || search_about; then
        park   # get the pointer out of the About window before the frame is captured
        echo "[desktop-test] 5/5 verifying 'About This Computer' + menu bar (<= ${ABOUT_DEADLINE}s)"
        wait_about about-search
    fi
    if [ "$about" -ne 1 ]; then
        echo "[desktop-test]   no About window from Menu's search — trying the Run… dialog ($RUN_KEYS -> '$CMD')"
        key esc
        mon "sendkey $RUN_KEYS"; sleep 1
        type_str "$CMD"
        key ret
        park
        wait_about about
    fi
fi

# --- 6. record any About/menu failure, then capture + (soft) annotate + exit --
if [ "$about" -eq 1 ] && [ "$menu" -ne 1 ]; then
    echo "[desktop-test]   About is up but the menu bar is gone (crashed after step 1) — see gershwin-components#98."
    gate_fail "menu bar missing" "About up but menu bar absent at capture (#98)"
elif [ "$about" -ne 1 ]; then
    if [ -n "$MOD" ]; then
        echo "[desktop-test]   no About window — neither 'about this' in Menu's search nor '$CMD' in the Run… dialog"
        echo "[desktop-test]      (only images with Workspace have uitest, or uitest is not on PATH) opened one."
        gate_fail "About window absent" "neither Menu's search nor uitest produced an About window"
    else
        gate_fail "About window absent" "skipped — no Command modifier"
    fi
fi
finish
