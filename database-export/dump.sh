#!/bin/sh
# Writes a dump of the attached database to stdout, in pg_dump's custom format.
# Shared by upload.sh and server.mjs.
#
# Sakala sets DB_* when a database is attached. They become libpq variables, so
# the password never appears in a command line.
set -eu

no_database='database belum dipasang ke proyek ini. Pasang dari halaman Database di Console, lalu Redeploy.'
export PGHOST="${DB_HOST:?$no_database}"
export PGPORT="${DB_PORT:-5432}"
export PGDATABASE="${DB_DATABASE:?$no_database}"
export PGUSER="${DB_USERNAME:?$no_database}"
export PGPASSWORD="${DB_PASSWORD:?$no_database}"
# Sakala's database server only accepts TLS connections.
export PGSSLMODE=require

# Without a lock timeout, a running migration could keep pg_dump waiting forever.
exec pg_dump --format=custom --no-password --lock-wait-timeout=30s
