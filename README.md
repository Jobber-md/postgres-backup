# postgres-backup

One image for the database of our servers and its backups: PostgreSQL 19, [pgBackRest](https://pgbackrest.org) and rclone. Two containers run it: the database itself, and `backup`, which keeps the copies.

| What | When | Lost with the server at most |
| --- | --- | --- |
| The database's journal | At once, at least every 5 minutes | 5 minutes |
| The files of a bucket | Every 5 minutes | 5 minutes |
| All databases of the server | Every night, whole on Sundays | — |
| A trial restore | On Sundays, from the store outside | — |

All of it is in two places: on the server, and sealed in a store outside with the S3 API. The first backup is made and checked right after the start.

## Use

```yaml
x-backups: &backups
  BACKUP_KEEP_DAYS: ${BACKUP_KEEP_DAYS:-14}
  BACKUP_HOUR: ${BACKUP_HOUR:-3}
  BACKUP_S3_ENDPOINT: ${BACKUP_S3_ENDPOINT:-}
  BACKUP_S3_REGION: ${BACKUP_S3_REGION:-}
  BACKUP_S3_BUCKET: ${BACKUP_S3_BUCKET:-}
  BACKUP_S3_ACCESS_KEY: ${BACKUP_S3_ACCESS_KEY:-}
  BACKUP_S3_SECRET_KEY: ${BACKUP_S3_SECRET_KEY:-}
  BACKUP_PASSWORD: ${BACKUP_PASSWORD:-}

services:
  postgres:
    image: ghcr.io/jobber-md/postgres-backup:19-6
    init: true
    stop_grace_period: 2m
    environment:
      <<: *backups
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:?}
    volumes:
      - postgres-data:/var/lib/postgresql
      - postgres-socket:/var/run/postgresql
      - backups:/backups

  backup:
    image: ghcr.io/jobber-md/postgres-backup:19-6
    init: true
    command: [backup.sh, watch]
    environment:
      <<: *backups
      S3_ENDPOINT: http://rustfs:9000
      S3_BUCKET: ${S3_BUCKET:?}
      S3_ACCESS_KEY: ${S3_ACCESS_KEY:?}
      S3_SECRET_KEY: ${S3_SECRET_KEY:?}
      TZ: Europe/Chisinau
    volumes:
      - postgres-data:/var/lib/postgresql
      - postgres-socket:/var/run/postgresql
      - backups:/backups
      - backup-metrics:/metrics
```

- **`init: true` is a must.** Without it the database takes a failed copy of its journal for a crash of its own and restarts.
- **The settings of the journal** (`archive_mode` and the others) are added by the image. Put your own settings of the database in `command: [postgres, -c, …]`.
- **The project's roles and databases** are made by a script of its own, mounted into `/docker-entrypoint-initdb.d`.

| Setting | Default | What it is |
| --- | --- | --- |
| `BACKUP_S3_ENDPOINT`, `_REGION`, `_BUCKET`, `_ACCESS_KEY`, `_SECRET_KEY` | — | The store outside, with a bucket for each project. Without the endpoint the backups stay on the server alone |
| `BACKUP_PASSWORD` | — | What the backups outside are sealed with. Keep it off the server too: nothing opens them without it |
| `BACKUP_KEEP_DAYS` | 14 | How many days back the database can be put as it was at any moment. The oldest data stays up to a week longer |
| `BACKUP_HOUR` | 3 | The hour of the night's backup, by `TZ` |
| `BACKUP_FILES` | `kept` | `kept`: files never change and are never deleted, so the copy is only added to. `mirrored`: they change and are deleted, and what was there before stays for `BACKUP_KEEP_DAYS` |
| `BACKUP_FILES_ON_SERVER` | `yes` | `no`: the files go straight to the store outside, which is then a must. For so many files that a second copy would fill the disk. A file changed to one of the same size is then seen at night |
| `BACKUP_STANZA` | `main` | The name of the database in the backups. Don't change it in a project that runs: the backups made before are no longer seen |
| `POSTGRES_USER` | `postgres` | The superuser. If it is another, set it for both containers |

Without `S3_BUCKET` only the database is backed up.

Every 5 minutes the copy of the files outside is compared by the list of the store alone, as a paid question about each file would add up to millions a month. Every night each file is asked of (`backup.sh files whole`): that finds one changed while its copy was on the way. For 20,000 files that was 24 list requests a pass, and one request for each file at night.

## A new store

Try it before the project's backups go there. In a folder of its own it puts, changes, deletes and brings back files, and takes all of it away:

```bash
docker run --rm --env-file <(grep '^BACKUP_S3_' .env.prod) --entrypoint try-store.sh ghcr.io/jobber-md/postgres-backup:19-6
```

## Commands

```bash
docker compose exec --user postgres backup backup.sh list    # what there is
docker compose exec --user postgres backup backup.sh check   # restore aside and read all of it
docker compose run --rm --no-deps backup backup.sh dump app  # one database into /backups/dumps, before its migrations
```

To restore, with the service, `backup` and `postgres` stopped:

```bash
docker compose run --rm --no-deps backup backup.sh restore-database '2027-01-31 14:05:00+02'   # or latest
docker compose up --detach --no-deps postgres                                                  # goes through its journal
docker compose run --rm --no-deps backup backup.sh restore-files
```

The commands are the same on a new server: the data comes from the store outside. In `mirrored` mode an empty bucket doesn't erase the copies: `backup.sh files` refuses to work until the files are back.

## Alerts

`backup` writes to the volume `/metrics` for node_exporter:

| Metric | An alert for |
| --- | --- |
| `backup_last_success_seconds{what="database\|files\|check"}` | Each of the three being long ago, and none so far (`absent`) |
| `backup_journal_failing` | 1 for a quarter of an hour: the journal doesn't leave, and what is written is on the server alone |

## A new version

Any change in `image/` takes a new number in `VERSION`: the first part is the version of PostgreSQL, the second is our own count. CI publishes the image after the merge, and never over a number that is there. Projects move to it by themselves, and their database restarts once.

```bash
./check.sh    # all of the above on this machine, in about a minute
```
