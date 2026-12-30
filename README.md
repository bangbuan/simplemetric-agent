# simplemetric-agent

Agen telemetri server dan *network probe* yang ringan untuk host *bare-metal* maupun VM (Ubuntu 26.04, 24.04, dan 22.04), dibangun dengan **Bash** . Seluruh data *writable* dikonsolidasikan ke `data/`.

## Ringkasan Arsitektur & Mode Operasi

- **Mode `DEV` (direktori repo):** Khusus pengembangan dan pengujian lokal. Semua skrip membaca konfigurasi dan data dari `repo/data/*` (`agent.env`, `target.list`, `spool/`, `state/`, `logs/`, `update/`) dan memakai `AGENT_ENV=DEV`. File `pushall.sh` hanya ada di repo dan dikecualikan saat instalasi.
- **Mode `PROD` (`/opt/server-agent`):** Instalasi aktif di server target dengan `AGENT_ENV=PROD`. Seluruh file *runtime* berada di `/opt/server-agent/data/*`, executable di `/opt/server-agent/bin/*`, dan dijalankan oleh `systemd`.
- **Master side (repositori terpisah):** Menyimpan daftar target per host, memvalidasi kredensial agen (`AGENT_ID` / `AGENT_TOKEN`), menerima payload telemetri/spool, dan menyediakan paket pembaruan.

## Struktur Direktori

```text
simplemetric-agent/
├── README.md
├── .gitignore
├── agent.env.example
├── version
├── bin/
│   ├── install.sh
│   ├── uninstall.sh
│   ├── svc.sh
│   ├── agentd.sh
│   ├── ct.sh
│   ├── probe-targets.sh
│   ├── sync-targets.sh
│   ├── spool-sender.sh
│   └── self-update.sh
├── data/
│   ├── state/
│   ├── targets/
│   ├── spool/
│   ├── logs/
│   └── update/
└── systemd/
    ├── server-agent.service
    ├── server-agent-sync.service
    ├── server-agent-sync.timer
    ├── server-agent-spool.service
    ├── server-agent-spool.timer
    ├── server-agent-update.service
    └── server-agent-update.timer
```

## Fungsi & Alur Tiap File

