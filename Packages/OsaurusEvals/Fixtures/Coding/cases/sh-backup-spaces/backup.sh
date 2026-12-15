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

mkdir -p $target
count=0
for file in $(ls $src); do
  if [ -f $src/$file ]; then
    cp -p $src/$file $target/
    count=$((count + 1))
  fi
done
echo "backed up $count file(s) to $target"
