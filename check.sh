#!/usr/bin/env bash
# The image tried on this machine as a server has it: backups made and checked, the database back
# to a moment, files changed and deleted, and all of it on a new server from the store outside.
# Then it takes all of it away.
#
#   ./check.sh [image]            both parts at once; without an image, builds it from image/
#   ./check.sh <image> database   one part: `database` or `files`
set -euo pipefail
cd "$(dirname "$0")"

export IMAGE=${1:-postgres-backup:check}
part=${2:-}

if [ -z "$part" ]; then
  [ -n "${1:-}" ] || docker build --quiet --tag "$IMAGE" image > /dev/null
  "$0" "$IMAGE" database &
  database=$!
  "$0" "$IMAGE" files &
  files=$!
  code=0
  wait "$database" || code=1
  wait "$files" || code=1
  [ "$code" != 0 ] || echo "the image is accepted"
  exit "$code"
fi

project=postgres-backup-check-$(openssl rand -hex 3)
folder=$(mktemp -d)

dc() { docker compose --project-name "$project" -f check/compose.yml "$@"; }
say() { printf '%-8s %3d s — %s\n' "$part" "$SECONDS" "$*"; }
fail() { echo "✖ $*" >&2; exit 1; }

clean_up() {
  local code=$?

  [ "$code" = 0 ] || dc logs --tail 40 postgres backup || true
  dc down --volumes --timeout 5 > /dev/null 2>&1 || true
  rm -rf "$folder"
  exit "$code"
}

trap clean_up EXIT

within() {
  local seconds=$1
  local what=$2
  local second
  shift 2

  for ((second = 0; second < seconds; second += 1)); do
    if "$@" > /dev/null 2>&1; then
      say "$what ($second s)"
      return
    fi
    # Its next try would be in an hour.
    [[ $(dc logs backup 2>&1) != *'the backup failed'* ]] || fail "the backup failed"
    sleep 1
  done

  fail "not in $seconds s: $what"
}

same() { [ "$2" = "$3" ] || fail "$1: «$2», not «$3»"; }
sql() { dc exec -T postgres psql --username owner --dbname "$1" -Atc "$2"; }
backup() { dc exec -T --user postgres backup backup.sh "$@"; }
has() { dc exec -T backup test -f "$1"; }
# How many times the store outside was asked of a single file.
questions() { dc logs outside 2> /dev/null | grep -c '"method":"HEAD"' || true; }
is_archived() { [ "$(sql first "select last_archived_wal >= '$1' from pg_stat_archiver")" = t ]; }

is_failing() { [ "$(sql first "select last_failed_time > coalesce(last_archived_time, '-infinity') from pg_stat_archiver")" = t ]; }

archive() {
  local wal

  wal=$(sql first 'select pg_walfile_name(pg_switch_wal())')
  within 30 "the journal is in the backups" is_archived "$wal"
}

# rclone with the settings backup.sh gives it: `s:` is the storage, `sealed:` the copy outside.
# shellcheck disable=SC2016 # the container's own variables
SETTINGS='
  export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_S_TYPE=s3 RCLONE_CONFIG_S_PROVIDER=Other
  export RCLONE_CONFIG_S_ENDPOINT=$S3_ENDPOINT RCLONE_CONFIG_S_FORCE_PATH_STYLE=true
  export RCLONE_CONFIG_S_ACCESS_KEY_ID=$S3_ACCESS_KEY RCLONE_CONFIG_S_SECRET_ACCESS_KEY=$S3_SECRET_KEY
  export RCLONE_CONFIG_SEALED_TYPE=crypt RCLONE_CONFIG_SEALED_REMOTE=s:outside/files
  export RCLONE_CONFIG_SEALED_PASSWORD=$(printf %s "$BACKUP_PASSWORD" | rclone obscure -)
'
files() { dc run --rm -T --no-deps --entrypoint bash backup -c "$SETTINGS $1" 2> "$folder/files" || { cat "$folder/files" >&2; return 1; }; }

restore() {
  dc stop backup postgres > /dev/null 2>&1
  dc run --rm --no-deps backup backup.sh restore-database "$1" > "$folder/log" 2>&1 \
    || { cat "$folder/log"; fail "the restore"; }
  dc up --detach --wait --no-deps postgres > /dev/null 2>&1
  within 60 "the database has gone through its journal" is_whole
}

is_whole() { [ "$(sql first 'select pg_is_in_recovery()')" = f ]; }

say "a server"
dc up --detach --wait rustfs outside > /dev/null 2>&1
files 'rclone mkdir s:files; rclone mkdir s:outside'
dc up --detach --wait postgres > /dev/null 2>&1
sql first "create table checked (what text); insert into checked values ('before')" > /dev/null
sql first 'create database second' > /dev/null
sql second "create table other (what text); insert into other values ('here')" > /dev/null
files 'printf one | rclone rcat s:files/a/kept; printf old | rclone rcat s:files/changed; printf x | rclone rcat s:files/deleted'
dc up --detach backup > /dev/null 2>&1

