(** Runtime for direct yyjson decoders.

    This is the handwritten support library that generated venue parsers
    call into; see [doc/json-schema-yyjson-parser-generator.md]. It reads
    straight off a yyjson document through the direct accessor API, never
    through [Yyjson.view] or a generic JSON representation, so no
    intermediate tree is built and exact integers stay exact.

    Everything returned here is owned. Strings are copies, and neither a
    result nor an error borrows memory from the document it was read from,
    so both stay valid after the document is freed. *)

open Core

(** Exact decimal conversion for venue price and quantity strings.

    A venue sends decimals as strings. Parsing one into a [Bigdecimal.t]
    costs roughly ten times what keeping the wire's own mantissa and
    exponent does, and allocates far more, so generated decoders use this
    instead. Values stay exact: nothing passes through a float.

    A decimal whose mantissa is within +/-(2^57 - 1) and whose exponent is
    in [-31, 0] -- every price and nearly every size a venue sends -- is an
    immediate value and allocates nothing. Anything else an int64 mantissa
    holds is boxed. The form follows from the value, so [equal] and
    [compare] are structural over (mantissa, exponent): ["1.0"] and ["1"]
    are different decimals, as they were as pairs. *)
module Decimal : sig
  type t [@@deriving compare, equal, sexp]

  (** [create ~mantissa ~exponent] is [mantissa * 10^exponent], as a wire
      that carries the two separately (SBE) sends it. *)
  val create : mantissa:int64 -> exponent:int -> t

  val mantissa : t -> int64
  val exponent : t -> int
  val zero : t

  (** Negating [Int64.min_value] wraps, as [Int64.neg] does; [of_string]
      never produces it. *)
  val neg : t -> t

  val abs : t -> t
  val sign : t -> Sign.t

  (** [of_string "-62817.99"] is mantissa [-6281799], exponent [-2]. [None]
      for anything that is not a plain decimal (exponent notation, stray
      characters, more than one decimal point), or whose mantissa does not
      fit an [int64]. Zeros trailing the point are kept as sent unless
      keeping them would box a decimal that fits without them, or overflow;
      either way the value is unchanged. *)
  val of_string : string -> t option

  (** The plain decimal denoted, with the digits {!of_string} kept. *)
  val to_string : t -> string

  (** [rescale m k] is [m * 10^k], rounding a tie towards positive infinity
      when [k] drops digits — the convention [Bigdecimal.round] uses, which
      the Bigdecimal-based converters depend on. [k] must be in [-18, 18]. *)
  val rescale : int64 -> int -> int64

  (** [scaled t ~scale] is that decimal times [10^scale] as an exact
      integer, or [None] if it overflows an [int64]. What a backend calls to
      put an already-parsed decimal into a destination's fixed point — a
      price in [1e-9] is [~scale:9], a size uses the instrument's quantity scale — so
      that the overflow check lives in one place rather than in each
      backend. *)
  val scaled : t -> scale:int -> int64 option

  (** Raised by {!scaled_exn} and {!scaled_capped_exn}. Carries nothing and
      is raised without a backtrace, so one handler per message costs
      nothing on the path where every value fits. *)
  exception Overflow

  (** {!scaled} without the option: raises {!Overflow} where it is [None]. *)
  val scaled_exn : t -> scale:int -> int64

  (** {!scaled} as an [int] capped at [cap] (which must be positive), for an
      integer destination with its own ceiling such as a u32: a value
      above [cap] is [cap]. Raises {!Overflow} where {!scaled} is [None], and
      for a value below [Int.min_value]. *)
  val scaled_capped_exn : t -> scale:int -> cap:int -> int

  (** {!scaled} as an [int]: raises {!Overflow} where it does not fit one. *)
  val scaled_int_exn : t -> scale:int -> int

  (** [to_scaled s ~scale] is [s] times [10^scale] as an exact integer, or
      [None] if [s] is not a plain decimal or the result overflows an
      [int64]. *)
  val to_scaled : string -> scale:int -> int64 option
end

type segment =
  | Field of string
  | Index of int
[@@deriving sexp_of]

type error =
  { path : segment list (** outermost segment first *)
  ; expected : string
  ; actual : string
  }
[@@deriving sexp_of]

(** [to_string_hum error] reads like [data.b[3]: expected string, found
    number]. *)
val to_string_hum : error -> string

(** [type_name value] names the value's JSON type, for error reporting. *)
val type_name : Yyjson.value -> string

(** {1 Decoders}

    A decoder returns what it read and raises {!Refused} when the value is
    not what it expects. It does not return a [result]: an [Ok] would be an
    allocation on every field of every message, and failures are the rare
    path. Decoders attach the member or index they were reading to a
    refusal passing through them, so the error names where it happened.

    {!run} and {!of_string} turn a decoder back into a [result], once, at
    the root. *)

exception Refused of error

type 'a decoder = Yyjson.value -> 'a

(** [refuse error] raises [error], for a hand-written decoder. *)
val refuse : error -> 'a

val run : 'a decoder -> Yyjson.value -> ('a, error) result

