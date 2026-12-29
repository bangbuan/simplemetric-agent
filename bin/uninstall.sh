#!/usr/bin/env bash
set -euo pipefail

INSTALL_ROOT="/opt/server-agent"
SYSTEMD_DIR="/etc/systemd/system"
FORCE=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes|--force) FORCE=1 ;;
    *) echo "Argumen tidak dikenal: $1" >&2; exit 2 ;;
  esac
  shift
done

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Error: jalankan sebagai root atau dengan sudo." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
if [[ "$BASE_DIR" != "$INSTALL_ROOT" ]]; then
  echo "Error: uninstall.sh hanya boleh dijalankan dari ${INSTALL_ROOT} (saat ini: ${BASE_DIR})." >&2
  exit 1
fi

if [[ "$FORCE" -ne 1 ]]; then
  if [[ ! -r /dev/tty ]]; then
    echo "Error: gunakan --yes untuk uninstall non-interaktif." >&2
    exit 1
  fi
  printf 'Hapus instalasi %s dan unit systemd server-agent? [y/N]: ' "$INSTALL_ROOT" >/dev/tty
  read -r answer </dev/tty || true
  case "$answer" in
    y|Y|yes|YES) ;;
    *) echo "Dibatalkan."; exit 0 ;;
  esac
fi

units=(
  "server-agent.service"
  "server-agent-sync.service"
  "server-agent-sync.timer"
  "server-agent-spool.service"
  "server-agent-spool.timer"
  "server-agent-update.service"
  "server-agent-update.timer"
)

for unit in "${units[@]}"; do
  systemctl stop "$unit" 2>/dev/null || true
  systemctl disable "$unit" 2>/dev/null || true
  rm -f "${SYSTEMD_DIR}/${unit}"
done

systemctl daemon-reload 2>/dev/null || true

rm -rf "$INSTALL_ROOT"

echo "Uninstall selesai: ${INSTALL_ROOT} dan unit systemd telah dihapus."