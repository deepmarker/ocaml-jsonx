# `jsondec_gen gen-dbn`: DBN records from a wire schema

Status: built 2026-10-02 for the `trade`, `book` and `quote` record kinds
(`jsondec_gen gen-dbn`), with mappings for Bybit and OKX; the OCaml side and the
worker integration are not. The hand-written emitters it generalises exist
(for OKX and for Bybit) and are byte-checked against it.

## Why

Converting a venue's frames to DBN by hand puts the venue's wire format in
three places that must agree and that nobody compares with the venue's documentation: the OCaml decoder,
the metadata projection the worker reads, and the DBN converter. Running real
frames through the hand-written code found four disagreements with the wire in
a week: OKX `Books` rejected `bbo-tbt` and `books5` (no `action`); Bybit
`Trade.id` required a UUID and a quarter of live trades fell through to the
liquidation payload; Deribit's error replies come without the `testnet`
envelope its decoder required; Deribit's `DSTDC` combo was unknown to the
symbol parser. Bybit's is the instructive one: the docs type `i` as a plain
`string`, and only the example shows a UUID. The decoder took the example for
the type. A schema per frame shape makes the wire format one
file, and makes "does it match the docs, and does it match the wire" a check
instead of a review.

What it buys in speed is in the two bench docs: parsing once in C for the
metadata and the records costs 0.4 us a frame, against 5-10 us converting in
OCaml, and Bybit metadata plus records together cost about half of what the
metadata projection alone costs today.

## Where it sits

`jsondec_gen` already has one IR and one backend per job
(`doc/json-schema-yyjson-parser-generator.md`): `gen` the OCaml decoder,
`gen-encoder`, and `gen-meta SCHEMA PROJECTION`, whose projection file selects
what a forwarding worker reads. `gen-dbn` is a fourth, over the same IR, with
a mapping file in the position of the projection:

```
SCHEMA.json  --gen------------> OCaml decoder        (full decode, tests, tools)
SCHEMA.json  --gen-meta + P---> C++ simdjson skim    (raw-forward topics)
SCHEMA.json  --gen-dbn + M----> C yyjson parse/emit  (topics published to Aeron)
```

The schema stays the wire alone. The mapping says what the wire becomes.

## The C interface

A small runtime (`lib/jsonx/jsondec_dbn.{h,c}`, shared by
every mapping) reads a frame once into a pooled yyjson document, `dbn_frame`,
and holds the record layouts and the decimal and timestamp helpers. Each
mapping generates one translation unit over it, named after the mapping:

```c
int  <name>_match(const dbn_frame *f);                       /* is it this mapping's frame? */
int  <name>_meta(const dbn_frame *f, <name>_meta_t *m);       /* 1 and the metadata; 0 declines */
long <name>_need(const dbn_frame *f);                        /* bytes of records, -1 if none */
long <name>_emit(const dbn_frame *f, const dbn_ids *ids, uint8_t *out); /* bytes, -1 on a bad value */
```

- The frame is parsed once, by the runtime, whatever the number of mappings:
  the caller tries each mapping's `match` on it. A mapping's functions are
  stateless.
- `meta` is what `Response.direct` answers today (symbol, timestamps, update
  ids), a C struct whose strings point into the frame. It declines (0) a frame
  that is not what the schema says, and the caller falls back to the full
  decoder, as `gen-meta` readers do.
- The caller resolves the symbol to `dbn_ids` (publisher id, instrument id,
  size scale, receive time) through `Dbn_publisher`, which announces the
  mapping and orders the lane.
- `emit` walks the same document and writes into the lane's `Dbn.Writer`
  buffer, after `need` has said how much to reserve. Writing into the Aeron
  term (a claim) was measured and is not worth it.

yyjson, not simdjson, because this path needs every value, where `gen-meta`
skips; the bench had yyjson level with or ahead of simdjson once every value is
read, and ahead whenever the document is walked twice.

Each thread allocates an 8 MiB pool on its first read and reuses it across
all mappings. A frame and any strings borrowed from it remain valid until
the next read on that thread or until the thread exits. Reads on other
threads use separate pools. The pthread key destructor frees the pool at
thread exit.

## The mapping file

Paths are wire names, as the `gen-meta` projections have them (`instId`, `ts`),
not the OCaml names a schema's `x-ocaml-name` gives: that is what lets a
mapping be read against the venue's documentation. A schema is a sibling file
the mapping names, and a path to a member the schema does not declare is
refused. Until the backend exists,
a test in the Bybit integration does that check for the Bybit mappings.

