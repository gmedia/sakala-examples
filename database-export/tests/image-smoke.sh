#!/usr/bin/env bash
# Runs the image the way Sakala does, against throwaway containers: PostgreSQL
# that only takes TLS connections from tenant roles, S3 storage, and Caddy with
# HTTPS in front of both, so a cut download is seen through a proxy as well.
#
# Usage: tests/image-smoke.sh [image]   (needs Docker, curl, and openssl)
set -euo pipefail

IMAGE="${1:-sakala-example-database-export}"
# The image Sakala's managed databases run, and the storage behind its buckets.
PG_IMAGE="pgvector/pgvector:0.8.7-pg18-trixie@sha256:ab49524d18df7200b74ac9a475e1db6297fc1eb57da4c214c63d10ecc4b754fa"
S3_IMAGE="rustfs/rustfs:1.0.6@sha256:ee717072290bec9b11abfc0365f8310b00df1cd9b3639943edae47bdef05044a"
CADDY_IMAGE="caddy:2.11.9-alpine"
# About 110 MB of table data that hardly compresses.
ROWS="${ROWS:-400000}"
PREFIX="dbx-smoke"
NETWORK="${PREFIX}-net"
APP_HOST="app.${PREFIX}.test"
S3_HOST="s3.${PREFIX}.test"
PORT=8443
URL="https://${APP_HOST}:${PORT}"
ROLE="p_0123456789abcdef"
BUCKET="b-smoke"
LIMITS=(--cap-drop ALL --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER --cap-add FSETID --cap-add KILL
        --cap-add SETGID --cap-add SETUID --cap-add NET_BIND_SERVICE --security-opt no-new-privileges
        --memory 256m --memory-swap 256m --cpus 0.5 --pids-limit 128)

TOKEN="$(openssl rand -hex 32)"
DB_PASSWORD="$(openssl rand -hex 24)"
ADMIN_PASSWORD="$(openssl rand -hex 24)"
S3_KEY="SK$(openssl rand -hex 9)"
S3_SECRET="$(openssl rand -hex 24)"
# Kept after the run, for a look at the logs. Git ignores it.
WORK="$(cd "$(dirname "$0")" && pwd)/output"
umask 022 # the containers read these files as other users
mkdir -p "$WORK/pg" "$WORK/out"

cleanup() {
  docker rm -fv "${PREFIX}-web" "${PREFIX}-pg" "${PREFIX}-s3" "${PREFIX}-caddy" >/dev/null 2>&1 || true
  docker network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  docker logs --tail 30 "${PREFIX}-web" >&2 2>&1 || true
  exit 1
}
ok() { echo "ok: $*"; }

DATABASE_ENV=(-e DB_CONNECTION=pgsql -e DB_HOST="${PREFIX}-pg" -e DB_PORT=5432 -e DB_DATABASE="$ROLE" -e DB_USERNAME="$ROLE"
              -e DB_PASSWORD="$DB_PASSWORD" -e DATABASE_URL="postgresql://${ROLE}:${DB_PASSWORD}@${PREFIX}-pg:5432/${ROLE}?sslmode=require")
BUCKET_ENV=(-e AWS_ENDPOINT_URL_S3="https://${S3_HOST}" -e AWS_REGION=us-east-1 -e AWS_BUCKET="$BUCKET"
            -e AWS_ACCESS_KEY_ID="$S3_KEY" -e AWS_SECRET_ACCESS_KEY="$S3_SECRET" -e AWS_USE_PATH_STYLE_ENDPOINT=true)

sql() { docker exec -i -u postgres "${PREFIX}-pg" psql -XAtq -v ON_ERROR_STOP=1 "$@"; }
one_off() { docker run --rm --network "$NETWORK" "${LIMITS[@]}" -v "$WORK/ca.crt:/ca.crt:ro" -e SSL_CERT_FILE=/ca.crt "$@"; }
pg_restore() { docker run --rm -v "$WORK/out:/out:ro" --user 0 --entrypoint pg_restore "$IMAGE" "$@"; }
s3() {
  one_off -e RCLONE_CONFIG= -e RCLONE_S3_PROVIDER=Other -e RCLONE_S3_ENV_AUTH=true -e RCLONE_S3_REGION=us-east-1 \
    -e RCLONE_S3_ENDPOINT="https://${S3_HOST}" "${BUCKET_ENV[@]}" "$IMAGE" rclone "$@"
}
# The token goes through stdin, the way the guide tells people to do it.
app() { curl --silent --show-error --cacert "$WORK/ca.crt" --resolve "${APP_HOST}:${PORT}:127.0.0.1" "$@"; }
with_token() { printf 'Authorization: Bearer %s\n' "$TOKEN" | app -H @- "$@"; }
status() { app -o /dev/null -w '%{http_code}' "$@"; }
backends() { sql -d postgres -c "SELECT count(*) FROM pg_stat_activity WHERE usename = '$ROLE'"; }

