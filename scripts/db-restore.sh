#!/usr/bin/env bash
# REPLACE the LOCAL dev database with a prod backup. Never run it on the VPS.
#
#   make restore_backup                      # newest ~/bodhveda-backups archive
#   make restore_backup ARCHIVE=path/to.zip  # a specific one
#
# Everything happens in one transaction: if any step fails, the local db is left
# exactly as it was.
#
# Email provider settings are deleted in that same transaction, so a local
# worker can't email real recipients. Re-add them in the local console if you
# need to test email.
set -euo pipefail

# Prod's db container has the same name and port as the local one, so neither
# tells them apart. Prod is Linux and dev is macOS; docker must also be local.
[ "$(uname -s)" = Darwin ] ||
    { echo "refusing: restore only runs on a dev Mac, never on the VPS" >&2; exit 1; }
docker_host="${DOCKER_HOST:-$(docker context inspect -f '{{.Endpoints.docker.Host}}')}"
case "$docker_host" in
    unix://*) ;;
    *) echo "refusing: docker points at a remote host ($docker_host)" >&2; exit 1 ;;
esac

container="${DB_CONTAINER:-bodhveda_db}"
dir="${BACKUP_DIR:-$HOME/bodhveda-backups}"

archive="${1:-}"
if [ -z "$archive" ] && [ -d "$dir" ]; then
    archive="$(find "$dir" -maxdepth 1 -type f -name 'bodhveda_db_*.zip' | sort | tail -n 1)"
fi
[ -n "$archive" ] || { echo "no backups in $dir: run 'make pull_latest' first" >&2; exit 1; }
[ -f "$archive" ] || { echo "no such archive: $archive" >&2; exit 1; }

[ "$(docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null)" = true ] ||
    { echo "$container isn't running: start it with 'make up' or 'make dev'" >&2; exit 1; }

umask 077
dump="$(mktemp)"
sql="$(mktemp)"
trap 'rm -f -- "$dump" "$sql"' EXIT
unzip -p "$archive" 'bodhveda_db_*.dump' > "$dump"

# Written to a file first, not piped into psql: if pg_restore died midway, psql
# would see a normal end of input and commit half a database.
{
    echo "SET lock_timeout = '15s';"
    echo "DROP SCHEMA public CASCADE;"
    echo "CREATE SCHEMA public;"
    docker exec -i "$container" pg_restore --no-owner --no-acl -f - < "$dump"
    echo "DELETE FROM public.project_email_settings;"
} > "$sql"

echo "Replacing the local db in $container with $(basename "$archive")..."
docker exec -i "$container" sh -c \
    'psql -X -q -o /dev/null -v ON_ERROR_STOP=1 --single-transaction -U "$POSTGRES_USER" -d "$POSTGRES_DB"' \
    < "$sql"

echo "✓ local db restored (email provider settings removed)"
echo "  Sign in to the console again. If your branch has migrations prod doesn't, re-run them."
