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
FORCE_PROBES=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env=*) ENV_FILE="${1#*=}" ;;
    --targets=*) TARGETS_FILE="${1#*=}" ;;
    --out=*) OUT_FILE="${1#*=}" ;;
    --spool) MODE="spool" ;;
    --upload) MODE="upload" ;;
    --force-probes) FORCE_PROBES=1 ;;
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

DATA_DIR="${DATA_DIR:-${BASE_DIR}/data}"
SPOOL_DIR="${SPOOL_DIR:-${DATA_DIR}/spool}"
STATE_DIR="${STATE_DIR:-${DATA_DIR}/state}"
SPOOL_MAX_FILES="${SPOOL_MAX_FILES:-500}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-5}"
CURL_CONNECT_TIMEOUT="${CURL_CONNECT_TIMEOUT:-3}"
TLS_INSECURE="${TLS_INSECURE:-0}"
PROBE_UPLOAD_HTTP_BODY="${PROBE_UPLOAD_HTTP_BODY:-0}"
PAYLOAD_INCLUDE_PROC="${PAYLOAD_INCLUDE_PROC:-0}"

# Probe dijalankan tiap PROBE_INTERVAL detik (default 180 = 3 menit).
# 0 = jalankan di setiap tick (perilaku lama).
PROBE_INTERVAL="${PROBE_INTERVAL:-180}"
[[ "$PROBE_INTERVAL" =~ ^[0-9]+$ ]] || PROBE_INTERVAL=180

AGENT_ID="${AGENT_ID:-}"
AGENT_TOKEN="${AGENT_TOKEN:-}"
[[ -n "$AGENT_ID" || ! -r "${DATA_DIR}/agentid" ]] || AGENT_ID="$(tr -d '[:space:]' < "${DATA_DIR}/agentid")"
[[ -n "$AGENT_TOKEN" || ! -r "${DATA_DIR}/token" ]] || AGENT_TOKEN="$(tr -d '[:space:]' < "${DATA_DIR}/token")"

MASTER_BASE_URL="${MASTER_BASE_URL:-}"
UPLOAD_URL="${UPLOAD_URL:-${MASTER_BASE_URL:+${MASTER_BASE_URL}/upload.php}}"
INTERVAL="${INTERVAL:-3}"

HOSTNAME_VAL="$(hostname -f 2>/dev/null || hostname 2>/dev/null || echo unknown)"

read_version() {
  local file="$1"
  local raw=""
  [[ -r "$file" ]] || { printf 'dev'; return 0; }
  raw="$(tr -d '\r\n' < "$file" 2>/dev/null || true)"
  raw="${raw#VERSION=}"
  raw="${raw#\"}"
  raw="${raw%\"}"
  raw="${raw#\'}"
  raw="${raw%\'}"
  [[ -n "$raw" ]] || raw="dev"
  printf '%s' "$raw"
}

AGENT_VERSION="$(read_version "$VERSION_FILE")"

TS_EPOCH="$(date +%s)"
TS_ISO="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
BOUNDARY="===CT_RAW_V1_${TS_EPOCH}_$$==="
METRICS_STATE="${STATE_DIR}/metrics.state"
PROBE_STATE="${STATE_DIR}/probe.last"