within 60 "the first backup is made, and restored aside from the store outside" has /metrics/backup_check.prom
logs=$(dc logs backup)
[[ $logs == *'first reads whole'* && $logs == *'second reads whole'* ]] || fail "not every database was read"
within 10 "the files too" has /metrics/backup_files.prom
logs=$(dc logs backup)
[[ $logs != *ERROR* ]] || { grep ERROR <<< "$logs" | head -5; fail "errors in putting files to the store outside"; }
[[ $(backup list) == *'cipher: mixed'* ]] || fail "the store outside is not sealed"

check_database() {
  say "one database in a file"
  within 10 "the journal leaves" dc exec -T backup grep -qx 'backup_journal_failing 0' /metrics/backup_journal.prom
  dc run --rm --no-deps backup backup.sh dump second > "$folder/log" 2>&1 || { cat "$folder/log"; fail "the dump"; }
  sql second "insert into other values ('a mistake')" > /dev/null
  dc exec -T --user postgres backup bash -c 'pg_restore --username owner --clean --if-exists --exit-on-error -d second /backups/dumps/second-*.dump'
  same "the rows" "$(sql second 'select string_agg(what, $$, $$) from other')" here

  say "a store outside that takes no journal"
  dc stop outside > /dev/null 2>&1
  sql first 'select pg_switch_wal()' > /dev/null
  within 90 "the database knows it" is_failing
  dc exec -T --user postgres backup touch -d '20 days ago' /backups/dumps/old.dump
  dc restart --timeout 5 --no-deps backup > /dev/null 2>&1
  within 60 "it is told of" dc exec -T backup grep -qx 'backup_journal_failing 1' /metrics/backup_journal.prom
  within 10 "an old dump is deleted" dc exec -T backup test ! -e /backups/dumps/old.dump
  dc up --detach --wait outside > /dev/null 2>&1

  say "back to a moment"
  sleep 1
  moment=$(sql first "select to_char(now(), 'YYYY-MM-DD HH24:MI:SSOF')")
  sleep 2
  sql first "insert into checked values ('a mistake')" > /dev/null
  archive
  restore "$moment"
  same "the rows" "$(sql first 'select string_agg(what, $$, $$) from checked')" before
  sql first "insert into checked values ('after')" > /dev/null
  archive

  say "a new server: nothing is left but the store outside"
  dc rm --stop --force postgres backup > /dev/null 2>&1
  docker volume rm "${project}"_{postgres-data,backups,metrics} > /dev/null
  files 'rclone purge s:files; rclone mkdir s:files'
  restore latest
  same "the rows" "$(sql first 'select string_agg(what, $$, $$) from checked')" 'before, after'
  same "the other database" "$(sql second 'select what from other')" here
  dc run --rm -T --no-deps backup backup.sh restore-files
  same "the files" "$(files 'rclone cat s:files/a/kept; rclone cat s:files/changed')" oneold
  dc up --detach backup > /dev/null 2>&1
  within 60 "the backups go on" has /metrics/backup_check.prom
}

# What each pass costs: it must not grow with the number of the files.
check_questions() {
  local before
  local asked

  # shellcheck disable=SC2016 # for the shell of the container
  files 'mkdir /tmp/many; for i in $(seq 40); do echo "$i" > "/tmp/many/$i"; done; rclone copy /tmp/many s:files/many'
  backup files
  before=$(questions)
  backup files
  asked=$(($(questions) - before))
  [ "$asked" -lt 10 ] || fail "$1: $asked questions of 40 files"
  backup files whole
  [ $(($(questions) - before - asked)) -ge 40 ] || fail "$1: the whole pass asked of too few"
}