A mapping selects the frames it handles, names the metadata it exposes, and
describes the records. The record kinds are the three the bench needed:
`trade` (MBP-0), `book` (MBO rows) and `quote` (MBP-1).

Bybit `publicTrade` and `orderbook.<levels>`, as the emitter implements them:

```json
{
  "name": "bybit_trades",
  "when": { "path": ["topic"], "starts_with": "publicTrade." },
  "meta": [
    { "name": "ts", "path": ["ts"], "read": "int" },
    { "name": "sym", "path": ["data", 0, "s"] },
    { "name": "evt", "path": ["data", "*", "T"], "read": "int", "reduce": "min" }
  ],
  "records": {
    "kind": "trade",
    "each": ["data", "*"],
    "price": { "path": ["p"], "scale": "price" },
    "size": { "path": ["v"], "scale": "qty" },
    "side": { "path": ["S"], "map": { "Buy": "B", "Sell": "A" } },
    "ts_event": { "path": ["T"], "unit": "ms" },
    "sequence": { "path": ["seq"], "reduce": "u32" },
    "transit_from": { "path": ["ts"], "unit": "ms" }
  }
}
```

```json
{
  "name": "bybit_book",
  "when": { "path": ["topic"], "matches": "orderbook.<digits>.*" },
  "meta": [
    { "name": "u", "path": ["data", "u"], "read": "int" },
    { "name": "seq", "path": ["data", "seq"], "read": "int" }
  ],
  "records": {
    "kind": "book",
    "sides": [
      { "path": ["data", "b"], "side": "B" },
      { "path": ["data", "a"], "side": "A" }
    ],
    "level": { "price": 0, "size": 1 },
    "snapshot": { "path": ["type"], "equals": "snapshot", "default": true },
    "ts_event": { "first_of": [["cts"], ["ts"]], "unit": "ms" },
    "order_id": { "path": ["data", "u"] },
    "sequence": { "path": ["data", "u"], "reduce": "u32" },
    "transit_from": { "path": ["ts"], "unit": "ms" }
  }
}
```

OKX `books` differs only in its data: the sides are `asks` then `bids` under
`data.0`, the levels carry a count it ignores, `snapshot` is `action ==
"snapshot"` with `default: true` (`books5` and `bbo-tbt` carry no `action`),
`order_id` is `prevSeqId + 1` for an update and `seqId` for a snapshot (a
`first_update` rule with a fallback), and `sequence` is `seqId`. `bbo-tbt` is
a `quote`: one record, the first level of each side, with their counts.

### A venue that sends its numbers as strings: OKX

OKX sends nearly every number as a string of digits, stamps one time on a
record and says what a book message's first id is in two fields. The mapping
says so in five places, all checked against the schema (a field that is a
string of digits is a string in the schema, and an integer an integer, and the
reader follows the schema):

- `when` may be `equals` as well as `starts_with` and `matches`: OKX's `trades`
  must not match `trades-all`, nor `books` `books-rpi`.
- A meta field may be read as `digits`: `"read": "digits"`.
- `transit_from` may be the string `"ts_event"`: measured from the record's own
  time, where there is no envelope time to measure from.
- A book's `order_id` may have a `delta`, a path and a constant, for what it is
  on an update: `seqId` on a snapshot, `prevSeqId + 1` on an update.
- The `quote` record kind, one MBP-1 record from the best level of each side:

```json
{
  "kind": "quote",
  "bid": { "path": ["data", 0, "bids"], "price": 0, "size": 1, "count": 3 },
  "ask": { "path": ["data", 0, "asks"], "price": 0, "size": 1, "count": 3 },
  "ts_event": { "path": ["data", 0, "ts"], "unit": "ms" },
  "sequence": { "path": ["data", 0, "seqId"], "reduce": "u32" },
  "transit_from": "ts_event"
}
```

A side with no level is an undefined price and no size. `count` is optional (a
venue with no order count, Bybit, reads as zero), and a quote's `ts_event` takes
a `first_of` list as a book's does (`bybit-bbo.dbn.json`: `cts`, else `ts`).

Not expressed, and the
lane's to handle from the metadata: an OKX book push whose `seqId` equals
`prevSeqId` changed nothing, and one whose `seqId` is below it is a sequence
reset (both documented in `doc/okx/ws-market-channels.txt`).

### What every record kind fixes

