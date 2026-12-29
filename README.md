# postgres-backup

Общий образ базы и её бэкапов для серверов наших проектов: PostgreSQL 19, [pgBackRest](https://pgbackrest.org) и rclone. Из него запускают два контейнера: саму базу и `backup`, который хранит её копии.

| Что | Когда | Сколько потеряем вместе с сервером |
| --- | --- | --- |
| Журнал базы | Сразу, не реже раза в 5 минут | До 5 минут |
| Файлы бакета | Раз в 5 минут | До 5 минут |
| Все базы сервера | Каждую ночь, по воскресеньям целиком | — |
| Пробное восстановление | По воскресеньям, из внешнего хранилища | — |

Всё лежит в двух местах: на сервере и во внешнем хранилище с S3 API, там зашифровано. Первая копия и её проверка делаются сразу после запуска.

## Подключение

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
    image: ghcr.io/jobber-md/postgres-backup:19-1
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
    image: ghcr.io/jobber-md/postgres-backup:19-1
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

- **`init: true` обязателен.** Без него сбой копирования журнала база примет за свой и перезапустится.
- **Настройки журнала** (`archive_mode` и другие) образ добавляет сам. Свои параметры базы пишите в `command: [postgres, -c, …]`.
- **Роли и базы проекта** заводит его собственный скрипт, смонтированный в `/docker-entrypoint-initdb.d`.

| Настройка | По умолчанию | Что это |
| --- | --- | --- |
| `BACKUP_S3_ENDPOINT`, `_REGION`, `_BUCKET`, `_ACCESS_KEY`, `_SECRET_KEY` | — | Внешнее хранилище, у каждого проекта свой бакет. Без адреса копии остаются только на сервере |
| `BACKUP_PASSWORD` | — | Чем зашифрованы внешние копии. Держите его и вне сервера: без него их не открыть |
| `BACKUP_KEEP_DAYS` | 14 | За сколько дней можно вернуть базу на любой момент. Самые старые данные лежат ещё до недели дольше |
| `BACKUP_HOUR` | 3 | Час ночной копии, по `TZ` |
| `BACKUP_FILES` | `kept` | `kept` — файлы не меняются и не удаляются, копия только пополняется. `mirrored` — меняются и удаляются, прежние лежат ещё `BACKUP_KEEP_DAYS` |
| `BACKUP_STANZA` | `main` | Имя базы внутри копий. У работающего проекта не меняйте: прежние копии станут не видны |
| `POSTGRES_USER` | `postgres` | Суперпользователь. Если он другой, задайте его обоим контейнерам |

Без `S3_BUCKET` копируется только база.

## Команды

```bash
docker compose exec --user postgres backup backup.sh list    # что есть
docker compose exec --user postgres backup backup.sh check   # восстановить рядом и прочитать целиком
```

Восстановление, при остановленных сервисе, `backup` и `postgres`:

```bash
docker compose run --rm --no-deps backup backup.sh restore-database '2027-01-31 14:05:00+02'   # или latest
docker compose up --detach --no-deps postgres                                                  # проходит журнал
docker compose run --rm --no-deps backup backup.sh restore-files
```

Для нового сервера команды те же: данные придут из внешнего хранилища. Пока файлы не возвращены, пустой бакет копии не сотрёт: `backup.sh files` откажется работать.

## Оповещения

Успехи пишутся в том `/metrics` для node_exporter: `backup_last_success_seconds{what="database|files|check"}`. Проекту нужны правила «давно не было» для каждого из трёх и «ещё ни разу» (`absent`), а также оповещение о том, что журнал не уходит: `pg_stat_archiver` в базе.

## Новая версия

Любая правка `image/` — новый номер в `VERSION`: первое число — версия PostgreSQL, второе — наш счётчик. После слияния CI публикует образ, опубликованный номер не перезаписывается. Проекты переходят на него сами, при этом их база один раз перезапускается.

```bash
./check.sh    # всё описанное выше на этой машине, меньше минуты
```
