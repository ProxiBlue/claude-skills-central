#!/bin/bash
# X11 lockdown for the host display. Lucas 2026-11-27: containers must still push Chrome windows
# to the desktop (watch work, log in by hand), but must not be able to drive the host.
#
# Before: xhost had LOCAL: (from `xhost +local:root` in ~/.bashrc) and SI:localuser:lucas (Ubuntu
# /etc/X11/Xsession.d/35x11-common_xhost-local). Container processes run as uid 1000, so they
# connected with no cookie as TRUSTED clients: they could type into host terminals (XTEST),
# read other windows and grab the screen. That includes answering Claude permission prompts.
#
# After: host-based access is removed, so every client needs a cookie. Host apps keep the trusted
# cookie in ~/.Xauthority. Containers get an UNTRUSTED cookie (X SECURITY extension, as ssh -X
# does): their windows still show and take input when you focus them, but they can't see or
# touch trusted windows and get no XTEST.
#
# Output: ~/.config/x11-untrusted/xauth (FamilyWild entry, so the container hostname doesn't
# matter). Containers mount the directory (not the file: this script replaces it atomically)
# and set XAUTHORITY to it. X keeps cookies in memory, so this runs at every login
# (~/.config/autostart/x11-lockdown.desktop).
#
# Undo for one session:  xhost +si:localuser:$(id -un)
set -u
D="${DISPLAY:-:0}"
DIR="$HOME/.config/x11-untrusted"
OUT="$DIR/xauth"
log() { printf '%s x11-lockdown: %s\n' "$(date -Is)" "$*" >> "$DIR/lockdown.log"; }

mkdir -p "$DIR" && chmod 700 "$DIR"
gen=$(mktemp "$DIR/.gen.XXXXXX") || exit 1
wild=$(mktemp "$DIR/.wild.XXXXXX") || exit 1
trap 'rm -f "$gen" "$wild"' EXIT

# Xlib authenticates this request with the trusted cookie in $XAUTHORITY; -f names the file
# that receives the new untrusted cookie. timeout 0 = no expiry while X runs.
if ! xauth -q -f "$gen" generate "$D" . untrusted timeout 0 2>>"$DIR/lockdown.log"; then
    log "generate failed on $D; leaving xhost unchanged"
    exit 1
fi
xauth -q -f "$gen" nlist | sed -e 's/^..../ffff/' | xauth -q -f "$wild" nmerge -
chmod 600 "$wild"
mv -f "$wild" "$OUT"

xhost -local: >/dev/null 2>&1
xhost -si:localuser:"$(id -un)" >/dev/null 2>&1
log "untrusted cookie written; xhost now: $(xhost 2>&1 | tr '\n' ' ')"

# Containers: no XAUTHORITY is set there, so Xlib reads $HOME/.Xauthority. DDEV copies the
# global ~/.ddev/homeadditions into every web container's home at `ddev start` (no per-project
# .ddev edit, so no LIVE-branch drift). Web containers already running get a fresh copy now;
# the cookie changes at every login because X keeps cookies in memory.
HA="$HOME/.ddev/homeadditions"
if [ -d "$HA" ]; then
    install -m 600 "$OUT" "$HA/.Xauthority" && log "homeadditions/.Xauthority refreshed"
fi
if command -v docker >/dev/null 2>&1; then
    for c in $(docker ps --filter label=com.ddev.platform=ddev --format '{{.Names}}' 2>/dev/null | grep -- '-web$'); do
        docker exec -i "$c" bash -c 'umask 077; cat > "$HOME/.Xauthority"' < "$OUT" 2>/dev/null \
            && log "refreshed $c" || log "refresh FAILED $c"
    done
fi
