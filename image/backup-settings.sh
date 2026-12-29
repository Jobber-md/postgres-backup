#!/bin/bash
# pgBackRest's settings from the container's. The first store is on the server, for a quick
# restore; the second is outside of it, sealed, for the day there is no server.
set -euo pipefail

# Whole backups are weekly, and one is kept until the next is this old: any moment of these days
# can be asked for, and the oldest data is a week older than that.
keep=${BACKUP_KEEP_DAYS:-14}

{
  cat <<EOF
[global]
repo1-path=/backups/postgres
repo1-retention-full-type=time
repo1-retention-full=$keep
repo1-bundle=y
EOF

  if [ -n "${BACKUP_S3_ENDPOINT:-}" ]; then
    cat <<EOF
repo2-type=s3
repo2-s3-endpoint=${BACKUP_S3_ENDPOINT#https://}
repo2-s3-region=${BACKUP_S3_REGION:-us-east-1}
repo2-s3-bucket=${BACKUP_S3_BUCKET:?}
repo2-s3-key=${BACKUP_S3_ACCESS_KEY:?}
repo2-s3-key-secret=${BACKUP_S3_SECRET_KEY:?}
repo2-s3-uri-style=path
repo2-path=/postgres
repo2-cipher-type=aes-256-cbc
repo2-cipher-pass=${BACKUP_PASSWORD:?}
repo2-retention-full-type=time
repo2-retention-full=$keep
repo2-bundle=y
EOF
  fi

  cat <<EOF
compress-type=zst
process-max=2
start-fast=y
# The journal leaves by itself, and the database doesn't wait for a slow store. One that doesn't
# answer at all must not fill the disk: past this much the journal is dropped, and the next backup
# starts anew. The alert must come long before.
archive-async=y
archive-push-queue-max=5GiB
spool-path=/var/spool/pgbackrest
log-level-console=warn
log-level-file=off

# Asked for ahead, a piece that comes with a warning may be taken for a missing one: its mark is
# written before the piece itself (pgBackRest 2.60, archive/get/get.c). On a new server each comes
# with one, as the first store is empty, and the database would stop there or start without the rest.
[global:archive-get]
archive-async=n

[${BACKUP_STANZA:-main}]
pg1-path=$PGDATA
pg1-socket-path=/var/run/postgresql
pg1-user=${POSTGRES_USER:-postgres}
EOF
} > /etc/pgbackrest/pgbackrest.conf

chown postgres:postgres /etc/pgbackrest/pgbackrest.conf
chmod 600 /etc/pgbackrest/pgbackrest.conf
