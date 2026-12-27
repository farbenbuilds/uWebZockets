# 0022. Bounded memory cache per worker

Implemented in the 2.12.0 candidate on 2026-12-27.

## Context

A worker can reuse small records and rendered fragments without a network
round trip. Requests supply short-lived buffers. Retaining a caller's slice
across requests would tie cache lifetime to request storage. Allowing a hash
table to resize or a payload pool to grow would also make the worker memory
budget depend on traffic.

## Decision

Expose [`uz.memory_cache`](../cache.md) under `-Dcache=true` in native Zig
builds. Keep `uz.cache` for HTTP validators. Each worker owns its table,
key bytes, payloads, counters and cursors. The caller supplies storage and
monotonic time. Optional service hooks retain access during drain and release
entries on stop.

Use full tagged key comparison and a bounded linear probe window. Store
fixed values inline and reject pointers recursively at compile time.
Specialize `[]const u8` for copies into a fixed pool of equal-sized blocks.
Block chains allow noncontiguous free space to satisfy a write. Return
bytes through caller storage so eviction never invalidates a previous read.

Give successful reads a second chance with CLOCK. Start writes cold.
For slot pressure choose a victim in the probe window. For byte pressure
reclaim expired entries first, then choose nonempty victims globally.
This avoids maintaining an exact LRU list on every hit. Apply TTL from the
last write, reclaim lazily or in bounded sweeps, and wipe retired key and
payload storage. Report aggregate outcomes without recording application data.

## Consequences

A hot collision window can evict live entries despite free slots elsewhere.
Blocks trade some unused tail space for constant-time allocation per block.
Size the cache for every worker. A large write can scan the whole table and
retire multiple values. Exact statistics also require a full scan.

Workers can return different answers for the same key and lose all entries
on restart. Applications must keep persistent state, authorization decisions
and cross-worker coordination in an authoritative store.
