# Protobuf module contract

`uz.proto` is an optional Zig package module with a standard-library-only
implementation. Enable it with `-Dproto=true` on the package dependency and
import its `uz.proto` module. `-Dgrpc=true` also enables `uz.proto`. The gRPC
profile depends on protobuf and the core HTTP/2 API. Standalone protobuf
consumers depend only on `uz.proto`. The core library, transports, router,
JSON-RPC, WebSocket, QUIC, and C ABI carry no edge to either optional module.
See the [project wiki](https://github.com/farbenbuilds/uWebZockets/wiki) for
application guides.

## Message mappings

A message is a Zig struct with defaults and a public
`proto_fields: []const proto.FieldSpec` declaration. Each entry names a
protobuf field number, a Zig field, and a `proto.Kind`. Field numbers and Zig
members are checked at comptime. A oneof adds a branch name to each entry.
Fields are emitted in declaration order.

| Protobuf type | Zig field type | Kind |
| --- | --- | --- |
| `int32`, `int64` | `i32`, `i64` | `.int32`, `.int64` |
| `uint32`, `uint64` | `u32`, `u64` | `.uint32`, `.uint64` |
| `sint32`, `sint64` | `i32`, `i64` | `.sint32`, `.sint64` |
| `bool` | `bool` | `.boolean` |
| `enum` | `i32` or `enum(i32)` | `.enum_value` |
| `fixed32`, `fixed64` | `u32`, `u64` | `.fixed32`, `.fixed64` |
| `sfixed32`, `sfixed64` | `i32`, `i64` | `.sfixed32`, `.sfixed64` |
| `float`, `double` | `f32`, `f64` | `.float`, `.double` |
| `bytes`, `string` | `[]const u8` | `.bytes`, `.string` |
| Embedded message | A struct with its own `proto_fields` | `.message` |

Strings must contain valid UTF-8. Boolean values use nonzero wire values for
`true`. Closed enums skip unrecognized numerals. Use a non-exhaustive enum
or `i32` when the application needs to retain every numeral. Signed `int32`
values are sign-extended when encoded. The 32-bit varint fields consume the
low 32 bits on decode, matching protobuf integer widening behavior.

| Mode | Storage and presence |
| --- | --- |
| `.implicit` | Scalar. A value equal to the Zig default is omitted. Set defaults to match the schema shared with peers. |
| `.optional` | `?T` initialized to `null`. A present value is encoded even if it is zero or empty. Singular messages use this mode. |
| `.repeated` | `proto.repeated(T, capacity)` with a zero default length. Numeric repeats decode packed and expanded records and emit expanded records. |
| `.packed_repeated` | The same inline storage for numeric and boolean values. Decodes both forms and emits one packed record. |
| `.map` | Inline repeated storage of `.message` entries. Each entry declares an implicit `key` as field 1 and a `value` as field 2. Keys are integral, boolean, or string scalars. On decode, the last accepted entry for a key replaces its previous entry. |
| `.oneof` | One `?union(enum)` initialized to `null`. Each tag requires one mapping with its branch name and field number. |

Singular values use the last compatible record. Multiple occurrences of a
singular embedded message merge recursively. Repeating the active message
branch of a oneof merges its fields. Selecting a different branch replaces
the active branch. Unknown fields and known numbers with a different valid
wire type are skipped. A map entry containing an unrecognized closed enum
numeral is discarded before it can replace the value for an existing key. If
the value is absent, the entry uses its declared default. The raw `Decoder`
yields records in input order for callers that choose to inspect them.

## Ownership and limits

`decode(T, input, limits)` returns a value with byte and string slices borrowed
from `input`. The caller must preserve that input for the lifetime of the
result. `encode(T, &message, output, limits)` writes into caller storage and
returns its encoded prefix. Source byte and string slices must be disjoint
from `output`. A failed typed encode can modify the buffer. An individual raw
`Encoder.write` or `Decoder.next` leaves its cursor unchanged on failure.
The codec takes no allocator and owns no mutable global state.

Limits default to one MiB per message, one MiB per length-delimited field,
4,096 wire records across a typed message tree, 1,024 stored items per repeated
or map field, and 32 levels below the root. Each repeated field also has its
inline storage capacity as a limit. Unknown wire records count toward the
field budget. A packed field counts as one wire record and its retained
values count individually against the repeated limit. The root is at depth
zero. The codec caps message and individual field lengths at 2 GiB minus one
byte and caps typed nesting at 64. Bounds, malformed encodings, and short
storage return distinct members of `proto.Error`.

Deprecated groups, non-minimal varints, descriptors, pointer-backed recursive
schemas, dynamic schemas, `.proto` compilation, protobuf reflection, and proto3
JSON are outside this contract. Applications own their schemas. The codec
provides no bundled `Any`, `Struct`, or `Value` schema. `uz.proto` supplies wire
encoding for OTLP payloads through the same API used for application and gRPC
messages.

## Wire references

- [Protocol Buffers encoding guide](https://protobuf.dev/programming-guides/encoding/)
- [OpenTelemetry trace schema](https://github.com/open-telemetry/opentelemetry-proto/blob/main/opentelemetry/proto/trace/v1/trace.proto)
