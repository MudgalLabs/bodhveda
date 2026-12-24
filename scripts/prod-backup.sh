#!/usr/bin/env bash
# Nightly PROD database backup. Runs ON THE VPS from the host crontab.
#
# Writes bodhveda_db_<ts>.zip to ~/bodhveda-backups and keeps the newest 7.
# Fetch them with `make pull_backups`, load one with `make restore_backup`.
#
# pg_dump runs inside the db container, so it always matches the server version
# and needs no credentials here. Python makes the zip: the host has no `zip`.
# Redis is not backed up: it only holds in-flight jobs.
set -euo pipefail

# Archives hold real customer data.
umask 077

container="${DB_CONTAINER:-bodhveda_db}"
dir="${BACKUP_DIR:-$HOME/bodhveda-backups}"
keep="${KEEP_BACKUPS:-7}"
ts="$(date -u +%Y-%m-%d_%H-%M-%S)"
archive="$dir/bodhveda_db_${ts}.zip"
dump="$dir/bodhveda_db_${ts}.dump"

# 0 would prune every archive, including the one just written.
case "$keep" in
    ''|0*|*[!0-9]*) echo "KEEP_BACKUPS must be a positive number" >&2; exit 1 ;;
esac

mkdir -p "$dir"
trap 'rm -f -- "$dump" "$archive.part"' EXIT

echo "Running pg_dump..."
docker exec "$container" sh -c \
    'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --format=custom --no-owner --no-acl' \
    > "$dump"

# Decode the whole dump, not just its table of contents: this fails on a
# truncated or corrupt file.
docker exec -i "$container" pg_restore -f /dev/null < "$dump"

# Written as .part, then renamed: a half-written archive never matches
# bodhveda_db_*.zip, so it can't be pulled or counted as a backup.
python3 - "$dump" "$archive.part" <<'PY'
import os, sys, zipfile
src, out = sys.argv[1:3]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as z:
    z.write(src, os.path.basename(src))
PY
mv "$archive.part" "$archive"
echo "✓ $archive"

# Last, so a failed run never costs an older good archive. Timestamps in the
# names sort chronologically.
find "$dir" -maxdepth 1 -type f -name 'bodhveda_db_*.zip' | sort -r | tail -n "+$((keep + 1))" |
    while IFS= read -r old; do
        rm -f -- "$old"
        echo "pruned $(basename "$old")"
    done

echo "✓ backup complete"
