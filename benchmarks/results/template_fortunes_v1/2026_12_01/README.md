# Fortunes response verification on 2026-12-01

The ReleaseSafe SQL HttpArena example at commit
`c8ecd3a4711ac80640bd9cdeeb00fb0dcd0a0fd7` served 26,154 bytes of HTML.
Two GET responses matched an independent document assembled from the seeded
PostgreSQL rows. HEAD returned the same Content-Length and an empty body.
A subsequent `/async-db` request returned the seven items in the requested
price range. The same checks passed with the 2.4.0 version metadata; that
rerun used commit `0a58d4a87d37e8f06e91d101a356a3de50df2f7a`, not only
`c8ecd3a`. The client verified all four requests used one TCP socket.

| Check | Result |
| --- | --- |
| GET status and media type | 200, `text/html; charset=utf-8` |
| HTML bytes | 26,154 |
| Rows | 201 data rows plus one header |
| Body SHA-256 | `4c9a7811c877b1cb5bf2bb020305afa34f0ddaadffa990ce6b19f011685f5f5d` |
| HttpArena Fortunes validator | 6 of 6 checks passed |

The independent comparison exported `id` and `message` from the seeded
database, added row zero, sorted by message bytes and then ID, and rendered a
fixed HTML layout with an independent entity encoder. The output was compared
as bytes, including the final newline. The upstream validator reported
26,153 bytes because shell command substitution trims the final newline.
Its six checks covered Content-Type, doctype, row count, injected row, escaping,
and response size.

## Inputs and replay

- Zig 0.16.0, `ReleaseSafe`, native Linux x86-64, one worker with eight
  database connections and a 64 KiB write queue per HTTP connection. The
  test used plaintext HTTP/1 and PostgreSQL over loopback.
- PostgreSQL 18.6 from
  `postgres@sha256:e3d24f6906d0760bf4da0dae872415391ededefad23fd471c47dc53b0ddf3c42`.
- Unmodified HttpArena PostgreSQL seed at
  `42feb9fe376932753cb5a24c90ac9831bad7af14`, SHA-256
  `f020c2c6851ea1c53cd1b90c94baadd5645b2fc3e4caed5b0daf71a61bff9e21`.
  [Seed source](https://github.com/MDA2AV/HttpArena/blob/42feb9fe376932753cb5a24c90ac9831bad7af14/data/pgdb-seed.sql)
- The Fortunes block of `scripts/validate.sh` from the same HttpArena commit
  ran against the local server. [Validator source](https://github.com/MDA2AV/HttpArena/blob/42feb9fe376932753cb5a24c90ac9831bad7af14/scripts/validate.sh)

Load the seed into PostgreSQL, set `DATABASE_URL` to that database, and run
the example.

```sh
DATABASE_MAX_CONN=8 UWZ_SQL_WORKERS=1 UWZ_HTTP_PORT=55425 \
    zig build sql_httparena -Dsql=true -Doptimize=ReleaseSafe
```

```sh
curl -fsS http://127.0.0.1:55425/fortunes | sha256sum
curl -fsSI http://127.0.0.1:55425/fortunes
zig build test-unit -Dsql=true -Dtest-filter='sql arena'
```

This run verifies local correctness. The official HttpArena adapter at the
pinned commit uses µWebZockets 1.8.0 and its profile list omits `fortunes`.
Upstream activation follows the maintainer's 2.4.0 release and an adapter
update.

## Upstream adapter preparation

The proposal applies to HttpArena commit
`42feb9fe376932753cb5a24c90ac9831bad7af14`. It imports the SDK's SQL HttpArena
example, shares each worker's pool across its two database routes, and adds
`fortunes` to the profile list. Database runs use the example's 64 KiB write
queue and the adapter's existing WebSocket limits. The official runner sets
`DATABASE_URL` for the database profiles. [Adapter patch](../../../httparena_fortunes_adapter.patch) · [Runner source](https://github.com/MDA2AV/HttpArena/blob/42feb9fe376932753cb5a24c90ac9831bad7af14/scripts/lib/framework.sh)

The patched adapter built with Zig 0.16.0 in native ReleaseFast and the
Dockerfile's static x86-64 musl ReleaseFast target. Both builds passed all
18 build steps with a path dependency archived from SDK commit
`0a58d4a87d37e8f06e91d101a356a3de50df2f7a`. Applying the recorded patch to
the clean upstream files reproduced all three tested adapter files.

The static executable ran on one logical CPU in an isolated Docker network
namespace with the same PostgreSQL seed. It passed the six Fortunes
validator checks and the byte-for-byte GET and HEAD checks. `/async-db`
returned seven items in range. The database-enabled adapter also served
the baseline route and echoed a 4,096-byte WebSocket message. A second run
without `DATABASE_URL` served baseline and pipeline and returned 404 for
`/fortunes`.

Patch SHA-256 is
`1ba51195a4131951e063220fb9525f3eaa3aa42c07412023d29cd296fd54e8ec`.
The static executable SHA-256 is
`67b752a8c95b61ead23831ad4d456732f3b177f8bade147efda64bac7323a560`.

The release pin in the upstream build manifest still needs the published
tag, full commit, and Zig package hash. Full upstream validation and
benchmark publication remain open.
