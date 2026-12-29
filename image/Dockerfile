# PostgreSQL with pgBackRest and rclone beside it: the database of a server and what keeps its
# backups are two containers of this one image (README.md), as the journal is taken to the backups
# by the database itself. Debian's and not Alpine's: pgBackRest there does not know PostgreSQL 19.
FROM postgres:19-trixie@sha256:a3b48114862b375a73475637947e96ac529f8833eb805f85e9b3c7257e5f03e8
RUN apt-get update \
  && apt-get install -y --no-install-recommends pgbackrest rclone ca-certificates curl \
  && rm -rf /var/lib/apt/lists/* \
  && mkdir -p /backups /metrics /var/spool/pgbackrest /etc/pgbackrest/conf.d \
  && chown postgres:postgres /backups /metrics /var/spool/pgbackrest /etc/pgbackrest /etc/pgbackrest/conf.d
COPY backup.sh backup-settings.sh try-store.sh with-backups.sh /usr/local/bin/
RUN chmod +x /usr/local/bin/*.sh
ENTRYPOINT ["with-backups.sh"]
CMD ["postgres"]
