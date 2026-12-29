#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
CT_BIN="${SCRIPT_DIR}/ct.sh"
LOCK_FILE="${DATA_DIR}/state/agentd.lock"
LOG_TAG="server-agentd"

log() {
  logger -t "$LOG_TAG" "$*" 2>/dev/null || true
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$LOG_TAG" "$*"
}

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

INTERVAL="${INTERVAL:-3}"
[[ "$INTERVAL" =~ ^[0-9]+$ && "$INTERVAL" -gt 0 ]] || INTERVAL=3

mkdir -p "${DATA_DIR}/state" "${DATA_DIR}/spool" "${DATA_DIR}/logs"

exec 9>"$LOCK_FILE"
flock -n 9 || {
  log "agentd sudah berjalan, keluar."
  exit 0
}

RUNNING=1
FAIL_STATE=0
trap 'RUNNING=0' TERM INT

log "Mulai loop (interval=${INTERVAL}s, data_dir=${DATA_DIR})."

while [[ "$RUNNING" -eq 1 ]]; do
  tick_start="$(date +%s)"

  if [[ -x "$CT_BIN" ]]; then
    ct_rc=0
    "$CT_BIN" --env="$ENV_FILE" --upload || ct_rc=$?
    if [[ "$ct_rc" -ne 0 ]]; then
      if [[ "$FAIL_STATE" -eq 0 ]]; then
        log "Upload gagal (rc=${ct_rc}); payload disimpan ke spool."
        FAIL_STATE=1
      fi
    elif [[ "$FAIL_STATE" -eq 1 ]]; then
      log "Upload kembali normal."
      FAIL_STATE=0
    fi
  else
    log "Error: ${CT_BIN} tidak executable."
  fi

  elapsed=$(( $(date +%s) - tick_start ))
  sleep_sec=$(( INTERVAL - elapsed ))
  if [[ "$sleep_sec" -gt 0 ]]; then
    sleep "$sleep_sec" &
    wait $! 2>/dev/null || true
  fi
done

log "Loop dihentikan."