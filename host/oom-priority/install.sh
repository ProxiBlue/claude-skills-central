#!/usr/bin/env bash
# Install OOM priority for the host (run with sudo):
#   1. earlyoom never kills the desktop session (budgie-session, dbus, lightdm)
#   2. non-ddev docker containers are first victims (oom-priority.timer)
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)

# 1. earlyoom avoid list
cfg=/etc/default/earlyoom
cp -n "$cfg" "$cfg.bak-$(date +%F)"
if ! grep -q 'budgie-session' "$cfg"; then
  sed -i 's/|wireplumber)\$/|wireplumber|budgie-session.*|budgie-daemon|dbus-daemon|dbus-broker|lightdm.*)$/' "$cfg"
fi
grep -q 'budgie-session' "$cfg" || { echo "earlyoom edit failed, check $cfg" >&2; exit 1; }

# 2. container priority timer
install -m 0755 "$here/oom-priority.sh" /usr/local/sbin/oom-priority
cat > /etc/systemd/system/oom-priority.service <<'EOF'
[Unit]
Description=Mark non-ddev docker containers as first OOM victims
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/oom-priority
EOF
cat > /etc/systemd/system/oom-priority.timer <<'EOF'
[Unit]
Description=Re-apply OOM priority to (re)started containers

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now oom-priority.timer
systemctl start oom-priority.service
systemctl restart earlyoom
grep EARLYOOM_ARGS "$cfg"
systemctl --no-pager status earlyoom | head -5
