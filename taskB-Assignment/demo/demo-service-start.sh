#!/usr/bin/env bash
# Start the demo service: a tiny web server on http://127.0.0.1:8099/ serving demo/site/.
# As a systemd user unit (fibrewatch-demo.service) when the user's systemd is available, so it
# shows up as systemd-user:fibrewatch-demo too; otherwise as a plain background process.
set -euo pipefail
cd "$(dirname "$0")"
site="$PWD/site"
unit_dir="${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
unit="$unit_dir/fibrewatch-demo.service"

if systemctl --user show-environment >/dev/null 2>&1; then
  if [ ! -f "$unit" ] || ! grep -qF "$site" "$unit"; then
    mkdir -p "$unit_dir"
    cat >"$unit" <<UNIT
[Unit]
Description=fibrewatch demo service (a tiny web server on 127.0.0.1:8099)

[Service]
ExecStart=/usr/bin/env python3 -m http.server 8099 --bind 127.0.0.1 --directory $site
UNIT
    systemctl --user daemon-reload
  fi
  systemctl --user start fibrewatch-demo.service
  systemctl --user --no-pager status fibrewatch-demo.service | head -3
else
  # No systemd user instance (e.g. some shared servers): run it in the background instead.
  nohup python3 -m http.server 8099 --bind 127.0.0.1 --directory "$site" >/dev/null 2>&1 &
  echo $! >/tmp/fibrewatch-demo.pid
  echo "demo service started without systemd (pid $(cat /tmp/fibrewatch-demo.pid))"
fi
