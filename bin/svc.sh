#!/usr/bin/env bash
set -euo pipefail

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Error: jalankan sebagai root atau dengan sudo." >&2
  exit 1
fi

ACTION="${1:-status}"

UNITS=(
  "server-agent.service"
  "server-agent-sync.timer"
  "server-agent-spool.timer"
  "server-agent-update.timer"
)

ONESHOT_UNITS=(
  "server-agent-sync.service"
  "server-agent-spool.service"
  "server-agent-update.service"
)

case "$ACTION" in
  start)
    for u in "${UNITS[@]}"; do
      systemctl start "$u"
    done
    ;;
  stop)
    for u in "${UNITS[@]}"; do
      systemctl stop "$u"
    done
    for u in "${ONESHOT_UNITS[@]}"; do
      systemctl stop "$u" 2>/dev/null || true
    done
    ;;
  restart)
    systemctl daemon-reload
    for u in "${UNITS[@]}"; do
      systemctl restart "$u"
    done
    ;;
  status)
    systemctl status "${UNITS[@]}" --no-pager || true
    echo
    systemctl list-timers --all | grep -E "server-agent|NEXT" || true
    ;;
  *)
    echo "Usage: $0 {start|stop|restart|status}" >&2
    exit 2
    ;;
esac