(** [of_string decode payload] parses [payload], runs [decode] on its root,
    and frees the document before returning — on success, on a refusal, and
    on an exception. Malformed JSON is an [error], not an exception. *)
val of_string : 'a decoder -> string -> ('a, error) result

(** {1 Objects}

    Read an object's members through a cursor: it resumes each lookup where
    the last one stopped, so reading a record whose fields are declared in
    the document's own order costs one pass rather than one search per
    field. Out-of-order and absent members still resolve correctly. *)

val cursor : Yyjson.obj_cursor decoder

(** [required cursor key] refuses if the member is absent. *)
val required : Yyjson.obj_cursor -> string -> Yyjson.value

(** [optional cursor key] is [None] if the member is absent. A member
    present but set to [null] is returned as a value; use {!nullable} to
    collapse the two. *)
val optional : Yyjson.obj_cursor -> string -> Yyjson.value option

(** [fold_members value ~init ~f] folds over an object's members in
    document order. For objects used as maps, whose keys are not known
    ahead of time; when they are known, {!cursor} is cheaper. *)
val fold_members : Yyjson.value -> init:'a -> f:('a -> string -> Yyjson.value -> 'a) -> 'a

(** [members value] is an object's members in document order. *)
val members : (string * Yyjson.value) list decoder

(** {1 Scalars} *)

val string : string decoder
val bool : bool decoder

(** Any JSON number, integer subtypes included. *)
val float : float decoder

(** A decimal carried as a JSON string, kept exact as {!Decimal.of_string}
    reads it, and read in place: a decimal that is immediate costs no
    allocation. Not scaled: a price's scale is fixed by its destination and
    a quantity's arrives at runtime from the instrument, so scaling belongs
    to whatever consumes this. *)
val decimal : Decimal.t decoder

(** Exact, never through a float. Refuses a real, and an unsigned value
    above [Int64.max_int] — read those with {!uint64}. *)
val int64 : int64 decoder

(** The bit pattern of an unsigned 64-bit integer; values above
    [Int64.max_int] come back negative. *)
val uint64 : int64 decoder

(** Exact, and refuses rather than truncating when the value does not fit
    OCaml's 63-bit [int]. *)
val int : int decoder

val null : unit decoder

(** An epoch integer whose unit the venue leaves unstated: milliseconds
    below the year 3000, microseconds above it. Matches
    [Encodings.time_auto] exactly — deliberately, since generated decoders
    and the encodings they replace must agree — but without routing the
    value through a float. *)
val timestamp : Time_ns.t decoder

(** [const_string expected] checks a discriminator or a [const]. *)
val const_string : string -> unit decoder

(** [enum_string cases] maps a string to one of a closed set. The error
    lists every accepted string: a venue adding a case is the expected way
    for this to fail, and the log line has to be enough to see that. *)
val enum_string : (string * 'a) list -> 'a decoder

(** {1 Structure} *)

(** [nullable decode] is [None] when the value is JSON [null]. *)
val nullable : 'a decoder -> 'a option decoder

(** Errors carry the index of the element that failed. *)
val array : 'a decoder -> 'a array decoder

val list : 'a decoder -> 'a list decoder

(** A positional array, where each position has its own type and the length
    is part of the contract — a venue's [price, quantity] level, say.
    Refuses an array that is not exactly that long; errors carry the
    failing position. *)
val tuple2 : 'a decoder -> 'b decoder -> ('a * 'b) decoder

val tuple3 : 'a decoder -> 'b decoder -> 'c decoder -> ('a * 'b * 'c) decoder

val tuple4
  :  'a decoder
  -> 'b decoder
  -> 'c decoder
  -> 'd decoder
  -> ('a * 'b * 'c * 'd) decoder

(** [decimal_pair] is [tuple2 decimal decimal] — the same values, the same
    errors — for the shape a book level has. Two immediate decimals are read
    in place, so the pair is the only allocation. *)
val decimal_pair : (Decimal.t * Decimal.t) decoder

(** [string_float_float] is [tuple3 string float float] — the same values, the
    same errors — for the shape a Deribit book level has, [action, price,
    size]. The two numbers are read in place and arrive unboxed. *)
val string_float_float : (string * float * float) decoder

(** [union ~discriminator cases] reads the [discriminator] member of an
    object, selects the case whose tag it matches, and runs that case's
    decoder on the whole object — so a case decoder is usable on its own,
    and re-checks the discriminator itself. An absent discriminator and an
    unrecognised one are both errors naming the member. *)
val union : discriminator:string -> (string * 'a decoder) list -> 'a decoder

(** {1 Members}

    What generated code mostly calls: read a member and decode it in one
    step, with the member's name attached to any refusal. *)

val req : Yyjson.obj_cursor -> string -> 'a decoder -> 'a
val opt : Yyjson.obj_cursor -> string -> 'a decoder -> 'a option
