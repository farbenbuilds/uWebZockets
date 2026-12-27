"""Exercise SQLite CRUD and JWT-to-session login against the installed recipes."""
import base64
import contextlib
import hmac
import http.client
from http.cookies import SimpleCookie
import json
import os
from pathlib import Path
import secrets
import socket
import ssl
import subprocess
import sys
import tempfile
import time

HOST = "127.0.0.1"
SESSION_NAME = "__Host-uwz-session"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def command(binary):
    loader = os.environ.get("UWEBZOCKETS_RUNTIME_DYNAMIC_LINKER")
    if loader and "*" not in loader:
        return [loader, "--library-path", os.environ["UWEBZOCKETS_RUNTIME_LIBRARY_PATH"], binary]
    return [binary]


def request(connection, method, path, expected, headers=None):
    with contextlib.closing(connection):
        connection.request(method, path, headers=headers or {})
        response = connection.getresponse()
        body = response.read()
        require(response.status == expected,
                f"{method} {path} returned {response.status}, expected {expected}")
        return response.headers, body


@contextlib.contextmanager
def server(binary, env, tls=None):
    with socket.socket() as listener:
        listener.bind((HOST, 0))
        port = listener.getsockname()[1]

    def connect():
        if tls is not None:
            return http.client.HTTPSConnection(HOST, port, context=tls, timeout=4)
        return http.client.HTTPConnection(HOST, port, timeout=4)

    process = subprocess.Popen(command(binary), env=dict(env, UWZ_HTTP_PORT=str(port)),
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    output = bytearray()
    try:
        deadline = time.monotonic() + 10
        while True:
            require(process.poll() is None, f"{binary.name} exited during startup")
            try:
                with contextlib.closing(connect()) as connection:
                    connection.connect()
                break
            except ConnectionRefusedError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(0.05)
        yield connect, output
        require(process.poll() is None, f"{binary.name} exited early")
    finally:
        process.terminate()
        try:
            logs, _ = process.communicate(timeout=8)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            raise
        output.extend(logs)
    require(process.returncode == 0, f"{binary.name} did not shut down cleanly")


def sqlite_crud(binary, env):
    with server(binary, dict(env, UWZ_SQLITE_PATH=":memory:")) as (connect, _):
        path = "/items/42"
        request(connect(), "GET", "/items/0", 400)
        request(connect(), "GET", path, 404)
        for method, value in (("POST", 0), ("GET", 0), ("PUT", 1), ("GET", 1)):
            headers, body = request(connect(), method, path, 200)
            require(headers.get_content_type() == "application/json", "invalid item content type")
            require(json.loads(body) == {"id": 42, "value": value}, f"wrong {method} result")
        _, body = request(connect(), "DELETE", path, 204)
        require(not body, "DELETE returned content")
        request(connect(), "GET", path, 404)
    print("SQLite HTTP create, read, update and delete passed")


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def sign_token(key, subject):
    claims = {"iss": "fixture", "aud": "catalog", "sub": subject, "exp": int(time.time()) + 60}
    data = encode(b'{"alg":"HS256"}') + b"." + encode(json.dumps(claims).encode())
    return data + b"." + encode(hmac.digest(key, data, "sha256"))


def session_value(headers, *, cleared=False):
    fields = headers.get_all("Set-Cookie", [])
    require(len(fields) == 1, "expected exactly one session cookie")
    cookies = SimpleCookie(fields[0])
    require(list(cookies) == [SESSION_NAME], "unexpected session cookie name")
    cookie = cookies[SESSION_NAME]
    require(cookie["secure"] and cookie["httponly"] and cookie["samesite"] == "Lax",
            "missing session cookie protections")
    require(cookie["path"] == "/" and not cookie["domain"], "incorrect cookie scope")
    if cleared:
        require(not cookie.value and cookie["max-age"] == "0", "logout did not clear the cookie")
    else:
        age = cookie["max-age"]
        require(cookie.value and age.isdigit() and int(age) > 0, "missing or expired session")
    return cookie.value


def login(binary, env, directory):
    cert = directory / "cert.pem"
    key = directory / "key.pem"
    nonces = directory / "nonces"
    nonces.mkdir(mode=0o700)
    subprocess.run(["openssl", "req", "-new", "-x509", "-newkey", "rsa:2048", "-nodes",
                    "-days", "1", "-subj", "/CN=localhost", "-addext", f"subjectAltName=IP:{HOST}",
                    "-keyout", key, "-out", cert], check=True, capture_output=True, timeout=20)
    signing_key = secrets.token_bytes(32)
    env = dict(env, UWZ_SESSION_NONCE_DIR=str(nonces), UWZ_TLS_CERT=str(cert), UWZ_TLS_KEY=str(key),
               UWZ_JWT_KEY_HEX=signing_key.hex(), UWZ_SESSION_KEY_HEX=secrets.token_hex(32),
               UWZ_JWT_ISSUER="fixture", UWZ_JWT_AUDIENCE="catalog")
    provision = subprocess.run([*command(binary), "--provision-nonce"], env=env,
                               check=True, capture_output=True, timeout=10)
    subject = "private-" + secrets.token_hex(8)
    token = sign_token(signing_key, subject)
    tls = ssl.create_default_context(cafile=str(cert))
    with server(binary, env, tls) as (connect, output):
        request(connect(), "GET", "/session", 401)
        response, _ = request(connect(), "POST", "/login", 204, {"Authorization": b"Bearer " + token})
        issued = session_value(response)
        response, csrf = request(connect(), "GET", "/session", 200,
                                 {"Cookie": f"{SESSION_NAME}={issued}".encode()})
        refreshed = session_value(response)
        require(refreshed != issued, "session refresh reused the sealed cookie")
        require(csrf, "missing CSRF token")
        headers = {"Cookie": f"{SESSION_NAME}={refreshed}".encode()}
        request(connect(), "POST", "/logout", 401, headers)
        cleared, _ = request(connect(), "POST", "/logout", 204, {**headers, "X-CSRF-Token": csrf})
        session_value(cleared, cleared=True)
    logs = provision.stdout + provision.stderr + output
    for private in (token, subject.encode(), issued.encode(), refreshed.encode(), csrf,
                    env["UWZ_SESSION_KEY_HEX"].encode(), env["UWZ_JWT_KEY_HEX"].encode()):
        require(private not in logs, "authentication example exposed request or key data")
    print("HTTPS JWT login, session refresh, CSRF protection and logout passed")


def main():
    binaries = Path(sys.argv[1]).resolve()
    env = {k: v for k, v in os.environ.items() if not k.startswith("UWZ_")}
    sqlite_crud(binaries / "sql_sqlite", env)
    with tempfile.TemporaryDirectory(prefix="uwz-login-") as temp:
        login(binaries / "auth_routes", env, Path(temp))


if __name__ == "__main__":
    main()
