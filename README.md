# jsonx

Generated JSON decoders and encoders over [yyjson](https://github.com/ibireme/yyjson).

JSON arrives from a venue as a string, and a market-data feed spends most of its
CPU turning it into values. `jsonx` reads straight off a parsed yyjson document
(no intermediate tree, exact 64-bit integers, exact decimals) and ships a
generator that writes the decoders for you from a JSON Schema.

## What is in it

| | |
|---|---|
| `Jsonx.Dec` | decoder combinators over a parsed yyjson document: members, arrays, tuples, discriminated unions, exact `Decimal.t` for decimal strings |
| `Jsonx.Enc` | the runtime of the generated direct encoders |
| `Jsonx.Md` + `jsondec_md.h` | the runtime of the C readers `gen-md` writes: a frame pool and exact decimals, for programs that turn feed frames into Coinlake market data messages (SBE) without building OCaml values |
| `jsondec_gen` | the generator |

## The generator

```sh
jsondec_gen check  SCHEMA.json ...            # parse only, reporting failures
jsondec_gen dump   SCHEMA.json                # the normalised IR, as a sexp
jsondec_gen gen    SCHEMA.json -o OUT.ml      # OCaml decoder  (-intf for the interface)
jsondec_gen gen-encoder SCHEMA.json -o OUT.ml # OCaml direct yyjson encoder
jsondec_gen gen-meta SCHEMA.json PROJECTION.json -cpp -o OUT.cpp  # metadata reader over simdjson (-c: over yyjson)
jsondec_gen gen-md SCHEMA.json MAPPING.json -o OUT.c         # C reader writing market data messages
```

Run it on every build so a schema and its codec cannot drift apart:

```lisp
(rule
 (targets book_ticker.ml book_ticker.mli)
 (deps
  (:schema book-ticker.json)
  (:gen %{bin:jsondec_gen}))
 (action
  (progn
   (run %{gen} gen %{schema} -o book_ticker.ml)
   (run %{gen} gen %{schema} -intf -o book_ticker.mli))))
```

A schema is a JSON Schema (2020-12 subset) with `x-ocaml-name` and
`x-ocaml-repr` annotations that name the OCaml fields and pick their types:
see [`gen/test/schemas`](gen/test/schemas) for worked examples, with the
generated output beside them ([`gen/test`](gen/test), `*.expected`) so a change
to the generator shows up as a reviewable diff.

For the C backend, a consumer lists `jsonx` and `coinlake_md.c`, from
[`coinlake_md`](https://github.com/deepmarker/ocaml-coinlake-md), in its `(libraries)`:
the first has `jsondec_md.h`, the second `coinlake_md.h`, which writes the messages.

More in [`doc/`](doc): the design of the generator and of the market data backend.

## Installing

`jsonx` needs [`yyjson`](https://github.com/deepmarker/ocaml-yyjson), the OCaml
bindings to the yyjson C library, which is not in the opam repository yet:

```sh
opam pin add yyjson git+https://github.com/deepmarker/ocaml-yyjson
opam pin add jsonx  git+https://github.com/deepmarker/ocaml-jsonx
```

## Building and testing

```sh
dune build
dune test
```

## License

ISC, see [LICENSE.md](LICENSE.md).
