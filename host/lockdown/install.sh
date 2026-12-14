#!/bin/bash
# Host Claude lock installer (Lucas 2026-11-27). Run as root:
#   sudo bash install.sh settings   # root-owned managed settings + lock hook (the only step needed)
#   sudo bash install.sh status
#   sudo bash install.sh uninstall  # escape hatch: removes managed-settings.json (lock off)
#   sudo bash install.sh apparmor   # ONLY if Claude's sandbox is turned on later (it is off)
#
# apparmor: Ubuntu's /etc/apparmor.d/bwrap-userns-restrict confines bubblewrap's children to
#   unpriv_bwrap ("audit deny capability"), so Claude's apply-seccomp step fails with
#   "nested userns is capability-restricted". The fix from code.claude.com/docs/en/sandboxing
#   ("Add an AppArmor profile for bubblewrap") is an unconfined bwrap profile with userns. Both
#   files name the profile "bwrap", so Ubuntu's one is disabled. Effect: bwrap may create user
#   namespaces again, as on Ubuntu 22.04. The sysctl restriction stays on for every other program.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }

apparmor() {
    cat > /etc/apparmor.d/bwrap <<'EOF'
abi <abi/4.0>,
include <tunables/global>

profile bwrap /usr/bin/bwrap flags=(unconfined) {
  userns,
  include if exists <local/bwrap>
}
EOF
    if [ -f /etc/apparmor.d/bwrap-userns-restrict ]; then
        apparmor_parser -R /etc/apparmor.d/bwrap-userns-restrict 2>/dev/null || true
        ln -sf /etc/apparmor.d/bwrap-userns-restrict /etc/apparmor.d/disable/bwrap-userns-restrict
    fi
    apparmor_parser -r /etc/apparmor.d/bwrap
    echo "apparmor: /etc/apparmor.d/bwrap loaded; bwrap-userns-restrict disabled"
}

settings() {
    python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$HERE/managed-settings.json"
    grep -q '/etc/claude-code/hooks/host-lock-hook.py' "$HERE/managed-settings.json" \
        || { echo "managed-settings.json points at a test hook path; rebuild without --hook" >&2; exit 1; }
    install -d -o root -g root -m 755 /etc/claude-code /etc/claude-code/hooks
    install -o root -g root -m 755 "$HERE/host-lock-hook.py" /etc/claude-code/hooks/host-lock-hook.py
    install -o root -g root -m 644 "$HERE/managed-settings.json" /etc/claude-code/managed-settings.json
    echo "settings: installed. Restart every host Claude session; check /status and /sandbox."
}

status() {
    ls -la /etc/claude-code /etc/claude-code/hooks 2>&1 || true
    sha256sum "$HERE/managed-settings.json" /etc/claude-code/managed-settings.json \
              "$HERE/host-lock-hook.py" /etc/claude-code/hooks/host-lock-hook.py 2>&1 || true
    aa-status 2>/dev/null | grep -E 'bwrap' || true
    sysctl kernel.apparmor_restrict_unprivileged_userns
}

uninstall() {
    rm -f /etc/claude-code/managed-settings.json
    echo "uninstall: managed-settings.json removed (lock OFF). Hook file kept. Restart sessions."
}

case "${1:-}" in
    apparmor) apparmor ;;
    settings) settings ;;
    status) status ;;
    uninstall) uninstall ;;
    *) sed -n '2,6p' "$0"; exit 1 ;;
esac
