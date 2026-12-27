# JSON Schema to OCaml yyjson codec generators

## Goal

Build generators that accept a machine-readable description of an exchange
JSON message and produce OCaml types plus direct `yyjson` decoders and
encoders.

Most venues publish prose documentation rather than complete schemas,
particularly for WebSocket messages. The input schema should therefore be
treated as maintained source code derived from venue documentation and
captured messages, not as an artifact that venues are expected to provide.

The generated decoder must use the direct `Yyjson` accessor API. It must not
decode through `Yyjson.view` or the generic `Json_encoding` representation.
The direct API avoids constructing an intermediate JSON tree and preserves
exact integers such as exchange sequence numbers, order IDs, and nanosecond
timestamps. See [`yyjson-audit.md`](yyjson-audit.md) for the binding's
correctness and performance constraints.

## Input language

Use JSON Schema Draft 2020-12 as the external format, but support a small,
explicit subset. Add `x-ocaml-*` annotations for OCaml types and wire-level
conversions that JSON Schema cannot express.

Using a standard format provides existing editors, validators, and familiar
vocabulary. Supporting only a constrained subset prevents this work from
turning into a complete JSON Schema validation implementation. The generator
must reject unsupported keywords rather than silently producing a parser that
enforces less than its source schema appears to promise.

OpenAPI 3.1 schemas can be accepted when they fall within the supported
subset, but arbitrary venue OpenAPI documents should not be an initial goal.
Such documents are frequently incomplete and seldom describe WebSocket
traffic accurately.

### Initial supported subset

- `type`: `object`, `array`, `string`, `integer`, `number`, `boolean`, and
  `null`
- `properties`
- `required`
- `additionalProperties`
- `$defs` and local `$ref`
- `items`
- `prefixItems` for positional arrays
- `const`
- `enum`
- `oneOf` with an explicit discriminator. Every branch must be a local
  `$ref` into `$defs`, and every referenced entry must be an object carrying
  a `const` at the discriminating member: the case's generated constructor
  and type are named after the `$defs` entry, and its wire tag is read from
  that `const`. An inline branch would leave the generator inventing both,
  so it is refused.
- `oneOf` without a discriminator, of exactly one object and one array: the
  value's JSON type selects the branch (`Object_or_array` in the IR). A
  branch may be a `$ref`. Bybit's `data` is an object on some topics and an
  array on others. Only `gen-meta` reads it; `gen` and `gen-encoder` refuse
  it, as nothing has needed a decoder for it yet.
- Nullable values expressed as a union with `null`

### OCaml extensions

| Extension | Purpose |
|---|---|
| `x-ocaml-name` | Override an invalid or undesirable OCaml field name |
| `x-ocaml-type-name` | Give a generated type a stable name |
| `x-ocaml-repr` | Select `int`, `int64`, `float`, or raw JSON representation |
| `x-ocaml-type` | Use an existing domain type |
| `x-ocaml-converter` | Apply a named timestamp, decimal, or enum conversion |
| `x-ocaml-discriminator` | Identify the field used to select a union case |
| `x-ocaml-default` | Define the behavior of a missing field |
| `x-ocaml-capture-raw` | Preserve a serialized JSON subtree |

The first implementation should use a closed registry of converters rather
than embedding arbitrary OCaml expressions in schemas. A closed registry
makes schemas portable and lets the generator type-check converter input and
output shapes.

### Example schema

The following schema covers the important shapes in a Binance depth update:
a tagged object, exact integer timestamps and sequence numbers, renamed
fields, arrays, and positional tuples.

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "binance/depth-update",
  "title": "DepthUpdate",
  "type": "object",
  "additionalProperties": true,
  "required": ["e", "E", "s", "U", "u", "b", "a"],
  "properties": {
    "e": {
      "const": "depthUpdate",
      "x-ocaml-name": "event"
    },
    "E": {
      "type": "integer",
      "x-ocaml-name": "event_time",
      "x-ocaml-type": "Time_ns.t",
      "x-ocaml-converter": "unix_ms"
    },
    "s": {
      "type": "string",
      "x-ocaml-name": "symbol"
    },
    "U": {
      "type": "integer",
      "x-ocaml-name": "first_update_id",
      "x-ocaml-repr": "int64"
    },
    "u": {
      "type": "integer",
      "x-ocaml-name": "last_update_id",
      "x-ocaml-repr": "int64"
    },
    "pu": {
      "type": "integer",
      "x-ocaml-name": "previous_update_id",
      "x-ocaml-repr": "int64"
    },
    "b": {
      "type": "array",
      "items": { "$ref": "#/$defs/level" },
      "x-ocaml-name": "bids"
    },
    "a": {
      "type": "array",
      "items": { "$ref": "#/$defs/level" },
      "x-ocaml-name": "asks"
    }
  },
  "$defs": {
    "level": {
      "type": "array",
      "prefixItems": [
        {
          "type": "string",
          "x-ocaml-type": "Bigdecimal.t",
          "x-ocaml-converter": "bigdecimal"
        },
        {
          "type": "string",
          "x-ocaml-type": "Bigdecimal.t",
          "x-ocaml-converter": "bigdecimal"
        }
      ],
      "items": false,
      "x-ocaml-type-name": "level"
    }
  }
}
```

## Missing fields and null values

The schema compiler must model field presence and nullability separately.

| Wire contract | Suggested OCaml representation |
|---|---|
| Required and non-null | `'a` |
| Optional and non-null | `'a option` |
| Required and nullable | `'a option` |
| Optional and nullable, distinction irrelevant | `'a option` |
| Optional and nullable, distinction significant | A three-state presence type |

