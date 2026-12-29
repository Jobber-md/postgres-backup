#!/bin/bash
# The start of both containers of this image: writes pgBackRest's settings, then runs `backup.sh`
# as the database's user, or the database as its own image does, with its journal going to the
# backups.
set -euo pipefail

backup-settings.sh

if [ "${1:-}" = backup.sh ]; then
  chown postgres:postgres /backups /metrics
  exec gosu postgres "$@"
fi

if [ "${1:-}" = postgres ]; then
  # A piece at least every five minutes: that is the most that is lost with the server.
  set -- "$@" -c archive_mode=on -c archive_timeout=300 \
    -c "archive_command=pgbackrest --stanza=${BACKUP_STANZA:-main} archive-push %p"
fi

exec docker-entrypoint.sh "$@"
