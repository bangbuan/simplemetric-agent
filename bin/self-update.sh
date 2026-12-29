#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
VERSION_FILE="${DATA_DIR}/version"
UPDATE_DIR="${DATA_DIR}/update"
LOCK_FILE="${DATA_DIR}/state/self-update.lock"
LOG_TAG="server-agent-update"

log() {
  logger -t "$LOG_TAG" "$*" 2>/dev/null || true
  printf '%s [%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$LOG_TAG" "$*"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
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

AGENT_ENV="${AGENT_ENV:-PROD}"
if [[ "$AGENT_ENV" != "PROD" ]]; then
  log "Melewati self-update (AGENT_ENV=${AGENT_ENV})."
  exit 0
fi

UPDATE_URL="${UPDATE_URL:-}"
UPDATE_SHA256_URL="${UPDATE_SHA256_URL:-}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-30}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-10}"
TLS_INSECURE="${TLS_INSECURE:-0}"

if [[ -z "$UPDATE_URL" ]]; then
  log "UPDATE_URL belum diatur, skip."
  exit 0
fi

AGENT_ID="${AGENT_ID:-}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
[[ -n "$AGENT_ID" || ! -r "${DATA_DIR}/agentid" ]] || AGENT_ID="$(tr -d '[:space:]' < "${DATA_DIR}/agentid")"
[[ -n "$AGENT_TOKEN" || ! -r "${DATA_DIR}/token" ]] || AGENT_TOKEN="$(tr -d '[:space:]' < "${DATA_DIR}/token")"

read_version() {
  local file="$1"
  local raw=""
  [[ -r "$file" ]] || { printf ''; return 0; }
  raw="$(tr -d '\r\n' < "$file" 2>/dev/null || true)"
  raw="${raw#VERSION=}"
  raw="${raw#\"}"
  raw="${raw%\"}"
  raw="${raw#\'}"
  raw="${raw%\'}"
  printf '%s' "$raw"
}

CURRENT_VERSION="$(read_version "$VERSION_FILE")"
[[ -n "$CURRENT_VERSION" ]] || CURRENT_VERSION="0"

mkdir -p "$UPDATE_DIR" "$(dirname "$LOCK_FILE")"

exec 9>"$LOCK_FILE"
flock -n 9 || { log "self-update sedang berjalan, skip."; exit 0; }

TMP_DIR="$(mktemp -d "${UPDATE_DIR}/.upd.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

curl_opts=(-fsSL --max-time "$HTTP_TIMEOUT" --connect-timeout "$CURL_CONNECT_TIMEOUT")
[[ "$TLS_INSECURE" == "1" ]] && curl_opts+=(-k)

PKG_FILE="${TMP_DIR}/bundle.tar.gz"
curl "${curl_opts[@]}" \
  ${AGENT_ID:+-H "X-Agent-Id: ${AGENT_ID}"} \
  ${AGENT_TOKEN:+-H "Authorization: Bearer ${AGENT_TOKEN}"} \
  -o "$PKG_FILE" \
  "$UPDATE_URL" || {
  log "Gagal mengunduh paket update."
  exit 1
}

if [[ -n "$UPDATE_SHA256_URL" ]]; then
  SUM_FILE="${TMP_DIR}/bundle.sha256"
  curl "${curl_opts[@]}" -o "$SUM_FILE" "$UPDATE_SHA256_URL" || {
    log "Gagal mengunduh sha256."
    exit 1
  }
  expected="$(awk '{print $1}' "$SUM_FILE" | tr -d '[:space:]')"
  actual="$(sha256sum "$PKG_FILE" | awk '{print $1}')"
  if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    log "Checksum SHA256 tidak cocok."
    exit 1
  fi
fi

tar -xzf "$PKG_FILE" -C "$TMP_DIR"

NEW_VERSION="$CURRENT_VERSION"
if [[ -r "${TMP_DIR}/version" ]]; then
  NEW_VERSION="$(read_version "${TMP_DIR}/version")"
  [[ -n "$NEW_VERSION" ]] || NEW_VERSION="$CURRENT_VERSION"
fi

if [[ "$NEW_VERSION" == "$CURRENT_VERSION" ]]; then
  log "Sudah versi terbaru (${CURRENT_VERSION})."
  exit 0
fi

if [[ -d "${TMP_DIR}/bin" ]]; then
  for script in "${TMP_DIR}/bin/"*.sh; do
    [[ -e "$script" ]] || continue
    base="$(basename "$script")"
    [[ "$base" == "pushall.sh" ]] && continue
    cp -f "$script" "${BASE_DIR}/bin/${base}"
    chmod +x "${BASE_DIR}/bin/${base}"
  done
fi

if [[ -d "${TMP_DIR}/systemd" ]]; then
  for unit in "${TMP_DIR}/systemd/"*; do
    [[ -e "$unit" ]] || continue
    cp -f "$unit" "/etc/systemd/system/$(basename "$unit")"
  done
  systemctl daemon-reload
fi

printf '%s\n' "$NEW_VERSION" > "$VERSION_FILE"
chmod 644 "$VERSION_FILE"

systemctl restart server-agent-sync.timer server-agent-spool.timer server-agent-update.timer 2>/dev/null || true
systemctl restart server-agent.service 2>/dev/null || true

log "Update selesai: ${CURRENT_VERSION} -> ${NEW_VERSION}."