A three-state representation can distinguish `Missing`, `Null`, and
`Value of 'a`. The schema should require an explicit annotation when that
distinction affects domain behavior.

## Compiler architecture

Use a conventional compiler pipeline:

```text
JSON Schema
    |
    v
schema parsing and validation
    |
    v
normalized intermediate representation
    |
    +-- OCaml type generation
    +-- direct yyjson decoder generation
    +-- fixture and schema test generation
```

The normalized intermediate representation is the main design boundary. It
should resolve references, requiredness, nullability, OCaml names, and custom
annotations before code generation. A backend should not interpret raw JSON
Schema keywords.

The decoder and encoder are separate backends over this IR. `jsondec_gen gen`
emits an immutable-document decoder; `jsondec_gen gen-encoder` emits a mutable
document encoder. Keeping them separate lets a venue use an outbound-only
schema without pretending that it accepts the same shape inbound.

A starting point for the representation is:

```ocaml
type scalar =
  | String
  | Int
  | Int64
  | Float
  | Bool
  | Decimal_string
  | Unix_ms

type shape =
  | Scalar of scalar
  | Object of field list
  | Array of shape
  | Tuple of shape list
  | Option of shape
  | Union of discriminator
  | Ref of string
  | Raw
```

The real representation should attach source locations and schema paths to
every node so generator errors can identify the offending input precisely.

## Metadata projections (`gen-meta`)

A worker that only forwards a message to Kafka needs a few values from it: the
stream it belongs to, and the venue's timestamp. It does not need the payload.
A full decoder still parses the whole message, and on OKX that parse was about
13% of a worker's CPU.

`jsondec_gen gen-meta SCHEMA.json PROJECTION.json` emits a reader for just
those values. The wire schema stays as it is, because the IR describes the
wire only. The selection lives beside it, in a projection file:

```json
{
  "name": "okx_data_meta",
  "reject_if_present": ["event"],
  "fields": [
    { "name": "channel", "path": ["arg", "channel"] },
    { "name": "inst_id", "path": ["arg", "instId"] },
    { "name": "ts_ms", "path": ["data", "*", "ts"], "read": "digits", "reduce": "min" }
  ]
}
```

- A path lists member names, with `*` for an array's elements.
- `read` is `string` (the default), `digits` (a string of decimal digits,
  read as an `int`) or `int` (a JSON integer).
- A path that crosses an array needs a `reduce`: `min`, `max`, `first` or
  `last`. Strings take only `first` or `last`.
- `reject_if_present` lists root members whose presence means the message is
  something else. For OKX, `event` marks the acknowledgements and errors that
  share the connection.
- Through an object-or-array member, a member name takes the object branch
  and `*` the array's elements, and one projection may read both: Bybit's
  (the Bybit envelope metadata schema) reads a
  book's `data.s` and a trade batch's `data.*.s`. Fields under either branch
  are optional, and a value of the branch with nothing projected is stepped
  over.

The projection is checked against the IR. A path to an undeclared member, a
read that does not fit the leaf's type, or a missing or superfluous reduce is
refused, naming the field. A result field is an `option` unless every member on
its path is required and the path crosses no array.

The output is one C++ function per message, built on simdjson's On-Demand API,
and an OCaml record with its `external`. The reader walks only the objects on
the paths. It visits each member once, first occurrence winning, and steps over
everything else through simdjson's structural index. It returns `None`
whenever it cannot vouch for its answer, and the caller falls back to the
full decoder. That happens on:

- malformed JSON;
- a rejected member present;
- a required member absent;
- a projected value of the wrong type;
- anything after the document.

Values off the paths are not validated.

The backend emits C++, not OCaml over a simdjson binding, because of
measurement. A simdjson On-Demand binding offers allocation-free calls,
but an OKX message takes about 33 of them at about 5 ns each. On small
messages that erased the gain. One generated call per message keeps it: on
captured OKX messages, weighted by live rates, the generated reader costs
0.47× what yyjson does.

