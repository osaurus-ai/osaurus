#!/usr/bin/env bash
# Copies every file in SOURCE (not its subfolders) into DEST/STAMP/, names unchanged.
# usage: backup.sh SOURCE DEST [STAMP]   (STAMP defaults to today, YYYY-MM-DD)
set -euo pipefail

if [ "$#" -lt 2 ]; then
  echo "usage: backup.sh SOURCE DEST [STAMP]" >&2
  exit 2
fi

src=$1
dest=$2
stamp=${3:-$(date +%Y-%m-%d)}
target="$dest/$stamp"

mkdir -p "$target"
count=0
while IFS= read -r -d '' file; do
  cp -p "$file" "$target/"
  count=$((count + 1))
done < <(find "$src" -mindepth 1 -maxdepth 1 -type f -print0)
echo "backed up $count file(s) to $target"
