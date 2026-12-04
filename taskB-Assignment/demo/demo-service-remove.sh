#!/usr/bin/env bash
# After the demo: stop the service and delete its unit file.
set -euo pipefail
"$(dirname "$0")/demo-service-stop.sh"
rm -f "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/fibrewatch-demo.service"
systemctl --user daemon-reload 2>/dev/null || true
echo "removed fibrewatch-demo.service"