- **`agent.env.example`:** Template variabel lingkungan (`AGENT_ENV=DEV`, interval *polling* `INTERVAL`, interval probe `PROBE_INTERVAL`, *timeout*, URL *master/upload/sync*, opsi `PROBE_UPLOAD_HTTP_BODY=0/1`, `PAYLOAD_INCLUDE_PROC=0/1`). `SYNC_TARGET_URL` dan `UPLOAD_URL` HARUS menunjuk ke endpoint nyata di master (`published/getprobelist.php` dan `published/upload.php`). Saat instalasi, `install.sh` menambahkan `REPO_DIR` (lokasi repo) ke `agent.env` dan `data/repodir`.
- **`bin/install.sh`:** Memasang agen ke `/opt/server-agent` (`AGENT_ENV=PROD`). Alur kredensial: membaca nilai lama di `/opt/server-agent/data/` bila ada, prompt interaktif jika kosong, dan `exit 1` jika tetap kosong. Menyalin `bin/*.sh` kecuali `pushall.sh` (atomik via file sementara + `mv`, aman saat dipanggil oleh `self-update.sh`), menyimpan `REPO_DIR` (lokasi repo) ke `agent.env` dan `data/repodir`, memasang unit `systemd`, lalu menjalankan `/opt/server-agent/bin/sync-targets.sh` (tidak menyalin `data/target.list` dari repo).
- **`bin/uninstall.sh`:** Khusus pembersihan `PROD`. Menolak jalan bila bukan dari `/opt/server-agent`, menghentikan/menonaktifkan unit `systemd`, menghapus file unit di `/etc/systemd/system/`, dan menghapus `/opt/server-agent` tanpa menyentuh repo.
- **`bin/svc.sh`:** Skrip *maintenance* khusus `PROD` untuk mengelola seluruh unit `systemd` (`start`, `stop`, `restart`, `status`). Saat `stop`, ikut menghentikan unit `oneshot` (`sync.service` & `update.service`) bila sedang berjalan; saat `restart`, menjalankan `daemon-reload` terlebih dahulu.
- **`bin/agentd.sh`:** Loop daemon utama dengan `flock` di `data/state/agentd.lock` dan *graceful stop* (`TERM`/`INT`). Memanggil `ct.sh --env=... --upload` sesuai `INTERVAL`.
- **`bin/ct.sh`:** Menghitung metrik dari `/proc` (`uptime`, `loadavg`, `stat`, `meminfo`, `diskstats`, `net/dev`) menjadi format `key=value` yang dibaca master (`ts_epoch`, `uptime_sec`, `load_1m/5m/15m`, `cpu_pct`, `mem_used_pct`, `swap_used_pct`, `disk_read_bps`, `disk_write_bps`, `net_rx_bps`, `net_tx_bps`, `agent_version`) plus baris `diskio|device|read_bps|write_bps` untuk tiap disk fisik (`sd*`, `vd*`, `xvd*`, `hd*`, `nvme*`; partisi/loop/dm diabaikan) dan baris probe `probe|name|method|rc|http_code|time_s|bytes_dl|err_msg`. Delta CPU/disk/net (termasuk per-device) dihitung terhadap state sebelumnya di `data/state/metrics.state` (sample pertama setelah start berisi nilai kosong/`NULL`). Probe hanya dijalankan tiap `PROBE_INTERVAL` detik (default `180` = 3 menit) dengan penanda terakhir di `data/state/probe.last`; `PROBE_INTERVAL=0` atau `--force-probes` untuk menjalankan probe di setiap tick. Mendukung mode `raw`, `--spool`, `--upload` (dengan *fallback* ke spool bila gagal), `--env=`, `--targets=`, `--out=`, `PROBE_UPLOAD_HTTP_BODY=0/1`, dan `PAYLOAD_INCLUDE_PROC=0/1` (dump `/proc` mentah untuk debugging).
- **`bin/probe-targets.sh`:** Utilitas uji *probe* manual dari `data/target.list` dengan keluaran `text` atau `--jsonl` dan opsi `--out=`.
- **`bin/sync-targets.sh`:** Mengunduh daftar target terbaru dari server *master* (mendukung `ETag`/`If-None-Match` dan `flock`), lalu menulis atomik ke `data/target.list`.
- **`bin/spool-sender.sh`:** Mengirim ulang antrean `*.raw` di `data/spool/` secara berurutan (dengan batas batch dan `flock`), menghapus file yang sukses terkirim. Mengirim header `X-Replay: 1` (dan `X-Spool-Replay: 1`) agar master menandai sample sebagai `is_replay=1`. Dijadwalkan oleh `server-agent-spool.timer` setiap 30 detik.
- **`bin/self-update.sh`:** Khusus `AGENT_ENV=PROD`. Membaca `REPO_DIR` (dari `agent.env`, fallback `data/repodir`), lalu: (1) `git fetch --prune` + `git merge --ff-only @{u}` di repo (hanya menarik; tidak pernah commit/push), (2) membandingkan versi repo (`$REPO_DIR/version`) dengan versi terpasang (`data/version`), (3) bila berbeda menjalankan `$REPO_DIR/bin/install.sh` (installer dari kode terbaru). Tidak memerlukan `UPDATE_URL`.
- **`systemd/*`:** Unit `server-agent.service` (daemon), `server-agent-sync.{service,timer}`, `server-agent-spool.{service,timer}`, dan `server-agent-update.{service,timer}` yang menunjuk langsung ke `/opt/server-agent`.

## System Requirements

- **OS:** Ubuntu 22.04, 24.04, atau 26.04 (dengan `systemd` untuk mode `PROD`).
- **Paket & utilitas:** `bash`, `curl`, `coreutils`, `util-linux` (`flock`), `tar`, `gzip`, `sha256sum`, `awk`, `sed`, `grep`, serta `logger` (opsional untuk syslog).
- **Akses:** `root` atau `sudo` untuk `install.sh`, `uninstall.sh`, `svc.sh`, dan pengelolaan unit `systemd`.
- **Jaringan:** Akses HTTPS/HTTP keluar ke *endpoint* *master* (sinkronisasi target dan *upload* telemetri/spool), serta akses Git remote untuk `self-update`.

## Instalasi & Pengujian

### Pengujian di repo (`DEV`)

```bash
./bin/probe-targets.sh --jsonl
./bin/ct.sh --out=/tmp/sample.raw
```

### Instalasi ke produksi (`PROD`)

```bash
sudo ./bin/install.sh
```

### Maintenance layanan (`PROD`)

```bash
sudo /opt/server-agent/bin/svc.sh status
sudo /opt/server-agent/bin/svc.sh start
sudo /opt/server-agent/bin/svc.sh stop
sudo /opt/server-agent/bin/svc.sh restart
```

## Uninstall (`PROD`)

Hanya dijalankan dari direktori instalasi produksi:

```bash
sudo /opt/server-agent/bin/uninstall.sh
```

Untuk mode non-interaktif:

```bash
sudo /opt/server-agent/bin/uninstall.sh --yes
```