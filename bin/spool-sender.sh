#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
SPOOL_DIR="${DATA_DIR}/spool"
LOCK_FILE="${DATA_DIR}/state/spool-sender.lock"
LOG_TAG="server-agent-spool"

log() {
  logger -t "$LOG_TAG" "$*" 2>/dev/null || true
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$LOG_TAG" "$*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
    --spool=*) SPOOL_DIR="${1#*=}" ;;
    *) echo "Argumen tidak dikenal: $1" >&2; exit 2 ;;
  esac
  shift
done

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

SPOOL_DIR="${SPOOL_DIR:-${DATA_DIR}/spool}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-10}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-5}"
TLS_INSECURE="${TLS_INSECURE:-0}"
BATCH_LIMIT="${BATCH_LIMIT:-50}"

AGENT_ID="${AGENT_ID:-}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
[[ -n "$AGENT_ID" || ! -r "${DATA_DIR}/agentid" ]] || AGENT_ID="$(tr -d '[:space:]' < "${DATA_DIR}/agentid")"
[[ -n "$AGENT_TOKEN" || ! -r "${DATA_DIR}/token" ]] || AGENT_TOKEN="$(tr -d '[:space:]' < "${DATA_DIR}/token")"

MASTER_BASE_URL="${MASTER_BASE_URL:-}"
UPLOAD_URL="${UPLOAD_URL:-${MASTER_BASE_URL:+${MASTER_BASE_URL}/upload.php}}"

if [[ -z "$UPLOAD_URL" ]]; then
  log "UPLOAD_URL / MASTER_BASE_URL belum diatur."
  exit 1
fi

AGENT_VERSION="dev"
if [[ -r "${DATA_DIR}/version" ]]; then
  AGENT_VERSION="$(tr -d '\r\n' < "${DATA_DIR}/version" 2>/dev/null || true)"
  AGENT_VERSION="${AGENT_VERSION#VERSION=}"
  AGENT_VERSION="${AGENT_VERSION#\"}"
  AGENT_VERSION="${AGENT_VERSION%\"}"
  AGENT_VERSION="${AGENT_VERSION#\'}"
  AGENT_VERSION="${AGENT_VERSION%\'}"
  [[ -n "$AGENT_VERSION" ]] || AGENT_VERSION="dev"
fi

mkdir -p "$SPOOL_DIR" "$(dirname "$LOCK_FILE")"

exec 9>"$LOCK_FILE"
flock -n 9 || { log "spool-sender sudah berjalan, skip."; exit 0; }

curl_opts=(-sS --fail-with-body --max-time "$HTTP_TIMEOUT" --connect-timeout "$CURL_CONNECT_TIMEOUT")
[[ "$TLS_INSECURE" == "1" ]] && curl_opts+=(-k)

sent=0
failed=0
dropped=0

while IFS= read -r file; do
  [[ -f "$file" ]] || continue

  ts_epoch="$(stat -c '%Y' "$file" 2>/dev/null || date +%s)"
  rc=0
  http_code="$(curl "${curl_opts[@]}" \
    -X POST \
    -H "Content-Type: text/plain; charset=utf-8" \
    -H "X-Agent-Id: ${AGENT_ID}" \
    -H "X-Agent-Version: ${AGENT_VERSION}" \
    -H "X-Collected-Epoch: ${ts_epoch}" \
    -H "X-Replay: 1" \
    -H "X-Spool-Replay: 1" \
    ${AGENT_TOKEN:+-H "Authorization: Bearer ${AGENT_TOKEN}"} \
    --data-binary @"$file" \
    -o /dev/null \
    -w '%{http_code}' \
    "$UPLOAD_URL" 2>/dev/null)" || rc=$?

  if [[ "$rc" -eq 0 ]]; then
    rm -f "$file"
    sent=$((sent + 1))
    continue
  fi

  # Payload/protokol yang ditolak permanen tidak akan pernah sukses saat diulang:
  # hapus agar tidak memblokir antrean. 401/403 tidak dihapus (kredensial bisa diperbaiki).
  case "${http_code:-000}" in
    400|404|405|413|415|422)
      log "Payload spool ditolak master (http=${http_code}, file=$(basename "$file")); dihapus."
      rm -f "$file"
      dropped=$((dropped + 1))
      continue
      ;;
  esac

  failed=$((failed + 1))
  break
done < <(find "$SPOOL_DIR" -maxdepth 1 -type f -name '*.raw' 2>/dev/null | sort | head -n "$BATCH_LIMIT")

if [[ "$sent" -gt 0 || "$failed" -gt 0 || "$dropped" -gt 0 ]]; then
  log "Selesai replay spool: sent=${sent}, failed=${failed}, dropped=${dropped}."
fi