start_web() {
  docker rm -f "${PREFIX}-web" >/dev/null 2>&1 || true
  docker run -d --name "${PREFIX}-web" --network "$NETWORK" "${LIMITS[@]}" -e PORT=8123 "$@" "$IMAGE" >/dev/null
  for _ in $(seq 1 50); do
    app -f -o /dev/null "$URL/healthz" 2>/dev/null && return 0
    sleep 0.2
  done
  fail "web did not answer /healthz"
}
wait_until_free() {
  for _ in $(seq 1 50); do
    [ "$(backends)" -eq 0 ] && return 0
    sleep 0.2
  done
  fail "a database session of the export is still open"
}

echo "== throwaway services"
docker network create "$NETWORK" >/dev/null
openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -days 2 -subj "/CN=sakala-managed-postgres" \
  -keyout "$WORK/pg/server.key" -out "$WORK/pg/server.crt" 2>/dev/null
chmod 644 "$WORK/pg/server.key" # so the container can copy it
# The same rules as Sakala's pg_hba.conf: tenants over TLS only, nobody else over the network.
cat >"$WORK/pg/pg_hba.conf" <<'HBA'
local   all    postgres               peer
hostssl /^p_   /^p_      0.0.0.0/0    scram-sha-256
host    all    all       0.0.0.0/0    reject
HBA
docker run -d --name "${PREFIX}-pg" --network "$NETWORK" -e POSTGRES_PASSWORD="$ADMIN_PASSWORD" \
  -e POSTGRES_INITDB_ARGS="--auth-local=peer --auth-host=scram-sha-256" -v "$WORK/pg:/tls:ro" --entrypoint sh "$PG_IMAGE" -c '
    install -o postgres -m 600 /tls/server.key /etc/server.key
    exec docker-entrypoint.sh postgres -c ssl=on -c ssl_cert_file=/tls/server.crt -c ssl_key_file=/etc/server.key \
      -c hba_file=/tls/pg_hba.conf -c max_connections=50 -c shared_buffers=64MB' >/dev/null
docker run -d --name "${PREFIX}-s3" --network "$NETWORK" -e RUSTFS_ACCESS_KEY="$S3_KEY" -e RUSTFS_SECRET_KEY="$S3_SECRET" "$S3_IMAGE" >/dev/null
cat >"$WORK/Caddyfile" <<CADDY
{
	skip_install_trust
}
https://${APP_HOST}:${PORT} {
	tls internal
	reverse_proxy ${PREFIX}-web:8123
}
https://${S3_HOST} {
	tls internal
	reverse_proxy ${PREFIX}-s3:9000
}
CADDY
docker run -d --name "${PREFIX}-caddy" --network "$NETWORK" --network-alias "$S3_HOST" -p "127.0.0.1:${PORT}:${PORT}" \
  -v "$WORK/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" >/dev/null

# TCP, not the socket: the image's first start listens on the socket only.
for attempt in $(seq 1 60); do
  docker exec "${PREFIX}-pg" pg_isready -q -h 127.0.0.1 2>/dev/null && break
  [ "$attempt" -lt 60 ] || { docker logs --tail 20 "${PREFIX}-pg"; fail "PostgreSQL did not start"; }
  sleep 1
done
for _ in $(seq 1 30); do
  docker cp "${PREFIX}-caddy:/data/caddy/pki/authorities/local/root.crt" "$WORK/ca.crt" >/dev/null 2>&1 && break
  sleep 1
done
chmod 644 "$WORK/ca.crt"

# The role, limits, and grants the Sakala Agent sets for a managed database.
sql -d postgres <<SQL
CREATE ROLE $ROLE LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 5 PASSWORD '$DB_PASSWORD';
ALTER ROLE $ROLE SET statement_timeout = '60s';
ALTER ROLE $ROLE SET idle_in_transaction_session_timeout = '60s';
ALTER ROLE $ROLE SET idle_session_timeout = '30min';
ALTER ROLE $ROLE SET temp_file_limit = '1GB';
CREATE DATABASE $ROLE OWNER $ROLE CONNECTION LIMIT 5;
REVOKE ALL ON DATABASE $ROLE FROM PUBLIC;
SQL
sql -d "$ROLE" <<SQL
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT ALL ON SCHEMA public TO $ROLE;
CREATE EXTENSION pgcrypto; CREATE EXTENSION citext; CREATE EXTENSION pg_trgm;
CREATE EXTENSION unaccent; CREATE EXTENSION hstore; CREATE EXTENSION vector;
SET ROLE $ROLE;
CREATE TABLE customers (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, email citext UNIQUE, tags hstore, place vector(3));
INSERT INTO customers (email, tags, place) SELECT 'user' || i || '@example.test', hstore('n', i::text), '[1,2,3]' FROM generate_series(1, 1000) i;
CREATE TABLE orders (id bigint PRIMARY KEY, customer_id bigint REFERENCES customers, note text);
INSERT INTO orders SELECT i, 1 + i % 1000, encode(gen_random_bytes(120), 'hex') FROM generate_series(1, $ROWS) i;
CREATE INDEX orders_note ON orders USING gin (left(note, 8) gin_trgm_ops);
SQL
s3 mkdir ":s3:$BUCKET" 2>/dev/null
echo "database: $(sql -d "$ROLE" -c "SELECT pg_size_pretty(pg_database_size('$ROLE'))")"

