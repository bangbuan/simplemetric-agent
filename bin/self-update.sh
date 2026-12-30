#!/usr/bin/env bash
set -u
set -o pipefail

# Self-update agen (khusus AGENT_ENV=PROD):
#   1. git fetch + merge --ff-only di REPO_DIR (hanya tarik, tidak pernah commit/push)
#   2. bandingkan versi repo (REPO_DIR/version) dengan versi terpasang (data/version)
#   3. bila berbeda, jalankan REPO_DIR/bin/install.sh (installer dari kode terbaru)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
VERSION_FILE="${DATA_DIR}/version"
REPO_FILE="${DATA_DIR}/repodir"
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

# REPO_DIR: dari agent.env (diisi install.sh), fallback ke file data/repodir.
REPO_DIR="${REPO_DIR:-}"
if [[ -z "$REPO_DIR" && -r "$REPO_FILE" ]]; then
  REPO_DIR="$(sed -n "s/^REPO_DIR=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}$/\1/p" "$REPO_FILE" | head -n 1)"
fi

if [[ -z "$REPO_DIR" ]]; then
  log "REPO_DIR belum diatur (agent.env / ${REPO_FILE}); jalankan install.sh dari repo terlebih dahulu."
  exit 1
fi
if [[ ! -d "$REPO_DIR" ]]; then
  log "REPO_DIR tidak ditemukan: ${REPO_DIR}"
  exit 1
fi

mkdir -p "$(dirname "$LOCK_FILE")"

exec 9>"$LOCK_FILE"
flock -n 9 || { log "self-update sedang berjalan, skip."; exit 0; }

# Cegah prompt kredensial Git saat dijalankan dari systemd/cron.
export GIT_TERMINAL_PROMPT=0

if ! git -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  log "REPO_DIR bukan repository Git: ${REPO_DIR}"
  exit 1
fi

branch="$(git -C "$REPO_DIR" symbolic-ref -q --short HEAD || true)"
if [[ -z "$branch" ]]; then
  log "Repo ${REPO_DIR} dalam kondisi detached HEAD; update dibatalkan."
  exit 1
fi

if ! git -C "$REPO_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  log "Branch ${branch} belum memiliki upstream; update dibatalkan."
  exit 1
fi

before="$(git -C "$REPO_DIR" rev-parse HEAD)"

# 1. Tarik perubahan (fast-forward saja; perubahan lokal/divergen dibiarkan gagal).
if ! git -C "$REPO_DIR" fetch --prune --quiet; then
  log "git fetch gagal di ${REPO_DIR}; update dibatalkan."
  exit 1
fi
if ! git -C "$REPO_DIR" merge --ff-only --quiet '@{u}' >/dev/null 2>&1; then
  log "Tidak bisa fast-forward ke '@{u}' (perubahan lokal/divergen?); update dibatalkan."
  exit 1
fi

after="$(git -C "$REPO_DIR" rev-parse HEAD)"
if [[ "$before" == "$after" ]]; then
  log "Repo ${branch} sudah terbaru (${after:0:8})."
else
  log "Repo ${branch} diperbarui: ${before:0:8} -> ${after:0:8}."
fi

# 2. Bandingkan versi terpasang dengan versi di repo.
CURRENT_VERSION="$(read_version "$VERSION_FILE")"
[[ -n "$CURRENT_VERSION" ]] || CURRENT_VERSION="0"
REPO_VERSION="$(read_version "${REPO_DIR}/version")"

if [[ -z "$REPO_VERSION" ]]; then
  log "File version tidak ditemukan di ${REPO_DIR}; update dibatalkan."
  exit 1
fi

if [[ "$REPO_VERSION" == "$CURRENT_VERSION" ]]; then
  if [[ "$before" != "$after" ]]; then
    log "Kode repo berubah tetapi versi tetap (${CURRENT_VERSION}); install.sh tidak dijalankan."
  else
    log "Sudah versi terbaru (${CURRENT_VERSION})."
  fi
  exit 0
fi

INSTALLER="${REPO_DIR}/bin/install.sh"
if [[ ! -x "$INSTALLER" ]]; then
  log "install.sh tidak ditemukan/executable di ${REPO_DIR}/bin; update dibatalkan."
  exit 1
fi

# 3. Terapkan versi baru dengan installer dari repo.
log "Versi berubah: ${CURRENT_VERSION} -> ${REPO_VERSION}; menjalankan ${INSTALLER}."
if "$INSTALLER"; then
  log "Update selesai: ${CURRENT_VERSION} -> ${REPO_VERSION}."
else
  log "install.sh gagal dijalankan; update tidak diterapkan."
  exit 1
fi
