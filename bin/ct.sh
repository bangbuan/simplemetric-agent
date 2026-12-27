#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"

ENV_FILE="${DATA_DIR}/agent.env"
VERSION_FILE="${DATA_DIR}/version"
TARGETS_FILE="${DATA_DIR}/target.list"
SPOOL_DIR="${DATA_DIR}/spool"

OUT_FILE=""
MODE="raw" # raw | spool | upload

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
    --targets=*) TARGETS_FILE="${1#*=}" ;;
    --out=*) OUT_FILE="${1#*=}" ;;
    --spool) MODE="spool" ;;
    --upload) MODE="upload" ;;
    *)
      echo "Argumen tidak dikenal: $1" >&2
      exit 2
      ;;
  esac
  shift
done

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

DATA_DIR="${DATA_DIR:-${BASE_DIR}/data}"
SPOOL_DIR="${SPOOL_DIR:-${DATA_DIR}/spool}"
SPOOL_MAX_FILES="${SPOOL_MAX_FILES:-500}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-5}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-3}"
TLS_INSECURE="${TLS_INSECURE:-0}"
PROBE_UPLOAD_HTTP_BODY="${PROBE_UPLOAD_HTTP_BODY:-0}"

AGENT_ID="${AGENT_ID:-}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
[[ -n "$AGENT_ID" || ! -r "${DATA_DIR}/agentid" ]] || AGENT_ID="$(tr -d '[:space:]' < "${DATA_DIR}/agentid")"
[[ -n "$AGENT_TOKEN" || ! -r "${DATA_DIR}/token" ]] || AGENT_TOKEN="$(tr -d '[:space:]' < "${DATA_DIR}/token")"

MASTER_BASE_URL="${MASTER_BASE_URL:-}"
UPLOAD_URL="${UPLOAD_URL:-${MASTER_BASE_URL:+${MASTER_BASE_URL}/upload}}"
INTERVAL="${INTERVAL:-3}"

HOSTNAME_VAL="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"
AGENT_VERSION="dev"
if [[ -r "$VERSION_FILE" ]]; then
  AGENT_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE" || echo dev)"
  [[ -n "$AGENT_VERSION" ]] || AGENT_VERSION="dev"
fi

TS_EPOCH="$(date +%s)"
TS_ISO="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
BOUNDARY="===CT_RAW_V1_${TS_EPOCH}_$$==="

build_payload() {
  {
    printf '%s\n' "$BOUNDARY"
    printf 'format: raw-telemetry/1\n'
    printf 'agent_id: %s\n' "$AGENT_ID"
    printf 'hostname: %s\n' "$HOSTNAME_VAL"
    printf 'version: %s\n' "$AGENT_VERSION"
    printf 'collected_epoch: %s\n' "$TS_EPOCH"
    printf 'collected_at: %s\n' "$TS_ISO"
    printf 'interval_sec: %s\n' "$INTERVAL"

    for section in uptime loadavg stat meminfo diskstats net_dev; do
      src="/proc/${section//_//}"
      printf -- '--SECTION %s--\n' "$section"
      if [[ -r "$src" ]]; then
        cat "$src"
      else
        printf 'UNREADABLE\n'
      fi
    done

    printf -- '--SECTION probes--\n'
    if [[ -r "$TARGETS_FILE" ]]; then
      run_probes "$TARGETS_FILE"
    fi

    printf '%s END\n' "$BOUNDARY"
  }
}