# Menghitung metrik dari /proc dan mencetak format key=value yang dibaca master.
# State pembanding (delta CPU/disk/net) disimpan di data/state/metrics.state.
collect_metrics() {
  local now="$1"
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  local tmp_state="${METRICS_STATE}.tmp.$$"

  local -a proc_files=()
  local f
  for f in /proc/stat /proc/uptime /proc/loadavg /proc/meminfo /proc/diskstats /proc/net/dev; do
    [[ -r "$f" ]] && proc_files+=("$f")
  done
  [[ ${#proc_files[@]} -gt 0 ]] || proc_files=(/dev/null)

  awk -v now="$now" -v state_in="$METRICS_STATE" -v state_out="$tmp_state" '
    function is_phys_disk(name) {
      if (name ~ /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+)$/) return 1
      if (name ~ /^nvme[0-9]+n[0-9]+$/) return 1
      return 0
    }
    function fmt(v) {
      if (v == "") return ""
      return sprintf("%.2f", v)
    }
    BEGIN {
      prev_epoch = 0; prev_cpu_total = 0; prev_cpu_idle = 0
      prev_rd_sec = 0; prev_wr_sec = 0; prev_rx = 0; prev_tx = 0
      have_prev = 0
      uptime_sec = ""; load_1m = ""; load_5m = ""; load_15m = ""
      mem_total = 0; mem_avail = ""; mem_free = 0; mem_buffers = 0; mem_cached = 0
      swap_total = 0; swap_free = 0
      cpu_total = ""; cpu_idle = 0
      rd_sec = 0; wr_sec = 0; rx = 0; tx = 0

      if ((getline line < state_in) > 0) {
        do {
          if (line ~ /^[A-Za-z0-9_.]+=[0-9]+$/) {
            split(line, kv, "=")
            st[kv[1]] = kv[2]
          }
        } while ((getline line < state_in) > 0)
        close(state_in)
        if (("epoch" in st) && ("cpu_total" in st) && (st["epoch"] + 0) > 0) {
          have_prev = 1
          prev_epoch = st["epoch"] + 0
          prev_cpu_total = st["cpu_total"] + 0
          prev_cpu_idle = st["cpu_idle"] + 0
          prev_rd_sec = ("disk_rd_sec" in st) ? st["disk_rd_sec"] + 0 : 0
          prev_wr_sec = ("disk_wr_sec" in st) ? st["disk_wr_sec"] + 0 : 0
          prev_rx = ("net_rx" in st) ? st["net_rx"] + 0 : 0
          prev_tx = ("net_tx" in st) ? st["net_tx"] + 0 : 0
        }
      }
    }
    FILENAME == "/proc/stat" && $1 == "cpu" {
      cpu_total = 0
      for (i = 2; i <= 9; i++) cpu_total += $i
      cpu_idle = $5 + $6
      next
    }
    FILENAME == "/proc/uptime" && uptime_sec == "" {
      uptime_sec = $1
      next
    }
    FILENAME == "/proc/loadavg" && load_1m == "" {
      load_1m = $1; load_5m = $2; load_15m = $3
      next
    }
    FILENAME == "/proc/meminfo" {
      if ($1 == "MemTotal:") mem_total = $2
      else if ($1 == "MemAvailable:") mem_avail = $2
      else if ($1 == "MemFree:") mem_free = $2
      else if ($1 == "Buffers:") mem_buffers = $2
      else if ($1 == "Cached:") mem_cached = $2
      else if ($1 == "SwapTotal:") swap_total = $2
      else if ($1 == "SwapFree:") swap_free = $2
      next
    }
    FILENAME == "/proc/diskstats" {
      if (is_phys_disk($3)) {
        rd_sec += $6
        wr_sec += $10
        dev_rd[$3] = $6
        dev_wr[$3] = $10
        if (!($3 in dev_seen)) {
          dev_seen[$3] = 1
          dev_n++
          dev_names[dev_n] = $3
        }
      }
      next
    }
    FILENAME == "/proc/net/dev" && $1 ~ /:$/ && NF >= 10 {
      iface = substr($1, 1, length($1) - 1)
      if (iface != "lo") {
        rx += $2
        tx += $10
      }
      next
    }
    END {
      cpu_pct = ""
      if (have_prev && cpu_total != "" && (cpu_total - prev_cpu_total) > 0) {
        dt_cpu = cpu_total - prev_cpu_total
        di = cpu_idle - prev_cpu_idle
        if (di < 0) di = 0
        if (di <= dt_cpu) cpu_pct = (dt_cpu - di) * 100.0 / dt_cpu
      }

      mem_used_pct = ""
      if (mem_total > 0) {
        avail = (mem_avail != "") ? mem_avail : (mem_free + mem_buffers + mem_cached)
        used = mem_total - avail
        if (used < 0) used = 0
        mem_used_pct = used * 100.0 / mem_total
      }

      swap_used_pct = ""
      if (swap_total > 0) {
        sw_used = swap_total - swap_free
        if (sw_used < 0) sw_used = 0
        swap_used_pct = sw_used * 100.0 / swap_total
      } else {
        swap_used_pct = 0
      }

      disk_read_bps = ""; disk_write_bps = ""; net_rx_bps = ""; net_tx_bps = ""
      if (have_prev && now > prev_epoch) {
        dt_sec = now - prev_epoch
        d = rd_sec - prev_rd_sec; if (d < 0) d = 0
        disk_read_bps = d * 512.0 / dt_sec
        d = wr_sec - prev_wr_sec; if (d < 0) d = 0
        disk_write_bps = d * 512.0 / dt_sec
        d = rx - prev_rx; if (d < 0) d = 0
        net_rx_bps = d * 1.0 / dt_sec
        d = tx - prev_tx; if (d < 0) d = 0
        net_tx_bps = d * 1.0 / dt_sec
      }

      # I/O per device fisik (sd*/vd*/xvd*/hd*/nvme*) dalam byte/detik.
      if (dev_n > 0) {
        # Urutkan nama device agar urutan baris deterministik (insertion sort).
        for (i = 2; i <= dev_n; i++) {
          key = dev_names[i]
          j = i - 1
          while (j >= 1 && dev_names[j] > key) {
            dev_names[j + 1] = dev_names[j]
            j--
          }
          dev_names[j + 1] = key
        }

        for (i = 1; i <= dev_n; i++) {
          dev = dev_names[i]
          rb = ""
          wb = ""
          krd = "disk." dev ".rd"
          kwr = "disk." dev ".wr"
          if (have_prev && now > prev_epoch && (krd in st)) {
            dt_dev = now - prev_epoch
            d = dev_rd[dev] - (st[krd] + 0)
            if (d < 0) d = 0
            rb = d * 512.0 / dt_dev
            d = dev_wr[dev] - (st[kwr] + 0)
            if (d < 0) d = 0
            wb = d * 512.0 / dt_dev
          }
          printf "diskio|%s|%s|%s\n", dev, fmt(rb), fmt(wb)
        }
      }

      printf "ts_epoch=%d\n", now
      printf "uptime_sec=%s\n", fmt(uptime_sec)
      printf "load_1m=%s\n", fmt(load_1m)
      printf "load_5m=%s\n", fmt(load_5m)
      printf "load_15m=%s\n", fmt(load_15m)
      printf "cpu_pct=%s\n", fmt(cpu_pct)
      printf "mem_used_pct=%s\n", fmt(mem_used_pct)
      printf "swap_used_pct=%s\n", fmt(swap_used_pct)
      printf "disk_read_bps=%s\n", fmt(disk_read_bps)
      printf "disk_write_bps=%s\n", fmt(disk_write_bps)
      printf "net_rx_bps=%s\n", fmt(net_rx_bps)
      printf "net_tx_bps=%s\n", fmt(net_tx_bps)

      printf "epoch=%d\ncpu_total=%.0f\ncpu_idle=%.0f\ndisk_rd_sec=%.0f\ndisk_wr_sec=%.0f\nnet_rx=%.0f\nnet_tx=%.0f\n", \
        now, ((cpu_total == "") ? 0 : cpu_total + 0), cpu_idle + 0, rd_sec + 0, wr_sec + 0, rx + 0, tx + 0 > state_out

      for (i = 1; i <= dev_n; i++) {
        dev = dev_names[i]
        printf "disk.%s.rd=%.0f\ndisk.%s.wr=%.0f\n", dev, dev_rd[dev] + 0, dev, dev_wr[dev] + 0 > state_out
      }

      close(state_out)
    }
  ' "${proc_files[@]}"

  if [[ -f "$tmp_state" ]]; then
    mv -f "$tmp_state" "$METRICS_STATE" 2>/dev/null || rm -f "$tmp_state"
  fi
}

# Baris probe sesuai kontrak master: probe|name|method|rc|http_code|time_s|bytes_dl|err_msg
emit_probe() {
  local name="$1" method="$2" rc="$3" code="$4" time_s="$5" bytes="$6" err_msg="$7"

  name="$(printf '%s' "$name" | tr -d '|\r\n' | cut -c1-100)"
  method="$(printf '%s' "$method" | tr -d '|\r\n' | tr '[:lower:]' '[:upper:]' | cut -c1-10)"
  err_msg="$(printf '%s' "$err_msg" | tr -d '\r\n' | tr '|' '/' | cut -c1-300)"
  [[ -n "$name" ]] || name="probe"
  [[ -n "$method" ]] || method="GET"

  printf 'probe|%s|%s|%s|%s|%s|%s|%s\n' \
    "$name" "$method" "${rc:-0}" "${code:-0}" "${time_s:-0}" "${bytes:-0}" "$err_msg"
}

# Menentukan apakah probe perlu dijalankan pada tick ini.
# Probe dijalankan tiap PROBE_INTERVAL detik (default 180 = 3 menit);
# state terakhir disimpan di data/state/probe.last.
probe_due() {
  if [[ "$FORCE_PROBES" == "1" || "$PROBE_INTERVAL" == "0" ]]; then
    return 0
  fi

  local last=""
  if [[ -r "$PROBE_STATE" ]]; then
    last="$(tr -d '[:space:]' < "$PROBE_STATE" 2>/dev/null || true)"
  fi

  # Belum pernah probe (state belum ada / tidak valid) → jalankan sekarang.
  [[ "$last" =~ ^[0-9]+$ ]] || return 0
  # Jam mundur (reboot/NTP) → anggap jatuh tempo.
  if (( last > TS_EPOCH )); then
    return 0
  fi

  (( TS_EPOCH - last >= PROBE_INTERVAL ))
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
        emit_probe "$name" "$method" 127 0 0 0 "bad_args"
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

    err_msg=""
    [[ -s "$tmp_err" ]] && err_msg="$(tr '\r\n' '  ' < "$tmp_err" | cut -c1-300)"

    emit_probe "$name" "$method" "$rc" "${http_code:-0}" "${time_total:-0}" "${size_dl:-0}" "$err_msg"

    if [[ "$PROBE_UPLOAD_HTTP_BODY" == "1" && -s "$tmp_body" ]]; then
      printf '# body %s ' "$name"
      head -c 2048 "$tmp_body" | base64 -w0 2>/dev/null || head -c 2048 "$tmp_body" | base64
      printf '\n'
    fi

    rm -f "$tmp_body" "$tmp_meta" "$tmp_err"
  done < "$file"
}

build_payload() {
  {
    printf '%s\n' "$BOUNDARY"
    printf '# format: raw-telemetry/1\n'
    printf '# hostname: %s\n' "$HOSTNAME_VAL"
    printf '# collected_at: %s\n' "$TS_ISO"
    printf '# interval_sec: %s\n' "$INTERVAL"

    collect_metrics "$TS_EPOCH"
    printf 'agent_version=%s\n' "$AGENT_VERSION"

    if [[ -r "$TARGETS_FILE" ]] && probe_due; then
      run_probes "$TARGETS_FILE"
      mkdir -p "$STATE_DIR" 2>/dev/null || true
      printf '%s\n' "$TS_EPOCH" > "$PROBE_STATE" 2>/dev/null || true
    fi

    if [[ "$PAYLOAD_INCLUDE_PROC" == "1" ]]; then
      local section src
      for section in uptime loadavg stat meminfo diskstats net_dev; do
        src="/proc/${section//_//}"
        printf '# --SECTION %s--\n' "$section"
        if [[ -r "$src" ]]; then
          cat "$src"
        else
          printf 'UNREADABLE\n'
        fi
      done
    fi

    printf '%s END\n' "$BOUNDARY"
  }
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

mkdir -p "$STATE_DIR" 2>/dev/null || true

TMP_PAYLOAD="$(mktemp)"
trap 'rm -f "$TMP_PAYLOAD"' EXIT

build_payload > "$TMP_PAYLOAD"

if [[ -n "$OUT_FILE" ]]; then
  mkdir -p "$(dirname "$OUT_FILE")" 2>/dev/null || true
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
