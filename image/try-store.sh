#!/bin/bash
# Tries a store outside before a project's backups go there: files put, changed, deleted and brought
# back by backup.sh itself, in a folder of its own, which it takes away after. It needs no database,
# and touches nothing else in the store.
#
#   docker run --rm --env-file <the project's BACKUP_S3_* settings> --entrypoint try-store.sh <image>
set -euo pipefail

# backup.sh writes there, and a trial must not come among the backups.
if [ -n "$(find /backups /metrics -mindepth 1 -print -quit)" ]; then
  echo "✖ run it without the project's volumes" >&2
  exit 1
fi

# Docker's --env-file leaves the quotes in.
for name in ENDPOINT REGION BUCKET ACCESS_KEY SECRET_KEY; do
  name=BACKUP_S3_$name
  value=${!name:-}
  value=${value#\"}
  export "$name=${value%\"}"
done

bucket=${BACKUP_S3_BUCKET:?}
trial=trial-$(date +%s)-$RANDOM
export BACKUP_S3_REGION=${BACKUP_S3_REGION:-auto} BACKUP_S3_BUCKET=$bucket/$trial/copy
export S3_ENDPOINT=${BACKUP_S3_ENDPOINT:?} S3_REGION=$BACKUP_S3_REGION S3_BUCKET=$bucket/$trial/files
export S3_ACCESS_KEY=${BACKUP_S3_ACCESS_KEY:?} S3_SECRET_KEY=${BACKUP_S3_SECRET_KEY:?}
export BACKUP_FILES=mirrored BACKUP_PASSWORD=$trial
# The project's files are in the same store here, and its key may not look whether there is a bucket.
export RCLONE_CONFIG_BUCKET_NO_CHECK_BUCKET=true

export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_T_TYPE=s3 RCLONE_CONFIG_T_PROVIDER=Other
export RCLONE_CONFIG_T_ENDPOINT=$S3_ENDPOINT RCLONE_CONFIG_T_REGION=$S3_REGION RCLONE_CONFIG_T_FORCE_PATH_STYLE=true
export RCLONE_CONFIG_T_ACCESS_KEY_ID=$S3_ACCESS_KEY RCLONE_CONFIG_T_SECRET_ACCESS_KEY=$S3_SECRET_KEY
export RCLONE_CONFIG_T_NO_CHECK_BUCKET=true RCLONE_CONFIG_T_NO_HEAD=true
export RCLONE_CONFIG_SEALED_TYPE=crypt RCLONE_CONFIG_SEALED_REMOTE=t:$BACKUP_S3_BUCKET/files
RCLONE_CONFIG_SEALED_PASSWORD=$(printf %s "$BACKUP_PASSWORD" | rclone obscure -)
export RCLONE_CONFIG_SEALED_PASSWORD

files=t:$S3_BUCKET
log=$(mktemp)

fail() { echo "✖ $*" >&2; exit 1; }
same() { [ "$2" = "$3" ] || fail "$1: «$2», not «$3»"; echo "✔ $1"; }
put() { printf %s "$2" | rclone rcat "$files/$1"; }
names() { rclone lsf -R --files-only "$@" | sort | paste -sd ' ' -; }

run() {
  backup.sh "$@" > "$log" 2>&1 || { cat "$log" >&2; fail "backup.sh $*"; }
  ! grep -E 'ERROR|Failed' "$log" >&2 || fail "errors in backup.sh $*"
}

clean_up() {
  local code=$?

  rclone delete "t:$bucket/$trial" 2> /dev/null || true

  if [ -n "$(rclone lsf -R --files-only "t:$bucket/$trial" 2> /dev/null)" ]; then
    echo "✖ $trial is left in the store: delete it" >&2
    code=1
  fi

  [ "$code" != 0 ] || echo "the store is good, and nothing of the trial is left in it"
  exit "$code"
}

trap clean_up EXIT

put a/stays one
put changed old
put deleted two
run files
same "files are put there" "$(names sealed:)" 'a/stays changed deleted'

sleep 1
put changed new
rclone deletefile "$files/deleted"
run files
same "changed and deleted ones follow" "$(names --exclude '/.gone/**' sealed:) $(rclone cat sealed:changed)" 'a/stays changed new'
same "what was there before is kept" "$(names sealed:.gone | sed 's#[^ ]*/##g')" 'changed deleted'

rclone move sealed:.gone "sealed:.old/2020-01-01T000000" && rclone move sealed:.old sealed:.gone
run files whole
same "and leaves after its time" "$(names sealed:.gone)" ''

rclone delete "$files"
run restore-files
same "the files come back" "$(names "$files") $(rclone cat "$files/changed")" 'a/stays changed new'
