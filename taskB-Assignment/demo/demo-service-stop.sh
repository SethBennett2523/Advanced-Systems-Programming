#!/usr/bin/env bash
# Stop the demo service started by demo-service-start.sh.
set -euo pipefail
if [ -f /tmp/fibrewatch-demo.pid ]; then
  kill "$(cat /tmp/fibrewatch-demo.pid)" 2>/dev/null || true
  rm -f /tmp/fibrewatch-demo.pid
  echo "demo service stopped (background process)"
fi
if systemctl --user show-environment >/dev/null 2>&1; then
  systemctl --user stop fibrewatch-demo.service 2>/dev/null || true
  systemctl --user reset-failed fibrewatch-demo.service 2>/dev/null || true
  echo "fibrewatch-demo.service: $(systemctl --user is-active fibrewatch-demo.service || true)"
fi
