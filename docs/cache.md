# Worker-local memory cache

Enable `-Dcache=true` on a native build or pass `.cache = true` to
`b.dependency`. The Zig API is `uz.memory_cache`. The existing `uz.cache`
HTTP validators, including `etag`, remain available in every configuration.
[ADR 0022](adr/0022-memory-cache.md) records the storage and eviction decisions.

## Cache a response fragment

```zig
const std = @import("std");
const uz = @import("uWebZockets");

const Fragments = uz.memory_cache.cache([]const u8, .{
    .capacity = 32,
    .max_key_bytes = 48,
    .blocks = 128,
    .block_bytes = 64,
});

pub fn main() !void {
    var store: Fragments = undefined;
    try store.init(.{ .default_ttl_ms = 500 });
    defer store.deinit();

    const key = uz.memory_cache.Key{ .bytes = "public:home:en" };
    try store.put(key, "<p>Welcome</p>", .default, 100);
    var output: [128]u8 = undefined;
    const body = try store.get(key, &output, 599) orelse return error.Missing;
    if (!std.mem.eql(u8, body, "<p>Welcome</p>")) return error.WrongBody;
    if (try store.get(key, &output, 600) != null) return error.Stale;
}
```

Times in this example are simulated monotonic milliseconds. Run the
[fragment example](../examples/cache_fragments.zig) to see how to render on
a miss and generate an ETag. The [session example](../examples/cache_sessions.zig)
opens a sealed cookie before looking up display preferences by session ID.
It rejects an expired cookie even when the preferences are still live.
The [reservation example](../examples/cache_idempotency.zig) caches an
immutable SQLite receipt in one slot. A unique `(account_id, request_id)`
constraint protects the insert on a miss. Reject zero seats before probing
the cache. A valid retry must match the saved seat count. Expiry or eviction
costs a lookup, never a second reservation.
Authorize the account on every attempt. This example uses `:memory:` and
loses the authoritative rows when the connection closes. For multiple
workers or restarts, use a durable store shared by all writers.

```sh
zig build cache_fragments -Dcache=true
zig build cache_sessions -Dcache=true -Dsessions=true
zig build cache_idempotency -Dcache=true -Dsql=true -Dsqlite=true
zig build test-unit -Dcache=true -Dtrace=true -Dtest-filter='memory cache:'
zig build cache-allocations -Dcache=true -Dtrace=true
sh scripts/check_cache_feature_gates.sh
```

## Choose the storage at compile time

- `cache(Value, limits)` returns a type containing the table, keys and all
  payload storage. Reserve `@sizeOf(Store)` per worker. Use caller-owned
  startup storage for large instances to avoid exhausting a worker's stack.
  No cache operation allocates on the heap.
- `capacity` is the positive number of slots. Keys are tagged `.integer`
  (`u64`) or `.bytes` (arbitrary bytes, including empty). A byte key and an
  integer with the same representation are distinct. `put` copies keys.
  A byte key over `max_key_bytes` (default 64) returns `KeyTooLarge`.
  Each slot reserves at least eight key bytes for integers.
- For a fixed record, use e.g. `cache(u32, .{ .capacity = 256 })` and
  `try store.get(.{ .integer = id }, now_ms)`. A hit returns a copy by
  value. Fixed values must be nonempty and recursively pointer-free.
  Nested pointers, strings and slices fail at compile time. Use fixed arrays
  for inline data. Do not encode borrowed addresses as integers.
- Only the exact value type `[]const u8` enables the block arena. `blocks`
  defaults to `capacity` and `block_bytes` to 64. Both must be positive.
  Byte values are copied on write. Each consumes whole blocks rounded up
  from its length, zero for an empty slice. The payload budget is
  `blocks * block_bytes`, separate from the table and block links.
  `ValueTooLarge` leaves any previous entry intact. On a hit `get` copies
  into the caller's destination and returns its written prefix. A short
  destination returns `BufferTooSmall` without a partial write or a hit.
  No pointer into the cache escapes.

## Use one owner and one clock

