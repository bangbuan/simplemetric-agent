#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_ROOT="/opt/server-agent"
DATA_DIR="${INSTALL_ROOT}/data"
SYSTEMD_DIR="/etc/systemd/system"

ENV_EXAMPLE="${ROOT_DIR}/agent.env.example"
ENV_FILE="${DATA_DIR}/agent.env"

if [[ ! -f "$ENV_EXAMPLE" ]]; then
  echo "Error: ${ENV_EXAMPLE} tidak ditemukan." >&2
  exit 1
fi

set_env_var() {
  local key="$1"
  local val="$2"
  local file="$3"
  local escaped
  escaped=$(printf '%s' "$val" | sed 's/[&/\]/\\&/g')

  if grep -q "^${key}=" "$file"; then
    sed -i "s/^${key}=.*/${key}=\"${escaped}\"/" "$file"
  else
    # Pastikan file diakhiri newline agar baris baru tidak menempel ke baris terakhir.
    if [[ -s "$file" && -n "$(tail -c 1 "$file")" ]]; then
      printf '\n' >> "$file"
    fi
    printf '%s="%s"\n' "$key" "$val" >> "$file"
  fi
}

read_existing_secret() {
  local file="$1"
  local key="$2"
  if [[ -r "$file" ]]; then
    tr -d '\r\n' < "$file" | xargs || true
    return 0
  fi
  if [[ -r "$ENV_FILE" ]]; then
    sed -n "s/^${key}=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}/\1/p" "$ENV_FILE" | head -n1
  fi
}

prompt_if_empty() {
  local label="$1"
  local current_val="$2"
  local silent="${3:-0}"
  local input_val=""

  if [[ -n "$current_val" ]]; then
    printf '%s' "$current_val"
    return 0
  fi

  if [[ ! -r /dev/tty ]]; then
    printf ''
    return 0
  fi

  printf '%s: ' "$label" >/dev/tty
  if [[ "$silent" == "1" ]]; then
    IFS= read -rs input_val </dev/tty || true
    printf '\n' >/dev/tty
  else
    IFS= read -r input_val </dev/tty || true
  fi

  printf '%s' "$input_val" | xargs || true
}

# 1. Acuan nilai lama di /opt/server-agent/data/
EXISTING_AGENT_ID="$(read_existing_secret "${DATA_DIR}/agentid" "AGENT_ID")"
EXISTING_TOKEN="$(read_existing_secret "${DATA_DIR}/token" "AGENT_TOKEN")"

# 2. Prompt interaktif hanya jika kosong
AGENT_ID_VAL="$(prompt_if_empty "Masukkan AGENT_ID" "$EXISTING_AGENT_ID" 0)"
TOKEN_VAL="$(prompt_if_empty "Masukkan AGENT_TOKEN" "$EXISTING_TOKEN" 1)"

# 3. Exit jika masih kosong
if [[ -z "$AGENT_ID_VAL" || -z "$TOKEN_VAL" ]]; then
  echo "Error: AGENT_ID dan AGENT_TOKEN wajib diisi." >&2
  exit 1
fi

if [[ "$(id -u)" -ne 0 ]]; then
  echo "Error: jalankan sebagai root atau dengan sudo." >&2
  exit 1
fi

mkdir -p \
  "${INSTALL_ROOT}/bin" \
  "${DATA_DIR}/state" \
  "${DATA_DIR}/targets" \
  "${DATA_DIR}/spool" \
  "${DATA_DIR}/logs" \
  "${DATA_DIR}/update"

# Salin skrip bin/ kecuali pushall.sh (khusus repo).
# Ditulis ke file sementara lalu mv (ganti inode) supaya aman bila install.sh
# dipanggil dari self-update.sh yang sedang berjalan.
for script in "${ROOT_DIR}/bin/"*.sh; do
  [[ -e "$script" ]] || continue
  base="$(basename "$script")"
  [[ "$base" == "pushall.sh" ]] && continue
  tmp_dst="${INSTALL_ROOT}/bin/.${base}.tmp.$$"
  cp -f "$script" "$tmp_dst"
  chmod +x "$tmp_dst"
  mv -f "$tmp_dst" "${INSTALL_ROOT}/bin/${base}"
done
chmod +x "${INSTALL_ROOT}/bin/"*.sh

# Siapkan konfigurasi & kredensial langsung di /opt/server-agent/data/
cp -f "$ENV_EXAMPLE" "$ENV_FILE"
set_env_var "AGENT_ID" "$AGENT_ID_VAL" "$ENV_FILE"
set_env_var "AGENT_TOKEN" "$TOKEN_VAL" "$ENV_FILE"
set_env_var "AGENT_ENV" "PROD" "$ENV_FILE"

printf '%s\n' "$AGENT_ID_VAL" > "${DATA_DIR}/agentid"
printf '%s\n' "$TOKEN_VAL" > "${DATA_DIR}/token"

[[ -f "${ROOT_DIR}/version" ]] && cp -f "${ROOT_DIR}/version" "${DATA_DIR}/version"

# Simpan lokasi repo (dipakai self-update.sh untuk git pull) ke production.
set_env_var "REPO_DIR" "$ROOT_DIR" "$ENV_FILE"
printf 'REPO_DIR="%s"\n' "$ROOT_DIR" > "${DATA_DIR}/repodir"

chmod 750 \
  "${DATA_DIR}" \
  "${DATA_DIR}/state" \
  "${DATA_DIR}/targets" \
  "${DATA_DIR}/spool" \
  "${DATA_DIR}/logs" \
  "${DATA_DIR}/update"
chmod 600 "$ENV_FILE" "${DATA_DIR}/agentid" "${DATA_DIR}/token"
chmod 644 "${DATA_DIR}/repodir"
[[ -f "${DATA_DIR}/version" ]] && chmod 644 "${DATA_DIR}/version"

# Unduh daftar target melalui skrip sync (bukan menyalin dari repo)
SYNC_SCRIPT="${INSTALL_ROOT}/bin/sync-targets.sh"
if [[ -x "$SYNC_SCRIPT" ]]; then
  if ! "$SYNC_SCRIPT"; then
    echo "Peringatan: gagal mengunduh target list via ${SYNC_SCRIPT}; melanjutkan instalasi." >&2
  fi
else
  echo "Peringatan: ${SYNC_SCRIPT} belum tersedia, lewati unduh target list; melanjutkan instalasi." >&2
fi

for unit in "${ROOT_DIR}/systemd/"*; do
  [[ -e "$unit" ]] || continue
  cp -f "$unit" "${SYSTEMD_DIR}/$(basename "$unit")"
done

systemctl daemon-reload
systemctl enable --now server-agent-sync.timer
systemctl enable --now server-agent-spool.timer
systemctl enable --now server-agent-update.timer
systemctl enable --now server-agent.service

echo "Install/update selesai di ${INSTALL_ROOT}."
echo "REPO_DIR   : ${ROOT_DIR} (disimpan di ${ENV_FILE} & ${DATA_DIR}/repodir)"