The consumer links `libsimdjson` (≥ 4) and compiles the C++ with
`-std=c++17`.

`gen-meta -c` emits the same reader in C over yyjson, for a consumer that does
not want simdjson: same record, same `external`, same reasons to return `None`,
to which it adds malformed JSON off the paths, since yyjson parses the whole
message. On captured OKX and Bybit frames (2026-12-27) it costs the same as the
C++ one on trades and tickers, and 40% to 90% more on order books, whose levels
simdjson steps over; over everything captured, 1.5× on OKX and 1.1 to 1.2× on
Bybit. No venue uses it yet.

## Decoder runtime

Keep generated code small by putting document traversal, error construction,
and `yyjson` binding details in a handwritten runtime library. It should
provide operations resembling:

```ocaml
val required_member : Yyjson.value -> string -> (Yyjson.value, error) result
val optional_member : Yyjson.value -> string -> (Yyjson.value option, error) result
val string : Yyjson.value -> (string, error) result
val int64 : Yyjson.value -> (int64, error) result
val float : Yyjson.value -> (float, error) result
val bool : Yyjson.value -> (bool, error) result
val array : (Yyjson.value -> ('a, error) result) -> Yyjson.value -> ('a array, error) result
```

Two binding facilities exist specifically for generated decoders and the
runtime should be built on them rather than on `obj_get`/`array_values`:

- `Yyjson.obj_cursor`/`cursor_get` read an object's members with a cursor
  that resumes where the previous lookup stopped. A generated decoder knows
  its field order at compile time, so reading a record becomes one pass over
  the object instead of one search per field. `required_member` and
  `optional_member` should therefore take a cursor, not a `Yyjson.value`, and
  a generated record decoder should open one cursor per object.
- `Yyjson.arr_fold` and `arr_length` step an array in place, so the `array`
  combinator can size its result up front and fill it without the
  intermediate `value array` that `array_values` builds.

Errors should carry a JSON path, expected shape, and actual yyjson type. Array
errors should include the failing index. Union errors should report the
discriminator or failed alternatives without retaining values borrowed from a
freed document.

Generated decoders should be direct and unsurprising. Beneath the root they
return values and raise `Jsonx.Dec.Refused`, which each `req`, `opt` and array
position extends with its member or index as it passes; an `Ok` on every
field would be an allocation on the path that runs for every message. The
root turns the refusal into a result once:

```ocaml
let decode value =
  let c = Jsonx.Dec.cursor value in
  let () = Jsonx.Dec.req c "e" (Jsonx.Dec.const_string "depthUpdate") in
  let event_time = Jsonx.Dec.req c "E" Jsonx.Dec.int64 in
  let symbol = Jsonx.Dec.req c "s" Jsonx.Dec.string in
  (* Remaining fields omitted. *)
  ({ event_time; symbol } : t)
;;

let of_yyjson value = Jsonx.Dec.run decode value
let of_string payload = Jsonx.Dec.of_string decode payload
```

A decimal is `Jsonx.Dec.Decimal.t`: an immediate int when its mantissa and
exponent fit one, boxed otherwise, so reading a price or a size allocates
nothing in the common case and loses nothing in the rare one.

The public generated module should expose both a document-owning entry point
and a composable value decoder:

```ocaml
val of_string : string -> (t, Decode_error.t) result
val of_yyjson : Yyjson.value -> (t, Decode_error.t) result
```

`of_string` must free the yyjson document on every success and failure path,
using `Exn.protect` or an equivalent bracket. Returned values and errors must
not borrow memory from the document after that boundary.

Exact integers must use `Yyjson.int64_value`, and must never pass through a
float representation. `int64_value` itself rejects an unsigned value above
`Int64.max_int` rather than wrapping it to a negative number, so the runtime
has a real choice for those: reject them, or read the bit pattern with
`Yyjson.uint64_value` and carry an explicit unsigned representation. Decide
this per schema through `x-ocaml-repr`, not globally.

## Encoder runtime

Generated encoders build values directly in a `Yyjson.Mutable` arena and
serialize that document. They do not construct a generic Yojson or
`Json_encoding` tree. The handwritten `jsonenc` runtime owns the arena and
frees it on both the success and exception paths; generated code only creates
values and attaches them to their parent object or array.

The encoder supports strings, booleans, `int`, signed and unsigned 64-bit
integers, floats, exact decimal strings, objects, arrays, tuples, enums,
references, nullable values, and discriminated unions. `timestamp` is refused
for encoding because its decoder deliberately accepts several epoch units and
there is no unambiguous inverse. An outbound schema must state the actual wire
integer representation instead.

The first production users are market-data workers for OKX and Binance. Their outbound
schemas live beside their WebSocket implementations; generated output is
compared byte-for-byte with the existing `Json_encoding` encoders across the
subscription request shapes. The old encodings remain compatibility oracles
and serve request kinds that have not migrated.

