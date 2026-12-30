open Core

(** The normalized intermediate representation.

    This is the generator's actual language; JSON Schema is only the
    authoring format. Everything the backends need is resolved here —
    references, requiredness, nullability, OCaml names — so that no backend
    ever interprets a raw schema keyword.

    The IR describes {e the wire} and nothing else. It deliberately carries
    no notion of a market data format, of a metadata projection, or of any other consumer:
    those are backends over this type. Putting a destination's concepts in
    here would mean every venue schema had to be revisited to add the next
    destination. *)

(** Where a node came from, so a generator error can name the offending
    input precisely. A JSON Pointer into the source schema. *)
type loc = { pointer : string } [@@deriving sexp_of, compare, equal]

let root_loc = { pointer = "#" }
let child loc segment = { pointer = loc.pointer ^ "/" ^ segment }

type scalar =
  | String
  | Bool
  | Int (** an OCaml [int]; the decoder refuses a value that does not fit *)
  | Int64
  | Uint64 (** bit pattern; values above [Int64.max_int] come back negative *)
  | Float
  | Decimal
  (** A decimal carried as a string on the wire and kept exact as a
          (mantissa, exponent) pair. Never scaled here: a price's scale is
          fixed by its destination and a quantity's arrives at runtime from
          the instrument, so scaling belongs to a backend. *)
  | Timestamp
  (** An epoch integer whose unit the venue leaves unstated. Resolved by
          magnitude, the way [Encodings.time_auto] does it. *)
[@@deriving sexp_of, compare, equal]

type presence =
  | Required
  | Optional
  (** absent from the wire yields [None]. Distinct from a member that is
          present and [null] — see {!Nullable}. *)
[@@deriving sexp_of, compare, equal]

type shape =
  | Scalar of scalar
  | Const_string of string (** a discriminator, or a JSON Schema [const] *)
  | Enum_string of string list
  | Nullable of shape (** present but possibly [null] *)
  | Array of shape
  | Tuple of shape list (** a positional array, from [prefixItems] *)
  | Object of field list
  | Ref of string (** a local [$ref] into {!t.defs} *)
  | Union of union
  (** a discriminated [oneOf]: the member named by the union's
          discriminator selects the case *)
  | Object_or_array of
      { object_ : shape
      ; array : shape
      }
  (** an undiscriminated [oneOf] of an object and an array: the value's
          JSON type selects the branch. A venue whose [data] is an object on
          some topics and an array on others. *)

and union =
  { discriminator : string (** the member whose value selects the case *)
  ; cases : case list
  }

(** A case is always a {!t.defs} entry, never an inline schema: the case's
    generated type and constructor are named after that entry, and an inline
    branch would leave the generator inventing both. *)
and case =
  { tag : string (** the discriminator value selecting this case *)
  ; def : string (** the [$defs] entry it decodes to *)
  }

and field =
  { json_name : string (** the key as the venue spells it *)
  ; ocaml_name : string (** a valid, non-reserved OCaml field name *)
  ; shape : shape
  ; presence : presence
  ; loc : loc
  }
[@@deriving sexp_of, compare, equal]

type t =
  { id : string (** the schema's [$id], for diagnostics *)
  ; type_name : string (** the generated OCaml type name *)
  ; root : shape
  ; defs : (string * shape) list (** resolved [$defs], in declaration order *)
  }
[@@deriving sexp_of, compare, equal]

let pp ppf t = Sexp.pp_hum ppf (sexp_of_t t)