Initialize a fresh instance in place with `try store.init(config)`.
Keep one per event loop. Do not copy a live cache, pass it between threads
or call it concurrently. For application-controlled keys, the default hash
seed is deterministic. For untrusted input choose a fresh `hash_seed` per
worker at startup and bound the set of admissible keys.

For a standalone instance, call `store.deinit()` before releasing or reusing
the storage. To use the worker lifecycle, call `try app.provide(store.hooks())`
before binding. Keep the instance, `service_name` and any diagnostics alive
at stable addresses through App deinitialization. Give each registered
cache a unique name. The cache remains usable during drain. Stop clears
entries and subsequent lookups and writes fail with `Stopped`.

Pass monotonic `now_ms` from the same clock to each operation. The TTL runs
from the last successful write, including replacements. `.default` uses
`default_ttl_ms` (null means no expiry), `.forever` overrides a finite
default, and `.{ .after_ms = n }` overrides it for one entry. A zero
duration returns `InvalidTtl`. An entry expires when elapsed time reaches
its lifetime. Reads leave the deadline unchanged.

`get` returns null on a miss. `contains` and `remove` return whether the
entry was live. All three reclaim an expired matching entry. Schedule
`sweep(now_ms, budget)` on the owner to reclaim cold entries. Each call
advances a cursor by at most `min(budget, capacity)` slots, including
holes, and returns the number expired. There is no background thread.
`clear()` removes every entry and retains lifetime counters.

## Predict eviction and cost

The probe window starts at the seeded hash modulo capacity and wraps around
the table. A lookup inspects at most `min(max_probes, capacity)` slots
(`max_probes` defaults to 16). Full key comparison resolves hash collisions.
An insertion checks for an existing key across holes before using the first
free or expired slot. A full window can force eviction even when slots
elsewhere are free.

CLOCK gives a successful `get` a second chance. Writes start cold.
In a full window the scan starts at the clock hand if it lies in that window,
otherwise at the home slot. It clears reference bits until the first cold
slot. If every candidate was hot, the first candidate loses. The hand moves
to the slot after the victim. Under additional byte pressure the cache first
reclaims expired entries, then runs CLOCK over the entire table, skipping
empty values, until the new payload fits. One write may evict several entries.

Budget for hashing and comparing keys, copying payloads and wiping retired
storage. Table work is bounded by the probe window for ordinary operations.
Byte pressure can require a full expiry scan and up to two CLOCK passes.
`stats(now_ms)` and `clear()` also walk the table. Retiring a byte value
touches all of its blocks.

## Observe the cache

`stats(now_ms)` reclaims expired entries and returns an exact snapshot.
`entries` counts live entries. `bytes` counts logical value bytes
(`@sizeOf(Value)` per record or unrounded slice lengths), excluding keys
and bookkeeping. `oldest_age_ms` is the age since the oldest live write,
zero when empty. Lifetime counters saturate at the maximum `u64`.

Only successful `get` calls count toward `hits` or `misses`. An expired
lookup records a miss and an expiration. `evictions` counts live victims
of pressure and `expirations` counts reclaimed expired entries. Explicit
removals and replacements of live keys count as neither.

Pass `.diagnostics = .{ .metrics = registry }` to bind [worker metrics](metrics.md).
With `-Dtrace=true`, bind a [worker tracer](tracing.md) in `diagnostics.tracer`
and supply `.trace_io = io` or initialization returns `MissingTraceClock`.
Leave `diagnostics.parent` null. The cache outlives individual requests
and rejects a borrowed parent with `UnexpectedTraceParent`.
Each hit, miss or eviction emits a zero-duration outcome span with a Unix
timestamp. Only tracing needs a clock read. Keys and values are never logged
or used as labels or span attributes.

## When not to use this

Workers do not share entries or invalidations. Restarts lose all contents.
Use a shared authoritative service or database for distributed limits,
revocation, idempotency guarantees or anything that must survive a restart.
Keep authentication and authorization checks independent of cache hits.
Include tenant, permissions and representation in a key when content varies.

The cache wipes its stored key bytes and fixed payload or full byte blocks
when it retires an entry. Expiration alone does not wipe an untouched entry
until an operation reclaims it. Callers own their input, output and other
copies. This API cannot guarantee erasure of compiler temporaries or memory
left after a crash.
