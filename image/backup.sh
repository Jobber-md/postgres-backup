#!/bin/bash
# The backups of a server (README.md): the whole database server with its journal, so that it can
# be put back as it was at any moment, and the files of a bucket.
#
#   backup.sh watch            what the container does: all of the below by its time
#   backup.sh database [full]  a backup of the database now
#   backup.sh files [whole]    the files that are not in the backups yet; `whole` asks of each one
#   backup.sh dump <database>  one database into a file of its own, before its migrations
#   backup.sh check            restores the newest backup aside, reads all of it, throws it away
#   backup.sh list             what there is to restore from
#   backup.sh restore-database <moment | latest>   into the volume of a stopped database
#   backup.sh restore-files    the files back into the bucket; those that are there stay
#
# A success is written for Prometheus, which tells when one is long ago.
set -euo pipefail

STANZA=${BACKUP_STANZA:-main}
SUPERUSER=${POSTGRES_USER:-postgres}
# The day of the last night's backup that went well.
NIGHT=/backups/last-night

log() { echo "backup: $*"; }

is_outside() { [ -n "${BACKUP_S3_ENDPOINT:-}" ]; }
has_files() { [ -n "${S3_BUCKET:-}" ]; }

export RCLONE_CONFIG=/dev/null
# rclone asks for a file it has put by its version, and Cloudflare's R2 knows no such question: each
# file would be an error. A broken upload is seen without it, by the checksum in the answer.
export RCLONE_CONFIG_BUCKET_NO_HEAD=true RCLONE_CONFIG_STORE_NO_HEAD=true

if has_files; then
  export RCLONE_CONFIG_BUCKET_TYPE=s3 RCLONE_CONFIG_BUCKET_PROVIDER=Other
  export RCLONE_CONFIG_BUCKET_ENDPOINT="${S3_ENDPOINT:?}" RCLONE_CONFIG_BUCKET_FORCE_PATH_STYLE=true
  export RCLONE_CONFIG_BUCKET_REGION="${S3_REGION:-us-east-1}"
  export RCLONE_CONFIG_BUCKET_ACCESS_KEY_ID="${S3_ACCESS_KEY:?}"
  export RCLONE_CONFIG_BUCKET_SECRET_ACCESS_KEY="${S3_SECRET_KEY:?}"
fi

# The store outside, and the sealed folder in it.
if is_outside; then
  export RCLONE_CONFIG_STORE_TYPE=s3 RCLONE_CONFIG_STORE_PROVIDER=Other
  export RCLONE_CONFIG_STORE_ENDPOINT="$BACKUP_S3_ENDPOINT" RCLONE_CONFIG_STORE_FORCE_PATH_STYLE=true
  export RCLONE_CONFIG_STORE_REGION="${BACKUP_S3_REGION:-us-east-1}"
  export RCLONE_CONFIG_STORE_ACCESS_KEY_ID="$BACKUP_S3_ACCESS_KEY"
  export RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY="$BACKUP_S3_SECRET_KEY"
  # The key makes no buckets, and need not be let to look whether there is one.
  export RCLONE_CONFIG_STORE_NO_CHECK_BUCKET=true
  export RCLONE_CONFIG_SEALED_TYPE=crypt RCLONE_CONFIG_SEALED_REMOTE="store:$BACKUP_S3_BUCKET/files"
  RCLONE_CONFIG_SEALED_PASSWORD=$(printf %s "$BACKUP_PASSWORD" | rclone obscure -)
  export RCLONE_CONFIG_SEALED_PASSWORD
fi

succeeded() {
  local file="/metrics/backup_$1.prom"

  echo "backup_last_success_seconds{what=\"$1\"} $(date +%s)" > "$file.partial"
  mv "$file.partial" "$file"
}

wait_for_database() {
  until pg_isready --quiet --username "$SUPERUSER"; do
    sleep 1
  done
}

# Each store gets its own: a backup in one is not in the other.
database() {
  local type=${1:-incr}
  local store

  for store in 1 $(is_outside && echo 2); do
    log "the database, $type, store $store"
    pgbackrest --stanza="$STANZA" --repo="$store" --type="$type" backup
  done

  succeeded database
}

# One database, to be put back without the others. Kept on the server alone, as long as the backups:
# what is outside can be put back as it was at any moment.
dump() {
  local name=${1:?a database}
  local file

  file=/backups/dumps/$name-$(date +%Y%m%d-%H%M%S).dump
  mkdir -p /backups/dumps
  pg_dump --username "$SUPERUSER" --dbname "$name" --format custom --file "$file.partial"
  pg_restore --list "$file.partial" > /dev/null
  mv "$file.partial" "$file"
  log "$name is in $file"
}