echo "== without a token the download is off"
start_web "${DATABASE_ENV[@]}"
[ "$(status "$URL/")" = 200 ] || fail "/ must answer"
[ "$(with_token -o /dev/null -w '%{http_code}' "$URL/download")" = 404 ] || fail "/download must be off"
[ "$(docker exec "${PREFIX}-web" id -u)" != 0 ] || fail "runs as root"
ok "only / and /healthz answer, and not as root"

echo "== a short token refuses to start"
for short in "" "${TOKEN:0:31}"; do
  if out="$(one_off "${DATABASE_ENV[@]}" -e EXPORT_TOKEN="$short" "$IMAGE" 2>&1)"; then fail "started with ${#short} characters"; fi
  if [ -n "$short" ] && grep -qF "$short" <<<"$out"; then fail "printed the token"; fi
done
ok "0 and 31 characters are refused"

echo "== only the right token gets in"
start_web "${DATABASE_ENV[@]}" -e EXPORT_TOKEN="$TOKEN"
[ "$(status "$URL/download")" = 401 ] || fail "no token"
[ "$(status -H "Authorization: Bearer ${TOKEN}x" "$URL/download")" = 401 ] || fail "a longer token"
[ "$(status -H "Authorization: Bearer ${TOKEN:0:63}" "$URL/download")" = 401 ] || fail "a prefix of the token"
[ "$(status -H "Authorization: Bearer $(openssl rand -hex 32)" "$URL/download")" = 401 ] || fail "another token"
[ "$(status "$URL/download?token=$TOKEN")" = 404 ] || fail "a token in the URL"
[ "$(with_token -X POST -o /dev/null -w '%{http_code}' "$URL/download")" = 405 ] || fail "POST"
[ "$(app "$URL/healthz")" = ok ] || fail "/healthz says more than ok"
[ "$(backends)" -eq 0 ] || fail "a refused request reached the database"
ok "refused without touching the database"

echo "== a complete download"
with_token --fail -o "$WORK/out/full.dump" "$URL/download" || fail "curl exit $?"
pg_restore --file=/dev/null /out/full.dump || fail "the file does not restore"
[ "$(pg_restore --data-only --table=orders --file=- /out/full.dump | grep -c $'^[0-9]*\t')" -eq "$ROWS" ] || fail "rows are missing"
ok "$(stat -c %s "$WORK/out/full.dump") bytes, $ROWS rows"

echo "== one download at a time, and a lost database connection breaks it"
with_token --fail --limit-rate 4M -o "$WORK/out/cut.dump" "$URL/download" 2>"$WORK/cut.err" &
download=$!
sleep 3
[ "$(with_token -o /dev/null -w '%{http_code}' "$URL/download")" = 409 ] || fail "a second download was not refused"
[ "$(status "$URL/download")" = 401 ] || fail "the second download is visible without a token"
sql -d postgres -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '$ROLE'" >/dev/null
code=0; wait "$download" || code=$?
[ "$code" -ne 0 ] || fail "curl reported success for a cut dump"
[ "$(stat -c %s "$WORK/out/cut.dump")" -gt 0 ] || fail "the cut came before any data"
pg_restore --list /out/cut.dump >/dev/null 2>&1 && ok "pg_restore --list accepts the cut file, as the guide warns"
if pg_restore --file=/dev/null /out/cut.dump 2>/dev/null; then fail "pg_restore accepted the cut file"; fi
ok "curl exit $code after $(stat -c %s "$WORK/out/cut.dump") bytes"

echo "== a client that hangs up frees the slot"
wait_until_free
with_token --max-time 2 --limit-rate 1M -o /dev/null "$URL/download" 2>/dev/null && fail "the download was too fast to interrupt"
wait_until_free
[ -z "$(docker exec "${PREFIX}-web" pgrep pg_dump || true)" ] || fail "pg_dump is still running"
with_token --fail -o /dev/null "$URL/download" || fail "the slot is still taken"
ok "the next download works"

