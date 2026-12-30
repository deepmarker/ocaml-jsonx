(** The C runtime of the readers [jsondec_gen gen-md] generates (see
    [jsondec_md.h]). It has no OCaml values: this module exists so that a
    library whose generated C calls the runtime can name it, which is what lets
    dune's unused-libs check see a dependency that is otherwise only visible at
    link time. Name it with [module _ = Jsonx.Md]. *)
