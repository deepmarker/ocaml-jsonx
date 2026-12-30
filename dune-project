(lang dune 3.10)

(name jsonx)

(generate_opam_files true)

(source
 (github deepmarker/ocaml-jsonx))

(authors "Vincent Bernardoff <vbmithr@gmail.com>")

(maintainers "Vincent Bernardoff <vbmithr@gmail.com>")

(license ISC)

(documentation https://github.com/deepmarker/ocaml-jsonx)

(package
 (name jsonx)
 (synopsis "Generated JSON decoders and encoders over yyjson")
 (description
  "Decoder combinators and encoder runtime over parsed yyjson documents, and jsondec_gen, a generator that turns a JSON Schema into OCaml decoders and encoders (and, optionally, C readers that write Coinlake market data messages (SBE) straight from the document).")
 (depends
  (ocaml
   (>= 4.14))
  dune
  core
  core_unix
  ppx_jane
  yyjson
  (alcotest :with-test)))
