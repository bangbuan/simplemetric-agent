#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
TARGETS_FILE="${DATA_DIR}/target.list"
LOCK_FILE="${DATA_DIR}/state/sync-targets.lock"
LOG_TAG="server-agent-sync"

log() {
  logger -t "$LOG_TAG" "$*" 2>/dev/null || true
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$LOG_TAG" "$*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
    --out=*) TARGETS_FILE="${1#*=}" ;;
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

HTTP_TIMEOUT="${HTTP_TIMEOUT:-10}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-5}"
TLS_INSECURE="${TLS_INSECURE:-0}"

AGENT_ID="${AGENT_ID:-}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
[[ -n "$AGENT_ID" || ! -r "${DATA_DIR}/agentid" ]] || AGENT_ID="$(tr -d '[:space:]' < "${DATA_DIR}/agentid")"
[[ -n "$AGENT_TOKEN" || ! -r "${DATA_DIR}/token" ]] || AGENT_TOKEN="$(tr -d '[:space:]' < "${DATA_DIR}/token")"

MASTER_BASE_URL="${MASTER_BASE_URL:-}"
SYNC_TARGET_URL="${SYNC_TARGET_URL:-${MASTER_BASE_URL:+${MASTER_BASE_URL}/getprobelist.php}}"

if [[ -z "$SYNC_TARGET_URL" ]]; then
  log "SYNC_TARGET_URL / MASTER_BASE_URL belum diatur."
  exit 1
fi
if [[ -z "$AGENT_ID" || -z "$AGENT_TOKEN" ]]; then
  log "AGENT_ID atau AGENT_TOKEN kosong."
  exit 1
fi

mkdir -p "$(dirname "$TARGETS_FILE")" "$(dirname "$LOCK_FILE")"

exec 9>"$LOCK_FILE"
flock -n 9 || { log "Sinkronisasi target lain sedang berjalan, skip."; exit 0; }

TMP_BODY="$(mktemp)"
TMP_HDR="$(mktemp)"
trap 'rm -f "$TMP_BODY" "$TMP_HDR"' EXIT

curl_opts=(-sS --fail-with-body --max-time "$HTTP_TIMEOUT" --connect-timeout "$CURL_CONNECT_TIMEOUT" -D "$TMP_HDR")
[[ "$TLS_INSECURE" == "1" ]] && curl_opts+=(-k)

ETAG_FILE="${TARGETS_FILE}.etag"
if [[ -f "$TARGETS_FILE" && -r "$ETAG_FILE" ]]; then
  ETAG_VAL="$(tr -d '\r\n' < "$ETAG_FILE")"
  [[ -n "$ETAG_VAL" ]] && curl_opts+=(-H "If-None-Match: ${ETAG_VAL}")
fi

rc=0
http_code="$(
  curl "${curl_opts[@]}" \
    -H "Accept: text/plain" \
    -H "X-Agent-Id: ${AGENT_ID}" \
    -H "X-Agent-Token: ${AGENT_TOKEN}" \
    -o "$TMP_BODY" \
    -w '%{http_code}' \
    "$SYNC_TARGET_URL" 2>/dev/null
)" || rc=$?

if [[ "$rc" -ne 0 ]]; then
  log "Gagal sync target (rc=${rc}, http=${http_code:-000})."
  exit 1
fi

[[ "$http_code" == "304" ]] && { log "Target belum berubah (HTTP 304)."; exit 0; }
if [[ "$http_code" -lt 200 || "$http_code" -ge 300 ]]; then
  log "Respons HTTP tidak valid: ${http_code}."
  exit 1
fi

if grep -qiE '^\s*<!doctype html|^\s*<html' "$TMP_BODY"; then
  log "Respons berupa HTML, dibatalkan."
  exit 1
fi

if [[ -f "$TARGETS_FILE" ]] && cmp -s "$TMP_BODY" "$TARGETS_FILE"; then
  log "Target sama, tidak ada perubahan."
else
  TMP_OUT="$(mktemp "$(dirname "$TARGETS_FILE")/.target.list.XXXXXX")"
  cat "$TMP_BODY" > "$TMP_OUT"
  chmod 644 "$TMP_OUT"
  mv -f "$TMP_OUT" "$TARGETS_FILE"
  log "Target diperbarui di ${TARGETS_FILE}."
fi

# Catatan: di Ubuntu `awk` = mawk yang tidak mendukung IGNORECASE, jadi ambil
# header ETag dengan grep -i (nama header dari server: `ETag:`).
NEW_ETAG="$(grep -i '^etag:' "$TMP_HDR" 2>/dev/null | tail -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d '\r' || true)"
if [[ -n "$NEW_ETAG" ]]; then
  printf '%s\n' "$NEW_ETAG" > "$ETAG_FILE"
fi

exit 0