These are DBN conventions, not per-venue choices, so the mapping does not
spell them: a decimal string is scaled by 1e9 for a price and by the
instrument's scale for a size, rounding half up, capped to u32, and a value
that does not fit drops the message; a trade is action `T`; a book snapshot is
a `Clear` row then `Add` rows flagged F_SNAPSHOT, a delta is `Modify` or
`Cancel` at size 0, every row F_MBP and the last F_LAST; an empty message is
one `N` row; the sequence is reduced into u32; `ts_in_delta` is the receive
time less the `transit_from` time.

### What stays out of the file

Venue rules a mapping cannot say stay in the lane, in OCaml, where they are
tested against the venue's behaviour: which topics are published at all (the
Bybit `rpi` and `full` books are declined by the `when`), the depth context
(session, origin, continuity rule, `Source_lost`), mapping announcements and
ordering. The mapping only names the fields the context is built from,
through `meta` (`u`, `seq`, `prevSeqId`), which the lane reads after `parse`.

## Checking a spec against the docs and the wire

The generator's own plan (record deviations next to the schema, run every
fixture in CI, test recent captures for drift) becomes concrete here:

1. Each schema field carries a `doc` reference (file and section under
   `doc/<venue>/`). A check lists the fields with none.
2. The examples in the venue docs are fixtures that must validate against the
   schema; where the docs and the schema disagree, the schema says so in a
   `deviations` block (the Deribit docs mark `testnet` required on a reply the
   venue sends without it; the Bybit trade id above is the opposite case, the
   docs right and the example misread).
3. A corpus of captured frames (like the ones these benches used) must also
   validate, and `gen-dbn` output on it is compared with the checked-in
   expected bytes. A frame the schema rejects, or a doc example the corpus
   contradicts, fails the check and names the field.
4. The hand-written OCaml converters become the oracle for the first
   generated emitter, then are deleted, leaving the byte fixtures.

## Written so far

`jsondec_gen gen-dbn SCHEMA MAPPING [-header] [-o FILE]` emits the header or
the source. The mapping is parsed and checked against the schema's IR in
`dbn.ml` (everything in this document that says "refused"), the C is emitted by
`emit_dbn.ml`, and `test/test_jsondec_gen.ml` has a case for each way a
mapping is refused, each pinned to its reason, beside golden output for a trade
and a book. The generated Bybit readers write the same bytes as the OCaml
converter on all 27,705 frames of the capture and read the same metadata as the
hand-written emitter, at no more cost.

The OKX trade, book and bbo-tbt mappings (in the OKX integration)
write the same bytes as the hand-written OKX emitter and the OCaml converter on
all 11k frames of a capture, and read the metadata the envelope reader reads;
the generated C is compiled into the `okx_wire` library, so a mapping that no
longer fits its schema fails the build. The generator also grew a four-element
tuple (`Jsonx.Dec.tuple4`), for OKX's levels.

The Bybit trade and book schemas, their mappings and fixtures are in
the Bybit integration, with the OCaml
decoders generated from the schemas by the existing `gen` backend. Two limits
of the generator showed up writing them: it refuses an inline nested object
(`data` of a book is a `$defs` entry), and a `$defs` entry must be declared
before the one that refers to it.

## Decided

- A mapping file beside the schema, as the projection is; closed vocabulary,
  no embedded code; unsupported keys are refused, as in `gen-meta`.
- C with yyjson, one parse, `parse`/`need`/`emit`, writing into the lane's
  buffer.
- Venue behaviour that is not a field mapping stays in OCaml.

## Open

- Whether `gen-meta` and `gen-dbn` share one parse when a topic needs both
  the skim (for the Kafka headers) and the records. With yyjson the DOM is
  kept, so the metadata is free; with simdjson it is not. The bench says to
  use the DOM for any topic that is published.
- The metadata struct's shape for the Kafka side. Bybit's worker turns the
  topic, timestamps and symbol into strings it already has: the lane should
  take them as slices of the frame, not as `Topic.t` and `Time_ns`. A
  string-keyed table of precomputed topics, keys and `Sub`s does that.
- `tickers` and the other non-book, non-trade topics (statistics, funding,
  mark price): a fourth record kind per DBN schema, added when one is
  published.
- Quotes with an undefined side, and the MBP-1 counts: which venues send them.
- Depth with no in-band snapshot (Bybit `full`): not a mapping question, but
  the lane must know the mapping cannot start such a book.
