#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
repo_root=$(CDPATH='' cd "$script_dir/.." && pwd)
output=$(mktemp -d "${TMPDIR:-/tmp}/uwz_auth_gates.XXXXXXXX")
trap 'rm -rf "$output"' 0 1 2 15

check_redaction()
{
    if grep -Fq -e "$UWZ_SESSION_KEY_HEX" -e "$UWZ_JWT_KEY_HEX" -e 'uwz-redact-' "$@"; then
        printf '%s\n' 'auth_routes exposed credentials in output' >&2
        exit 1
    elif [ "$?" -ne 1 ]; then
        printf '%s\n' 'auth_routes credential scan failed' >&2
        exit 1
    fi
}

stop_server()
{
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
        server_pid=
    fi
}

probe_example()
(
    cd "$repo_root"
    umask 077
    unset UWZ_JWT_KEY_HEX UWZ_TLS_KEY UWZ_TLS_CERT UWZ_JWKS_PEER
    UWZ_SESSION_NONCE_DIR=$output/nonces
    UWZ_SESSION_KEY_HEX=$(openssl rand -hex 32)
    export UWZ_SESSION_NONCE_DIR UWZ_SESSION_KEY_HEX
    mkdir -m 700 "$UWZ_SESSION_NONCE_DIR"
    zig build auth_routes -Dsessions=true -Djwt=true "$@" -- --provision-nonce > "$output/provision.log" 2>&1
    cp "$UWZ_SESSION_NONCE_DIR"/* "$output/original"
    for argument in --provision-nonce --unknown; do
        if zig build auth_routes -Dsessions=true -Djwt=true "$@" -- "$argument" > "$output/rejected.log" 2>&1; then
            printf '%s\n' "auth_routes unexpectedly accepted $argument" >&2
            exit 1
        fi
        case $argument in
            --provision-nonce) expected=AlreadyProvisioned ;;
            --unknown) expected=UnexpectedArguments ;;
        esac
        if ! grep -Fq "error: $expected" "$output/rejected.log"; then
            printf '%s\n' "auth_routes failed without the expected $expected error" >&2
            exit 1
        fi
        cat "$output/rejected.log" >> "$output/provision.log"
        cmp "$output/original" "$UWZ_SESSION_NONCE_DIR"/*
    done
    printf '%s\n' 'auth_routes: nonce provisioned once, invalid arguments rejected'

    zig build auth-example -Dsessions=true -Djwt=true "$@" --prefix "$output"
    UWZ_JWT_KEY_HEX=$(openssl rand -hex 32)
    port_seed=$(od -An -N2 -tu2 /dev/urandom)
    UWZ_HTTP_PORT=$((20000 + port_seed % 12000))
    UWZ_TLS_KEY=$output/key.pem
    UWZ_TLS_CERT=$output/cert.pem
    export UWZ_JWT_KEY_HEX UWZ_HTTP_PORT UWZ_TLS_KEY UWZ_TLS_CERT
    export UWZ_JWT_ISSUER=fixture UWZ_JWT_AUDIENCE=example
    openssl req -new -x509 -newkey rsa:2048 -nodes -days 1 \
        -subj /CN=localhost -addext 'subjectAltName=IP:127.0.0.1' \
        -keyout "$UWZ_TLS_KEY" -out "$UWZ_TLS_CERT" > "$output/tls.log" 2>&1
    "$output/bin/auth_routes" > "$output/server.log" 2>&1 &
    server_pid=$!
    trap stop_server 0
    status=$(curl -q -s --http1.1 --noproxy '*' --cacert "$UWZ_TLS_CERT" \
        --retry 3 --retry-connrefused --retry-delay 1 --max-time 3 \
        -H 'Authorization: Bearer uwz-redact-authorization' \
        -H 'Cookie: __Host-uwz-session=uwz-redact-cookie' \
        -H 'X-CSRF-Token: uwz-redact-csrf' --request POST \
        --dump-header "$output/headers" --output "$output/body" --write-out '%{http_code}' \
        "https://127.0.0.1:$UWZ_HTTP_PORT/login")
    kill -0 "$server_pid"
    stop_server
    check_redaction "$output/provision.log" "$output/server.log" "$output/headers" "$output/body"
    test "$status" = 401
    test ! -s "$output/body"
    grep -iq '^WWW-Authenticate: Bearer .*error="invalid_token"' "$output/headers"
    grep -iq '^Cache-Control: no-store' "$output/headers"
    if grep -iq '^Set-Cookie:' "$output/headers"; then exit 1; fi
    printf '%s\n' 'auth_routes: verified HTTPS denial and credential redaction'
)

require_symbols()
{
    cohort=$1
    feature=$2
    expected=$3
    pattern=$4
    actual=false
    if grep -Eq "$pattern" "$output/$cohort.symbols"; then
        actual=true
    elif [ "$?" -ne 1 ]; then
        printf '%s\n' "$cohort: failed to read $feature symbols" >&2
        exit 1
    fi
    if [ "$actual" != "$expected" ]; then
        printf '%s\n' "$cohort: expected $feature symbols=$expected, found $actual" >&2
        exit 1
    fi
}

probe()
{
    cohort=$1
    sessions=$2
    jwt=$3
    sql=$4
    exercise=$5
    shift 5
    (
        cd "$repo_root/tests/package_consumer"
        zig build "$@" -Doptimize=debug -Dsessions="$sessions" -Djwt="$jwt" -Dsql="$sql" \
            -Dexercise-auth="$exercise" --prefix "$output/$cohort"
    )
    binary=$output/$cohort/bin/package_consumer
    nm -a "$binary" > "$output/$cohort.symbols"
    if [ "$exercise" = false ]; then
        sessions=false
        jwt=false
        sql=false
    fi
    require_symbols "$cohort" sessions "$sessions" 'sessions\.(root|keyring|envelope|nonce_file|json)\.'
    require_symbols "$cohort" jwt "$jwt" 'jwt\.(jwt|keys|claims)\.'
    require_symbols "$cohort" jwks "$jwt" 'jwt\.jwks\.'
    require_symbols "$cohort" postgres "$sql" 'sessions\.postgres\.'
    UWZ_PACKAGE_CONSUMER_AUTH=1 "$binary"
    printf '%s\n' "$cohort: sessions=$sessions jwt=$jwt session-postgres=$sql"
}

probe_example "$@"
probe unused true true false false "$@"
probe unused_no_metrics true true false false "$@" -Dmetrics=false
probe disabled false false false true "$@"
probe sessions true false false true "$@"
probe jwt false true false true "$@"
probe both true true false true "$@"
probe sessions_postgres true false true true "$@"
