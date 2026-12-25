#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
  echo "Error: bukan direktori repository Git." >&2
  exit 1
}

commit_message="${1:-}"

if [[ -z "${commit_message// }" ]]; then
  read -r -p "Masukkan pesan commit: " commit_message
fi

if [[ -z "${commit_message// }" ]]; then
  echo "Error: pesan commit tidak boleh kosong." >&2
  exit 1
fi

git add -A

if git diff --cached --quiet; then
  echo "Tidak ada perubahan yang di-stage untuk di-commit."
  exit 0
fi

git commit -m "$commit_message"

branch="$(git rev-parse --abbrev-ref HEAD)"
if [[ "$branch" == "HEAD" ]]; then
  echo "Error: repository dalam kondisi detached HEAD; push dibatalkan." >&2
  exit 1
fi

if git rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
  git push
else
  git push -u origin "$branch"
fi