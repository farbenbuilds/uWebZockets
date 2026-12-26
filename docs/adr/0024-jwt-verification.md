# 0024. JWT verification and worker-local JWKS

- Status: Implemented on the 2.7.0 branch
- Date: 2026-12-26
- Release: 2.7.0

## Context

Applications verify signed bearer tokens from local keys or a rotating
issuer key set. A token can name a key. Trust in the issuer, algorithms
and network destination comes from the application.

## Decision

Enable `uz.jwt` with `-Djwt=true`. Require a nonempty allowlist and bind
each prepared key to one algorithm, following
[RFC 8725 section 3.1](https://www.rfc-editor.org/rfc/rfc8725.html#section-3.1).
Use Zig's standard verification routines for HS256, RS256/384/512,
ES256/384 and EdDSA with Ed25519. This keeps the existing fixed-size key
representation and caller-owned storage for all supported hashes and curves.
Match the algorithm and case-sensitive key ID before verification.
For an RSA JWK without `alg`, preserve the original RS256 binding.
EC keys require the corresponding P-256 or P-384 curve.

Verify the signature before interpreting claims. Require expiration by
default and let each application supply its clock, skew, required claims,
issuer and audience. Local and JWKS verification wipe `uz.jwt.Storage`
on error. A successful result borrows that storage until clear or reuse.
Clear the storage after consuming the claims and clear each owned
shared-secret key when retiring it.

For deferred work, `claims.keep(audiences, bytes)` copies registered
claims into separate caller-owned buffers. `uz.jwt.max_audiences` slices
and `uz.jwt.max_payload_bytes` bytes suffice for any verified set. A single
audience needs no slice slots. If either buffer is short, `CapacityExceeded`
leaves both untouched. Keep the buffers at stable addresses, then wipe
the bytes after use. Applications retaining custom fields must copy those
fields themselves.

## Consequences

Each JWKS cache uses two bounded snapshots. A background HTTPS request
connects to a configured numeric peer and verifies the configured authority.
An unknown key requests a rate-limited refresh. Failed refreshes leave the
current snapshot usable only until its original expiry. Verification never
waits for a network response.

[JWT tests](../../tests/app-test/jwt_tests.zig) use published and
independently signed vectors. [Client tests](../../tests/transport-test/client_tests.zig)
cover HTTPS key rotation and expiry. [Auth routes](../../examples/auth_routes.zig)
illustrate separate local and remote allowlists.
