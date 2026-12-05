#!/bin/sh
# Reports macOS frontend changes that the Windows (Weasel) port has not caught up with.
#
# Reads the first table of WINDOWS_PARITY.md. For each row it runs
#   git log <ported-through commit>..HEAD -- <macOS source files>
# and lists any commits found. Exits 1 if anything is pending, 2 on a malformed manifest.
set -eu

cd "$(dirname "$0")/.."
manifest=WINDOWS_PARITY.md
[ -f "$manifest" ] || { echo "missing $manifest" >&2; exit 2; }

pending=0
rows=0
tab=$(printf '\t')

# Table rows whose third cell is a backticked commit hash: feature<TAB>files<TAB>commit
awk -F'|' '
  NF >= 6 && $4 ~ /`[0-9a-f]+`/ {
    feature = $2; files = $3; commit = $4
    gsub(/^[ \t]+|[ \t]+$/, "", feature)
    gsub(/`/, "", files); gsub(/^[ \t]+|[ \t]+$/, "", files)
    gsub(/[` \t]/, "", commit)
    print feature "\t" files "\t" commit
  }' "$manifest" > "${TMPDIR:-/tmp}/parity-rows.$$"
trap 'rm -f "${TMPDIR:-/tmp}/parity-rows.$$"' EXIT

while IFS="$tab" read -r feature files commit; do
  rows=$((rows + 1))
  if ! git cat-file -e "$commit^{commit}" 2>/dev/null; then
    echo "[ERROR] $feature: unknown commit $commit" >&2
    exit 2
  fi
  for f in $files; do
    [ -e "$f" ] || { echo "[ERROR] $feature: no such file $f" >&2; exit 2; }
  done
  # shellcheck disable=SC2086
  log=$(git log --oneline "$commit..HEAD" -- $files)
  # shellcheck disable=SC2086
  dirty=$(git status --porcelain -- $files)
  if [ -n "$log" ] || [ -n "$dirty" ]; then
    pending=$((pending + 1))
    echo "[待移植] $feature (已移植至 $commit)"
    [ -n "$log" ] && echo "$log" | sed 's/^/    /'
    [ -n "$dirty" ] && echo "$dirty" | sed 's/^/    未提交: /'
  else
    echo "[OK]     $feature ($commit)"
  fi
done < "${TMPDIR:-/tmp}/parity-rows.$$"

[ "$rows" -gt 0 ] || { echo "no parity rows found in $manifest" >&2; exit 2; }

if [ "$pending" -gt 0 ]; then
  echo "$pending 项待移植到 Weasel，流程见 $manifest。"
  exit 1
fi
echo "Windows 对齐：$rows 项全部最新。"
