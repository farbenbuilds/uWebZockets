# lsquic 4.12.1 integration candidate

An independent HTTP/3 peer received application close code zero after a complete
HTTP 200 response. The same request on the 2.5.0 dependency produced transport
error 1. The 4.12.1 source also passed the application's existing
cross-implementation gate on x86_64 Linux with Zig 0.17.0 in `safe` mode.

| Source | Commit |
| --- | --- |
| µWebZockets development base | `bc1bfc499fcb7966f19915c949507e26081a6b8e` |
| 2.5.0 lsquic dependency | `e09014948172e96666c9f7a450bfcdfde834d7bb` |
| Upstream and maintained fork `master` | `09c914f499f7e926ae06276e3b0785cc4bb5a37c` |
| LSQ-029 peer regression | `b9a13f98da5ff94b1e477cbd71dd921e13c0cea9` |
| Local two-parent integration merge | `97c597273dfa54f1fdb24aa6687097da986169fc` |
| Tested integration tree | `7af44ecba389db3bab20013f67b585a91e1453f2` |
| Pending application source-list change | `96bf40ec90f002a5846b0544b6f19ec983518bd0` |

## Source review

Separate live reads of the upstream and maintained mirrors returned the same
commit on December 3, 2026. The full merge brings in all 21 upstream commits
since the common 4.10.2 base, `a9616720af78b9aab895145c1792d5305c480ae8`.
The upstream range changes congestion controllers, send accounting, ACK
handling, HTTP/3 stream processing, path ownership and the QUIC v2 TLS
transport parameter. The native build replaces `lsquic_adaptive_cc.c` with
`lsquic_bbr3.c`. The application's existing policy still selects BBRv1.
Upstream also changes its example/test builds and documentation. The range
preserves the upstream workflow files, license files, submodule gitlinks and
binary inventory. [Upstream comparison](https://github.com/litespeedtech/lsquic/compare/a9616720af78b9aab895145c1792d5305c480ae8...09c914f499f7e926ae06276e3b0785cc4bb5a37c)

The merge retains LSQ-001's stream-local QPACK changes with the identical
stable patch ID `f5c2ee76157b6ea6b5feda7fd2f239bda1636c95`, LSQ-002's generated
table blob `b230b1923dcd168500b0508ba280b7d7e0c1f1a6`, and LSQ-023's hardened
HPACK gitlink `fda48e02491d865cce00612be8cc10c2622b8e55`. Upstream supplies the
LSQ-024 through LSQ-028 behavior for QPACK-blocked reads, compact receive
history, connection destruction, validated paths, probe credit and cached
packets. The five conflict resolutions use those upstream implementations.
The only additional differences from the upstream tree are the peer and its
test-server mode. [Fork ledger](../../../../docs/dependency_forks.md)

## Peer and downstream checks

The fork test server's `-J app-zero` mode explicitly requests application
code zero after serving a valid GET. It uses lsquic's internal
`ci_abort_error` entry point because the public `lsquic_conn_close` requests
a transport close. The normal QUIC engine constructs, encrypts and sends the
frame. Aioquic 1.3.0 checks the completed response body and the received
frame type, error code and reason. [Upstream close fix](https://github.com/litespeedtech/lsquic/commit/413ca7c1acb443b0f9f7aa28611ca723c6738844)

| Check | Result |
| --- | --- |
| 2.5.0 explicit close | Transport close, triggering frame 0, code 1, reason `connection error`. Regression failed. |
| 4.12.1 explicit close | Application close, no triggering frame, code 0, reason `interop application close`. Regression passed. |
| Native application build | 48/48 build steps passed. The old source list failed on the removed Adaptive CC translation unit. |
| Application congestion policy | 53/53 build steps and 1/1 filtered test passed. |
| Stock HTTP/3 gate | curl 8.21.0, ngtcp2 1.22.1, nghttp3 1.15.0 and aioquic 1.3.0 passed. All 1,024 sustained requests completed. All 300 soak requests were rejected as expected, and healthy sibling and fresh-connection requests completed. |
| Stock 100 MiB upload | The peer received the exact byte count. Server RSS grew 128 KiB against the 65,536 KiB limit. |

To replay the peer check, build the fork's `http_server`, put the three bytes
`ok\n` in a document root as `probe.txt`, and use a localhost certificate with
the `localhost` DNS subject alternative name. Run the first command from the
fork checkout in one terminal and the second in another. The certificate and
key belong outside the document root.

```sh
http_server -s 127.0.0.1:18443 -c "localhost,$cert,$key" -r "$docroot" -J app-zero
python3 tests/test_app_close_zero.py --port 18443 --cert "$cert"
```

The downstream gate used the stock `scripts/http3_compliance/run.sh`, the
locked clients and the `http3_server` built with the proposed dependency.
Both peer checks ran in loopback-only namespaces.

## Publication and retained artifacts

The maintained `uwz/main` ref resolved to
`85bd081c9103c077a7cc98271d09334d0f1043d4`. The release owner and build/vendor
maintainer can adopt the full reviewed sync when that protected branch
contains the candidate and reviewed merge. At adoption, regenerate all four
dependency views and the ledger together using the published commit and
hashes, apply the native source list in the same change, and rerun the
empty-cache and HTTP/3 gates. [Pinning rules](../../../../docs/dependency_forks.md)

The development machine retains these files under
`../uwz-2.5.5-evidence/lsquic/` relative to the repository root. The fork
bundle reconstructs the entire history and passed a fresh clone and
connectivity check. The application bundle applies over the development
base listed above.

| Local file | SHA-256 |
| --- | --- |
| `lsquic-4.12.1.bundle` | `1b512539f593430e77088809f9638a635f488b016a84fc2854b03d07bb569fe7` |
| `app-lsquic-sources.bundle` | `745e3c43acf68c81aad1b5326527a1c9a0169a6d40afad2ff673e38950d87328` |
| `m6-evidence.tar.gz` | `501dc2528d209563639407adbefbdc68bbb011592939e71a4c83b300e4ae424f` |