remove_old_dumps() {
  [ ! -d /backups/dumps ] || find /backups/dumps -type f -mtime "+$((${BACKUP_KEEP_DAYS:-14} - 1))" -delete
}

# Whether the newest piece of the journal didn't leave. The database goes on trying, and until it
# has, what was written since is on the server alone.
look_at_journal() {
  local failing

  # Before the first backup there is nowhere for it to go.
  ! is_first || return 0
  failing=$(psql --username "$SUPERUSER" --dbname postgres -Atc "select (coalesce(last_failed_time > coalesce(last_archived_time, '-infinity'), false))::int from pg_stat_archiver") || return

  echo "backup_journal_failing $failing" > /metrics/backup_journal.prom.partial
  mv /metrics/backup_journal.prom.partial /metrics/backup_journal.prom
}

# What was changed and deleted lies in here for BACKUP_KEEP_DAYS, by the minute it was found so.
GONE=.gone

# rclone's flags for the copy outside. It asks the store of each file when it was changed, and every
# five minutes that is millions of paid questions a month. So most times the list of the files has to
# do: `quick` flags go by the time a file came there. They miss one that was changed while its copy
# was on the way, and once a day all of them are asked of.
outside_flags() {
  local quick=$1

  [ "$WHOLE" = whole ] || echo "$quick"
}

# A folder with all that is in it. rclone's own `purge` asks the bucket whether it keeps versions, and
# a key for the objects alone may not ask that: an error for each folder.
remove() { rclone delete --rmdirs "$1" && rclone rmdir "$1"; }

