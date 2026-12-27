#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."
sql_zig=${UWZ_ZIG:-zig}
sql_image=${UWZ_SQL_TEST_IMAGE:-postgres@sha256:f4c66b820c6f974249089d3d16d86a3698eae11e8746eb6644b2271031e91232}
sql_directory=$(mktemp -d "${TMPDIR:-/tmp}/uwz_sql_test.XXXXXXXX")
sql_container=

cleanup()
{
    if [ -n "$sql_container" ]; then
        # Cleanup is best effort if the daemon already removed the --rm container.
        docker rm --force "$sql_container" >/dev/null 2>&1 || true
    fi
    rm -rf "$sql_directory"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' HUP TERM

umask 077
printf 'POSTGRES_PASSWORD=' > "$sql_directory/postgres.env"
openssl rand -hex 24 >> "$sql_directory/postgres.env"
printf '%s\n' 'POSTGRES_USER=uwz_test' 'POSTGRES_DB=uwz_test' >> "$sql_directory/postgres.env"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$sql_directory/ca.key" \
    -out "$sql_directory/ca.pem" -days 1 -subj /CN=uwz-sql-test-ca \
    2> "$sql_directory/openssl.log"
openssl req -newkey rsa:2048 -nodes -keyout "$sql_directory/server.key" \
    -out "$sql_directory/server.csr" -subj /CN=localhost \
    2>> "$sql_directory/openssl.log"
printf '%s\n' 'subjectAltName=DNS:localhost,IP:127.0.0.1' 'extendedKeyUsage=serverAuth' > "$sql_directory/extensions.cnf"
openssl x509 -req -in "$sql_directory/server.csr" -CA "$sql_directory/ca.pem" \
    -CAkey "$sql_directory/ca.key" -CAcreateserial -out "$sql_directory/server.pem" \
    -days 1 -extfile "$sql_directory/extensions.cnf" 2>> "$sql_directory/openssl.log"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$sql_directory/untrusted.key" \
    -out "$sql_directory/untrusted.pem" -days 1 -subj /CN=uwz-sql-untrusted-ca \
    2>> "$sql_directory/openssl.log"

sql_container=$(docker run --detach --rm --env-file "$sql_directory/postgres.env" \
    --publish 127.0.0.1::5432 --tmpfs /var/lib/postgresql/data "$sql_image")
sql_attempt=0
until docker exec "$sql_container" pg_isready -h 127.0.0.1 -U uwz_test -d uwz_test >/dev/null 2>&1; do
    sql_attempt=$((sql_attempt + 1))
    if [ "$sql_attempt" -ge 30 ]; then
        printf '%s\n' 'PostgreSQL test database did not become ready' >&2
        exit 1
    fi
    sleep 1
done
docker exec "$sql_container" mkdir -p /tmp/uwz_sql_tls
docker cp "$sql_directory/server.pem" "$sql_container:/tmp/uwz_sql_tls/server.pem" >/dev/null
docker cp "$sql_directory/server.key" "$sql_container:/tmp/uwz_sql_tls/server.key" >/dev/null
docker exec "$sql_container" chown -R postgres:postgres /tmp/uwz_sql_tls
docker exec "$sql_container" chmod 600 /tmp/uwz_sql_tls/server.key
docker exec "$sql_container" psql -U uwz_test -d uwz_test -v ON_ERROR_STOP=1 \
    -c "ALTER SYSTEM SET ssl = 'on'" \
    -c "ALTER SYSTEM SET ssl_cert_file = '/tmp/uwz_sql_tls/server.pem'" \
    -c "ALTER SYSTEM SET ssl_key_file = '/tmp/uwz_sql_tls/server.key'" \
    -c 'SELECT pg_reload_conf()' \
    -c "CREATE ROLE uwz_unicode LOGIN PASSWORD U&'x\0340'" \
    -c "CREATE ROLE uwz_unicode_cjk LOGIN PASSWORD U&'x\+02F868'" >/dev/null

# SIGHUP applies SSL settings asynchronously; wait for the configured value.
sql_attempt=0
until [ "$(docker exec "$sql_container" psql -U uwz_test -d uwz_test -Atc 'SHOW ssl')" = on ]; do
    sql_attempt=$((sql_attempt + 1))
    if [ "$sql_attempt" -ge 30 ]; then
        printf '%s\n' 'PostgreSQL TLS configuration did not become ready' >&2
        exit 1
    fi
    sleep 1
done
sql_mapping=$(docker port "$sql_container" 5432/tcp)
UWZ_SQL_TEST_PORT=${sql_mapping##*:}
UWZ_SQL_TEST_TLS_PORT=$UWZ_SQL_TEST_PORT
UWZ_SQL_TEST_PASSWORD=$(sed -n 's/^POSTGRES_PASSWORD=//p' "$sql_directory/postgres.env")
UWZ_SQL_TEST_UNICODE_PASSWORD=$(printf 'x\315\200')
UWZ_SQL_TEST_CJK_PASSWORD=$(printf 'x\360\257\241\250')
UWZ_SQL_TEST_CA_PATH=$sql_directory/ca.pem
UWZ_SQL_TEST_UNTRUSTED_CA_PATH=$sql_directory/untrusted.pem
export UWZ_SQL_TEST_PORT UWZ_SQL_TEST_TLS_PORT UWZ_SQL_TEST_PASSWORD
export UWZ_SQL_TEST_CA_PATH UWZ_SQL_TEST_UNTRUSTED_CA_PATH UWZ_SQL_TEST_UNICODE_PASSWORD
export UWZ_SQL_TEST_CJK_PASSWORD

printf '%s\n' "SQL integration image: $sql_image"
docker exec "$sql_container" psql -U uwz_test -d uwz_test -Atc 'SHOW server_version'
"$sql_zig" build test -Dsql=true -Dsqlite=true "$@"

# Each worker owns its migration history. Check durable results from a
# separate connection after the worker exits.
for option in "$@"; do
    case "$option" in
        -Djobs|-Djobs=true) ;;
        *) continue ;;
    esac
    docker exec "$sql_container" psql -U uwz_test -d uwz_test -v ON_ERROR_STOP=1 \
        -c 'CREATE DATABASE uwz_jobs_example' \
        -c 'CREATE DATABASE uwz_orders_example' >/dev/null
    PGHOST=127.0.0.1 PGPORT="$UWZ_SQL_TEST_PORT" PGUSER=uwz_test \
        PGPASSWORD="$UWZ_SQL_TEST_PASSWORD" PGDATABASE=uwz_jobs_example \
        PGSSLSERVERNAME=localhost PGSSLROOTCERT="$UWZ_SQL_TEST_CA_PATH" \
        UWZ_SQL_ALLOW_PLAINTEXT=0 \
        "$sql_zig" build jobs_postgres -Dsql=true -Dsqlite=true "$@"
    completed=$(docker exec "$sql_container" psql -U uwz_test -d uwz_jobs_example \
        -v ON_ERROR_STOP=1 -Atc "SELECT count(*) FROM public.uwz_jobs
          WHERE kind = 'catalog_revision' AND state = 'completed' AND attempts = 1
            AND lease_owner IS NULL AND leased_until IS NULL")
    if [ "$completed" != 1 ]; then
        printf '%s\n' 'The PostgreSQL example did not acknowledge its job' >&2
        exit 1
    fi
    printf '%s\n' 'PostgreSQL jobs example verified over TLS'

    PGHOST=127.0.0.1 PGPORT="$UWZ_SQL_TEST_PORT" PGUSER=uwz_test \
        PGPASSWORD="$UWZ_SQL_TEST_PASSWORD" PGDATABASE=uwz_orders_example \
        PGSSLSERVERNAME=localhost PGSSLROOTCERT="$UWZ_SQL_TEST_CA_PATH" \
        UWZ_SQL_ALLOW_PLAINTEXT=0 \
        "$sql_zig" build jobs_postgres_transaction -Dsql=true -Dsqlite=true "$@"
    # PostgreSQL identity values survive rollback. On this empty database,
    # id > 1 proves a prior enqueue was attempted, yet only one job survived.
    receipts=$(docker exec "$sql_container" psql -U uwz_test -d uwz_orders_example \
        -v ON_ERROR_STOP=1 -Atc "SELECT count(*)
          FROM public.orders o JOIN public.uwz_jobs j ON j.idempotency_key = o.id
          WHERE o.id = 'order-7' AND o.quantity = 2 AND j.kind = 'receipt'
            AND j.payload = convert_to(o.id, 'UTF8') AND j.state = 'completed'
            AND j.attempts = 1 AND j.lease_owner IS NULL AND j.leased_until IS NULL
            AND j.id > 1 AND (SELECT count(*) FROM public.uwz_jobs) = 1
            AND (SELECT count(*) FROM public.orders) = 1")
    if [ "$receipts" != 1 ]; then
        printf '%s\n' 'Expected only the committed order and its completed receipt job' >&2
        exit 1
    fi
    printf '%s\n' 'PostgreSQL order and receipt commit and rollback verified over TLS'
    break
done
