# 0023. Sealed sessions and shared revocation

- Status: Implemented on the 2.7.0 branch
- Date: 2026-12-26
- Release: 2.7.0

## Context

Browser sessions need confidential application data and per-session CSRF
tokens. The existing signed-cookie helper leaves the value readable. Most
routes can verify sessions locally, while some require logout to take effect
on every worker immediately.

## Decision

Enable `uz.sessions` with `-Dsessions=true`. Each worker owns a keyring.
Login and privilege changes generate a fresh identity and CSRF secret.
Refresh preserves both and advances the idle deadline within the original
absolute lifetime. The request handle stays on its worker and is absent
from cloned requests.

Bind the cookie name and application audience to the AES-256-GCM envelope.
For [nonce uniqueness](https://www.rfc-editor.org/rfc/rfc5116.html#section-3.1),
each issuer reserves a durable 64-bit epoch for the active key and uses a
32-bit counter within it. All issuers sharing that key must coordinate
reservations. Exhaustion stops issuance. If the epoch registry is lost or
rolled back, provision a fresh key. Previous keys can verify until retirement.

Keep the application payload opaque up to 512 bytes. `uz.sessions.json`
optionally maps a flat Zig record to a JSON object with up to 16 scalar
fields. Strings returned by `decode` borrow its scratch. Clear the encode
buffer, decode storage and opened session after their last use.

## Consequences

Stateless logout clears the browser cookie. A copied cookie remains usable
until expiry or key retirement. Routes requiring immediate revocation
enable `-Dsql=true` and consult the PostgreSQL adapter on each admission.
This adds a database operation and makes admission depend on the store.

`RouteAction.refresh` accepts a session-bound CSRF token. The operation
retains the authenticated session in its own slot while PostgreSQL looks
up the existing identity. Only successful admission permits the worker to
recheck expiry and seal a fresh cookie. The database row and its absolute
deadline stay unchanged. Failed admission, revocation visible to the lookup,
or expiry while waiting yields no cookie. A logout that commits after the
lookup can race the response. The refreshed cookie carries the same identity,
so the next authoritative check rejects it after logout.

[Session tests](../../tests/app-test/sessions_tests.zig) cover rotation,
expiry, payload bounds and nonce reservation.
[PostgreSQL tests](../../tests/sql-test/session_postgres_tests.zig) cover
cross-worker logout, restart, simultaneous updates and delayed idle refresh.