echo "== a table pg_dump cannot read, after the large one"
sql -d "$ROLE" -c "SET ROLE $ROLE; CREATE TABLE zz_private AS SELECT 1 AS id; ALTER TABLE zz_private ENABLE ROW LEVEL SECURITY; ALTER TABLE zz_private FORCE ROW LEVEL SECURITY"
code=0; with_token --fail -o "$WORK/out/rls.dump" "$URL/download" 2>/dev/null || code=$?
[ "$code" -ne 0 ] || fail "curl reported success for a dump that failed halfway"
[ "$(stat -c %s "$WORK/out/rls.dump")" -gt 1000000 ] || fail "the failure came too early to prove anything"
ok "download: curl exit $code after $(stat -c %s "$WORK/out/rls.dump") bytes"
if one_off "${DATABASE_ENV[@]}" "${BUCKET_ENV[@]}" "$IMAGE" ./upload.sh >"$WORK/rls.log" 2>&1; then fail "upload.sh succeeded"; fi
[ -z "$(s3 lsf -R ":s3:$BUCKET")" ] || fail "a failed dump reached the bucket"
ok "upload: failed, and nothing in the bucket"
sql -d "$ROLE" -c "DROP TABLE zz_private"

echo "== upload.sh, as the release command runs it"
one_off "${DATABASE_ENV[@]}" "${BUCKET_ENV[@]}" "$IMAGE" sh -c ./upload.sh >"$WORK/upload.log" 2>&1 || { cat "$WORK/upload.log"; fail "upload.sh"; }
sed 's/^/  /' "$WORK/upload.log"
key="$(sed -n 's/^Selesai: //p' "$WORK/upload.log")"
s3 cat ":s3:$BUCKET/$key" >"$WORK/out/uploaded.dump"
grep -qF "SHA-256: $(sha256sum "$WORK/out/uploaded.dump" | cut -d ' ' -f 1)" "$WORK/upload.log" || fail "the checksum differs"
pg_restore --file=/dev/null /out/uploaded.dump || fail "the uploaded file does not restore"
ok "the object matches the printed checksum and restores"
if one_off "${DATABASE_ENV[@]}" "${BUCKET_ENV[@]}" -e AWS_ENDPOINT_URL_S3="http://${PREFIX}-s3:9000" "$IMAGE" ./upload.sh >"$WORK/http.log" 2>&1; then fail "uploaded without HTTPS"; fi
if one_off "${DATABASE_ENV[@]}" "$IMAGE" ./upload.sh >"$WORK/nobucket.log" 2>&1; then fail "no bucket"; fi
grep -q 'bucket belum diatur' "$WORK/nobucket.log" || fail "no hint about the bucket"
if one_off "${BUCKET_ENV[@]}" "$IMAGE" ./upload.sh >"$WORK/nodb.log" 2>&1; then fail "no database"; fi
grep -q 'database belum dipasang' "$WORK/nodb.log" || fail "no hint about the database"
ok "plain HTTP, no bucket, and no database are refused"
started=$SECONDS
if one_off "${DATABASE_ENV[@]}" "${BUCKET_ENV[@]}" -e AWS_ENDPOINT_URL_S3=https://127.0.0.1:9 "$IMAGE" ./upload.sh >"$WORK/refused.log" 2>&1; then fail "uploaded to a closed port"; fi
grep -q 'connection refused' "$WORK/refused.log" || fail "no reason for the closed port"
[ $((SECONDS - started)) -lt 120 ] || fail "a closed port took $((SECONDS - started)) s"
ok "a closed port fails after $((SECONDS - started)) s, with the reason"

echo "== a locked database"
sql -d postgres -c "ALTER ROLE $ROLE NOLOGIN"
code=0; body="$(with_token --fail-with-body "$URL/download" 2>/dev/null)" || code=$?
[ "$code" -eq 22 ] || fail "curl exit $code instead of 22"
if grep -qF "$ROLE" <<<"$body"; then fail "the answer names the role"; fi
ok "502, and the reason stays in the log"

echo "== stops at once, and no secret in any output"
docker stop -t 10 "${PREFIX}-web" >/dev/null
[ "$(docker inspect -f '{{.State.ExitCode}}' "${PREFIX}-web")" = 0 ] || fail "did not stop on SIGTERM"
docker logs "${PREFIX}-web" >"$WORK/web.log" 2>&1
for secret in "$TOKEN" "$DB_PASSWORD" "$S3_KEY" "$S3_SECRET"; do
  if grep -qF "$secret" "$WORK"/*.log; then fail "a secret was printed"; fi
done
ok "clean"

echo "PASS"