run_probes() {
  local file="$1"
  local line name method timeout_sec curl_args
  local -a args curl_base_opts
  local tmp_body tmp_meta tmp_err rc http_code time_total size_dl err_msg

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "${line:0:1}" == "#" ]] && continue

    IFS='|' read -r name method timeout_sec curl_args <<< "$line"
    name="$(printf '%s' "${name:-probe}" | xargs)"
    method="$(printf '%s' "${method:-GET}" | xargs)"
    timeout_sec="$(printf '%s' "${timeout_sec:-3}" | xargs)"
    curl_args="${curl_args:-}"

    [[ "$timeout_sec" =~ ^[0-9]+$ ]] || timeout_sec=3

    args=()
    if [[ -n "$curl_args" ]]; then
      eval "args=($curl_args)" 2>/dev/null || {
        printf 'PROBE %s | err=bad_args\n' "$name"
        continue
      }
    fi

    curl_base_opts=(
      -sS
      --max-time "$timeout_sec"
      --connect-timeout "$CURL_CONNECT_TIMEOUT"
      -X "$method"
    )
    [[ "$TLS_INSECURE" == "1" ]] && curl_base_opts+=(-k)

    tmp_body="$(mktemp)"
    tmp_meta="$(mktemp)"
    tmp_err="$(mktemp)"

    rc=0
    curl "${curl_base_opts[@]}" \
      "${args[@]}" \
      -o "$tmp_body" \
      -w '%{http_code} %{time_total} %{size_download}\n' \
      > "$tmp_meta" 2> "$tmp_err" || rc=$?

    read -r http_code time_total size_dl < "$tmp_meta" 2>/dev/null || {
      http_code="000"
      time_total="0"
      size_dl="0"
    }

    printf 'PROBE %s | method=%s | rc=%s | code=%s | time_s=%s | bytes=%s\n' \
      "$name" "$method" "$rc" "${http_code:-000}" "${time_total:-0}" "${size_dl:-0}"

    if [[ -s "$tmp_err" ]]; then
      err_msg="$(tr '\r\n' ' ' < "$tmp_err" | cut -c1-300)"
      printf 'ERR %s | %s\n' "$name" "$err_msg"
    fi

    if [[ "$PROBE_UPLOAD_HTTP_BODY" == "1" && -s "$tmp_body" ]]; then
      head -c 2048 "$tmp_body" | base64 -w0 2>/dev/null || head -c 2048 "$tmp_body" | base64
      printf '\n'
    fi

    rm -f "$tmp_body" "$tmp_meta" "$tmp_err"
  done < "$file"
}

spool_payload() {
  local payload_file="$1"
  mkdir -p "$SPOOL_DIR"

  local count
  count="$(find "$SPOOL_DIR" -maxdepth 1 -type f -name '*.raw' 2>/dev/null | wc -l)"
  if [[ "$count" -ge "$SPOOL_MAX_FILES" ]]; then
    local excess=$((count - SPOOL_MAX_FILES + 1))
    find "$SPOOL_DIR" -maxdepth 1 -type f -name '*.raw' 2>/dev/null \
      | sort \
      | head -n "$excess" \
      | xargs -r rm -f
  fi

  local tmp_spool="${SPOOL_DIR}/.ct_${TS_EPOCH}_$$.tmp"
  local final_spool="${SPOOL_DIR}/${TS_EPOCH}_$$_${AGENT_ID:-host}.raw"
  cp -f "$payload_file" "$tmp_spool"
  mv -f "$tmp_spool" "$final_spool"
}

upload_payload() {
  local payload_file="$1"
  [[ -n "$UPLOAD_URL" ]] || return 1

  local -a curl_opts=(-sS --fail-with-body --max-time "$HTTP_TIMEOUT" --connect-timeout "$CURL_CONNECT_TIMEOUT")
  [[ "$TLS_INSECURE" == "1" ]] && curl_opts+=(-k)

  curl "${curl_opts[@]}" \
    -X POST \
    -H "Content-Type: text/plain; charset=utf-8" \
    -H "X-Agent-Id: ${AGENT_ID}" \
    -H "X-Agent-Version: ${AGENT_VERSION}" \
    -H "X-Collected-Epoch: ${TS_EPOCH}" \
    -H "X-Raw-Boundary: ${BOUNDARY}" \
    ${AGENT_TOKEN:+-H "Authorization: Bearer ${AGENT_TOKEN}"} \
    --data-binary @"$payload_file" \
    "$UPLOAD_URL" >/dev/null
}

TMP_PAYLOAD="$(mktemp)"
trap 'rm -f "$TMP_PAYLOAD"' EXIT

build_payload > "$TMP_PAYLOAD"

if [[ -n "$OUT_FILE" ]]; then
  cp -f "$TMP_PAYLOAD" "$OUT_FILE"
fi

case "$MODE" in
  raw)
    cat "$TMP_PAYLOAD"
    ;;
  spool)
    spool_payload "$TMP_PAYLOAD"
    ;;
  upload)
    if ! upload_payload "$TMP_PAYLOAD"; then
      spool_payload "$TMP_PAYLOAD"
      exit 1
    fi
    ;;
esac