is_empty() { [ -z "$(rclone lsf --max-depth 1 --exclude "/$GONE/**" "$1" | head -n 1)" ]; }

# A new server's empty bucket, or one that is lost, must not empty the copies.
mirror() {
  local flags=$1
  local from=$2
  local to=$3
  local sep=/
  local day

  # `sealed:` is a folder already.
  [[ $to != *: ]] || sep=

  if is_empty "$from" && ! is_empty "$to"; then
    log "$from is empty and its copy is not: nothing is done, see restore-files" >&2
    return 1
  fi

  # shellcheck disable=SC2086 # the flags, one by one
  rclone sync $flags "$from" "$to" --filter "- /$GONE/**" \
    --backup-dir "$to$sep$GONE/$(date -u +%Y-%m-%dT%H%M%S)" || return

  for day in $(rclone lsf --dirs-only "$to$sep$GONE" 2> /dev/null); do
    if [[ $day < $(date -u -d "-${BACKUP_KEEP_DAYS:-14} days" +%Y-%m-%dT%H%M%S) ]]; then
      remove "$to$sep$GONE/${day%/}" || return
    fi
  done
}

# BACKUP_FILES says what the files are. `kept`: one never changes and is never deleted, so what is
# there is only added to, and one that is lost from the bucket stays here. `mirrored`: they change
# and are deleted, and what is deleted leaves the backups too, in its time.
#
# BACKUP_FILES_ON_SERVER=no: they go from the bucket straight to the store outside, as a second copy
# of many files beside them would fill the disk. The quick pass then goes by the size: by the time
# the files came it would write that time to the copy, and the whole pass would copy each once more.
files() {
  local from=/backups/files
  local quick='--update --use-server-modtime'
  local flags

  WHOLE=${1:-}
  has_files || return 0

  case ${BACKUP_FILES_ON_SERVER:-yes} in
    yes) mkdir -p "$from" ;;
    no)
      is_outside || { echo "backup: the files have no copy: BACKUP_FILES_ON_SERVER is no, and there is no store outside" >&2; return 2; }
      from=bucket:$S3_BUCKET
      quick=--size-only
      ;;
    *) echo "backup: BACKUP_FILES_ON_SERVER is yes or no" >&2; return 2 ;;
  esac

  case ${BACKUP_FILES:-kept} in
    kept)
      [[ $from == bucket:* ]] || rclone copy --immutable "bucket:$S3_BUCKET" "$from" || return

      if is_outside; then
        flags=$(outside_flags --ignore-existing)
        # shellcheck disable=SC2086 # the flags, one by one
        rclone copy --immutable $flags "$from" sealed: || return
      fi
      ;;
    mirrored)
      [[ $from == bucket:* ]] || mirror '' "bucket:$S3_BUCKET" "$from" || return

      if is_outside; then
        mirror "$(outside_flags "$quick")" "$from" sealed: || return
      fi
      ;;
    *) echo "backup: BACKUP_FILES is kept or mirrored" >&2; return 2 ;;
  esac

  succeeded files
}

# From the store outside when there is one: it is what is left without the server. pg_dump reads
# every row of every table.
check() {
  local folder=/backups/check
  local store=1
  local name

  is_outside && store=2
  rm -rf "$folder"
  mkdir -p "$folder/data" "$folder/socket"
  chmod 700 "$folder/data"
  # shellcheck disable=SC2064 # the folder of now
  trap "pg_ctl --pgdata '$folder/data' --mode immediate --silent stop 2> /dev/null; rm -rf '$folder'" EXIT

  log "restoring aside from store $store"
  pgbackrest --stanza="$STANZA" --repo="$store" --pg1-path="$folder/data" --archive-mode=off restore
  pg_ctl --pgdata "$folder/data" --silent --wait --timeout 3600 --log "$folder/log" \
    --options "-c listen_addresses='' -c unix_socket_directories='$folder/socket' -c hot_standby=off" start \
    || { cat "$folder/log"; return 1; }

  # Without hot_standby it lets nobody in before it has gone through its journal, and asks for no
  # settings of the database it is a copy of.
  aside() { psql --host "$folder/socket" --username "$SUPERUSER" --dbname postgres -Atc "$1"; }

  until aside 'select 1' > /dev/null 2>&1; do
    pg_ctl --pgdata "$folder/data" status > /dev/null || { cat "$folder/log"; return 1; }
    sleep 1
  done
  aside 'select datname from pg_database where datallowconn and not datistemplate' > "$folder/names"

  while read -r name; do
    pg_dump --host "$folder/socket" --username "$SUPERUSER" --dbname "$name" > /dev/null
    log "$name reads whole"
  done < "$folder/names"

  succeeded check
}

restore_database() {
  local moment=${1:?a moment, 2027-01-31 14:05:00+02, or latest}
  local how=()

  if [ -f "$PGDATA/postmaster.pid" ]; then
    echo "backup: the database runs, or was killed: stop it first" >&2
    exit 1
  fi

  # Nothing is thrown away before it is known that there is something to put in its place.
  if [[ $(pgbackrest --stanza="$STANZA" info) != *' backup: '* ]]; then
    echo "backup: there is nothing to restore from" >&2
    exit 1
  fi

  if [ "$moment" != latest ]; then
    how=(--type=time "--target=$moment" --target-action=promote)
  fi

  mkdir -p "$PGDATA"
  chmod 700 "$PGDATA"
  pgbackrest --stanza="$STANZA" --delta "${how[@]}" restore
  log "the database is laid out; it goes through its journal as it starts"
}

restore_files() {
  local from=/backups/files

  has_files || return 0

  # On a new server the folder is empty.
  if is_outside; then
    from=sealed:
  fi

  rclone copy --immutable --filter "- /$GONE/**" "$from" "bucket:$S3_BUCKET"
  log "the files are in the bucket"
}

# Whether the night's backup is to be made now. The first one at once: until it is there nothing
# can be restored.
is_time() {
  is_first || { [ "$(cat "$NIGHT")" != "$(date +%F)" ] && [ "$(date +%-H)" -ge "${BACKUP_HOUR:-3}" ]; }
}

# Nothing is known here of a backup, or of one that was checked.
is_first() { [ ! -f "$NIGHT" ] || [ ! -f /metrics/backup_check.prom ]; }

# Whole on Sundays, and then it is checked.
nightly() {
  "$0" files whole || log "the files were not copied"

  if is_first || [ "$(date +%u)" = 7 ]; then
    "$0" database full && "$0" check
  else
    "$0" database
  fi
}

# Every five minutes the files, as often as the journal leaves, and at night the database.
watch() {
  local not_before=0
  local has_stanza=

  wait_for_database

  while true; do
    remove_old_dumps
    look_at_journal || log "the database didn't say how its journal is"

    # A store that doesn't answer now is asked again: the files and the alerts don't wait for it.
    if [ -z "$has_stanza" ]; then
      if pgbackrest --stanza="$STANZA" stanza-create; then
        has_stanza=1
      else
        log "a store is not ready for the database, the next try is in five minutes"
      fi
    fi

    "$0" files || log "the files were not copied"

    if [ -n "$has_stanza" ] && is_time && [ "$(date +%s)" -ge "$not_before" ]; then
      if nightly; then
        date +%F > "$NIGHT"
      else
        # Not every five minutes: each try is a whole backup more on the disk.
        log "the backup failed, the next try is in an hour"
        not_before=$(($(date +%s) + 3600))
      fi
    fi

    look_at_journal || log "the database didn't say how its journal is"

    sleep 300 &
    wait $!
  done
}

case ${1:-} in
  watch) trap 'exit 0' TERM INT; watch ;;
  database) database "${2:-incr}" ;;
  files) files "${2:-}" ;;
  dump) dump "${2:-}" ;;
  check) check ;;
  list) pgbackrest --stanza="$STANZA" info ;;
  restore-database) restore_database "${2:-}" ;;
  restore-files) restore_files ;;
  *) sed -n '2,14s/^# \{0,1\}//p' "$0" >&2; exit 2 ;;
esac
