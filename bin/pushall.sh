#!/usr/bin/env bash
set -euo pipefail

# Tool manual developer: add semua perubahan, commit, lalu push.
# Pemakaian: bin/pushall.sh "pesan commit"
# Tidak pernah dijalankan cron (self-update hanya melakukan git pull --ff-only).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

commit_message="${1:-}"
if [[ -z "${commit_message// }" ]]; then
  read -r -p "Masukkan pesan commit: " commit_message || true
fi
if [[ -z "${commit_message// }" ]]; then
  echo "Error: pesan commit tidak boleh kosong." >&2
  exit 1
fi

# symbolic-ref aman untuk repo yang belum punya commit (unborn branch) dan
# mengembalikan kosong saat detached HEAD.
branch="$(git symbolic-ref -q --short HEAD || true)"
if [[ -z "$branch" ]]; then
  echo "Error: repository dalam kondisi detached HEAD; push dibatalkan." >&2
  exit 1
fi

git add -A
if git diff --cached --quiet; then
  echo "Tidak ada perubahan untuk di-commit."
  exit 0
fi

git commit -m "$commit_message"

if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  git push
else
  git push -u origin "$branch"
fi