On the existing 1,000-subscription OKX benchmark, the generated encoder emits
the same 55,027-byte frame in 0.15 ms with 0.168 MiB of OCaml minor allocation,
versus 0.34 ms and 1.009 MiB through `EncodingYJ`. The handwritten mutable
yyjson version remains faster at 0.08 ms because it consumes `Sub.t` directly;
the generated path currently allocates a small schema record per argument.

For a 150-stream Binance subscription request, the generated encoder emits the
same 3,491 bytes in 6.73 us with 6.14 KiB of OCaml minor allocation, versus
9.97 us and 30.18 KiB through `EncodingYJ`.

## Schema authoring from venue documentation

Use the following workflow when a venue does not publish a schema:

1. Transcribe the documented fields into the supported schema subset.
2. Add representative captured production frames as fixtures.
3. Use inference from captures only to propose schema changes for review.
4. Record documented and observed deviations next to the schema.
5. Run every fixture through the generated parser in CI.
6. Periodically test recent captured frames to detect protocol drift.

Sample inference cannot reliably determine:

- Whether a field is genuinely optional
- Whether an observed integer may eventually exceed OCaml `int` or the exact
  float range
- Whether `0`, an empty string, `null`, and absence are equivalent
- Whether a decimal is always encoded as a JSON string
- Whether an observed enumeration is closed
- Whether an array is a homogeneous list or a positional tuple

Those decisions require review and should be explicit in the checked-in
schema.

## First target

Begin with one small, high-volume Binance message such as `trade`,
`bookTicker`, or a depth update. These messages exercise the core features
without requiring a complete venue schema:

- Tagged variants
- Required and optional fields
- Exact timestamps and sequence numbers
- Decimal values represented as strings
- Arrays of price and quantity tuples
- Ignored unknown fields

The existing handwritten direct parser in
Binance stream parser can serve as the behavioral and performance
baseline.

## Delivery sequence

### Decoder runtime and error model

- Implement typed direct accessors over `Yyjson.value`.
- Track object fields and array indexes in errors.
- Guarantee document cleanup and owned return values.
- Test integer boundaries and binding-specific failure modes first.

### Scalar objects

- Parse the supported schema subset into the normalized representation.
- Generate records containing required and optional scalar fields.
- Generate `.ml` and `.mli` files with stable formatting.
- Compare one generated Binance decoder with the handwritten implementation.

### Collections and references

- Add homogeneous arrays and positional tuples.
- Add `$defs`, local `$ref`, and named nested types.
- Detect reference cycles and either reject them or generate explicitly
  recursive OCaml types.

### Message unions

- Add constant fields, enums, and discriminated `oneOf` unions.
- Generate WebSocket envelope and event variants.
- Define deterministic behavior for absent or unknown discriminators.

### Domain conversions and raw capture

- Add the closed converter registry for timestamps and decimal strings.
- Add raw-subtree capture where workers must re-emit exchange JSON.
- Ensure typed projections never determine bytes that are meant to remain
  verbatim.

### Schema assistance

- Add tooling that proposes schemas from a corpus of captured frames.
- Require review for inferred requiredness, integer width, nullability,
  enumerations, and tuple shapes.
- Report observed schema drift without silently widening the checked-in
  contract.

## Verification

Use several complementary test layers:

- Golden tests for generated `.ml` and `.mli` output
- Positive fixtures copied from documentation and production captures
- Negative fixtures for missing fields, wrong types, invalid tuple lengths,
  unknown discriminators, and invalid conversions
- Boundary tests around `2^53`, OCaml's integer range, `Int64.min_int`, and
  `Int64.max_int`
- Embedded-NUL and escaped Unicode string tests
- Property tests comparing accepted values with the supported schema
  semantics
- Benchmarks against the existing handwritten direct yyjson decoder
- Allocation and document-lifetime tests on both successful and failed parses

The generated decoder should approach the handwritten direct decoder in
throughput and allocation behavior. A meaningful regression against that
baseline should be treated as a design problem in the runtime or generated
code, not accepted as an unavoidable cost of generation.

## Decisions to defer

The initial implementation should not attempt:

- Complete JSON Schema validation semantics
- Remote `$ref` resolution
- Arbitrary OpenAPI document ingestion
- Automatic trust of schemas inferred from samples
- Encoder generation
- Zero-copy OCaml strings tied to yyjson document lifetime
- General untagged union backtracking

These can be evaluated after one generated venue parser is correct, readable,
and competitive with its handwritten equivalent.

## Central design decision

JSON Schema is the interchange and authoring language. The normalized
intermediate representation is the parser generator's actual language. This
separation allows venue schemas to remain conventional while keeping the
runtime and code generator small, predictable, and tailored to direct yyjson
decoding.
