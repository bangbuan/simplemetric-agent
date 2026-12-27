#!/usr/bin/env bash
set -u
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
DATA_DIR="${BASE_DIR}/data"
ENV_FILE="${DATA_DIR}/agent.env"
TARGETS_FILE="${DATA_DIR}/target.list"
OUT_FILE=""
FORMAT="text" # text | jsonl

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
    --targets=*) TARGETS_FILE="${1#*=}" ;;
    --out=*) OUT_FILE="${1#*=}" ;;
    --jsonl) FORMAT="jsonl" ;;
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

CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-3}"
TLS_INSECURE="${TLS_INSECURE:-0}"

if [[ ! -r "$TARGETS_FILE" ]]; then
  echo "Error: target file tidak ditemukan: ${TARGETS_FILE}" >&2
  exit 1
fi

probe_one() {
  local line="$1"
  local name method timeout_sec curl_args
  local -a args curl_base_opts
  local tmp_body tmp_meta tmp_err rc http_code time_total size_dl err_msg

  IFS='|' read -r name method timeout_sec curl_args <<< "$line"
  name="$(printf '%s' "${name:-probe}" | xargs)"
  method="$(printf '%s' "${method:-GET}" | xargs)"
  timeout_sec="$(printf '%s' "${timeout_sec:-3}" | xargs)"
  curl_args="${curl_args:-}"
  [[ "$timeout_sec" =~ ^[0-9]+$ ]] || timeout_sec=3

  args=()
  if [[ -n "$curl_args" ]]; then
    eval "args=($curl_args)" 2>/dev/null || {
      if [[ "$FORMAT" == "jsonl" ]]; then
        printf '{"name":"%s","error":"bad_args"}\n' "$name"
      else
        printf 'PROBE %s | err=bad_args\n' "$name"
      fi
      return 0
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

  err_msg=""
  [[ -s "$tmp_err" ]] && err_msg="$(tr '\r\n' ' ' < "$tmp_err" | cut -c1-300)"

  if [[ "$FORMAT" == "jsonl" ]]; then
    printf '{"name":"%s","method":"%s","rc":%s,"code":"%s","time_s":"%s","bytes":%s,"err":"%s"}\n' \
      "$name" "$method" "$rc" "${http_code:-000}" "${time_total:-0}" "${size_dl:-0}" "${err_msg//\"/\\\"}"
  else
    printf 'PROBE %s | method=%s | rc=%s | code=%s | time_s=%s | bytes=%s\n' \
      "$name" "$method" "$rc" "${http_code:-000}" "${time_total:-0}" "${size_dl:-0}"
    [[ -n "$err_msg" ]] && printf 'ERR %s | %s\n' "$name" "$err_msg"
  fi

  rm -f "$tmp_body" "$tmp_meta" "$tmp_err"
}

run_all() {
  local line
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "${line:0:1}" == "#" ]] && continue
    probe_one "$line"
  done < "$TARGETS_FILE"
}

if [[ -n "$OUT_FILE" ]]; then
  mkdir -p "$(dirname "$OUT_FILE")"
  run_all > "$OUT_FILE"
else
  run_all
fi