check_files() {
  say "how much the store outside is asked"
  check_questions mirrored
  files 'rclone purge s:files/many'
  backup files
  files 'rclone purge sealed:.gone; rm -rf /backups/files/.gone'

  say "one changed while its copy was on the way"
  files 'printf late | rclone rcat s:files/changed; sleep 1; printf old | rclone rcat sealed:changed'
  backup files whole
  same "the whole pass sees it" "$(files 'rclone cat sealed:changed')" late
  files 'printf old | rclone rcat s:files/changed'
  backup files
  files 'rclone purge sealed:.gone; rm -rf /backups/files/.gone'

  say "a store is tried before its use"
  ! dc run --rm -T --no-deps --entrypoint try-store.sh backup > /dev/null 2>&1 || fail "it was tried among the backups"
  docker run --rm --network "${project}_default" -e RCLONE_NO_CHECK_CERTIFICATE=true \
    -e BACKUP_S3_ENDPOINT=https://outside -e 'BACKUP_S3_BUCKET="outside"' -e BACKUP_S3_ACCESS_KEY=check \
    -e BACKUP_S3_SECRET_KEY=check-secret --entrypoint try-store.sh "$IMAGE" > "$folder/log" 2>&1 \
    || { cat "$folder/log"; fail "the trial of the store"; }
  same "what it says" "$(tail -n 1 "$folder/log")" 'the store is good, and nothing of the trial is left in it'

  say "files are changed and deleted"
  files 'printf new | rclone rcat s:files/changed; rclone deletefile s:files/deleted'
  backup files
  same "the copy outside" "$(files 'rclone lsf -R --files-only --exclude "/.gone/**" sealed: | sort | paste -sd " " -')" 'a/kept changed'
  same "the changed one" "$(files 'rclone cat sealed:changed')" new
  same "what is gone is kept" "$(files 'rclone lsf -R --files-only sealed:.gone | cut -d/ -f2 | sort | paste -sd " " -')" 'changed deleted'
  same "and on the server" "$(files 'cat /backups/files/.gone/*/changed')" old
  files 'rclone copy sealed:.gone sealed:.gone-was; rclone move sealed:.gone-was "sealed:.gone/2020-01-01T000000"; mkdir -p /backups/files/.gone/2020-01-01T000000; chown postgres /backups/files/.gone/2020-01-01T000000'
  backup files
  same "after its time it is not" "$(files 'rclone lsf --dirs-only sealed:.gone; ls /backups/files/.gone' | grep -c 2020 || true)" 0

  say "an empty bucket doesn't empty the copies"
  files 'rclone move s:files s:outside/aside'
  ! backup files > /dev/null 2>&1 || fail "it was taken for the files"
  same "the copy outside" "$(files 'rclone cat sealed:a/kept')" one
  backup restore-files
  same "the files are back" "$(files 'rclone lsf -R --files-only s:files | sort | paste -sd " " -')" 'a/kept changed'

  say "files that are kept"
  export BACKUP_FILES=kept
  dc up --detach --no-deps backup > /dev/null 2>&1
  files 'rclone deletefile s:files/a/kept'
  backup files
  same "one lost from the bucket" "$(files 'rclone cat sealed:a/kept')" one
  check_questions kept
  files 'printf other | rclone rcat s:files/changed'
  ! backup files > /dev/null 2>&1 || fail "a changed file was taken"
  same "one that has changed" "$(files 'rclone cat sealed:changed')" new

  say "files that have no second copy on the server"
  export BACKUP_FILES=mirrored BACKUP_FILES_ON_SERVER=no
  # Without the one that watches: its pass at the start would come between.
  dc stop backup > /dev/null 2>&1
  backup() { dc run --rm -T --no-deps backup backup.sh "$@"; }
  files 'rclone purge sealed:; rm -rf /backups/files; rclone purge s:files; rclone mkdir s:files; printf one | rclone rcat s:files/a/kept; printf old | rclone rcat s:files/changed; printf gone | rclone rcat s:files/deleted'
  backup files
  same "the copy outside" "$(files 'rclone lsf -R --files-only sealed: | sort | paste -sd " " -')" 'a/kept changed deleted'
  check_questions 'mirrored, straight from the bucket'
  files 'rclone purge s:files/many; printf newer | rclone rcat s:files/changed; rclone deletefile s:files/deleted'
  backup files
  same "the files that are" "$(files 'rclone lsf -R --files-only --exclude "/.gone/**" sealed: | sort | paste -sd " " -')" 'a/kept changed'
  same "the changed one" "$(files 'rclone cat sealed:changed')" newer
  # Once each: the whole pass has copied nothing anew.
  same "what is gone is kept" "$(files 'rclone cat "sealed:.gone" --include "*/deleted"; rclone cat "sealed:.gone" --include "*/changed"')" goneold
  files 'printf NEWER | rclone rcat s:files/changed'
  backup files whole
  same "one of the same size, at night" "$(files 'rclone cat sealed:changed')" NEWER
  same "nothing is on the server" "$(files 'ls /backups' | grep -c '^files$' || true)" 0
  files 'rclone purge s:files; rclone mkdir s:files'
  ! backup files > /dev/null 2>&1 || fail "an empty bucket was taken for the files"
  backup restore-files
  same "the files are back" "$(files 'rclone lsf -R --files-only s:files | sort | paste -sd " " -')" 'a/kept changed'
  ! dc run --rm -T --no-deps -e BACKUP_S3_ENDPOINT= backup backup.sh files > /dev/null 2>&1 || fail "files without any copy went for a success"
}

"check_$part"
say "done"
