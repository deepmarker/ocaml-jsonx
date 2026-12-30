open Core

type segment =
  | Field of string
  | Index of int
[@@deriving sexp_of]

type error =
  { path : segment list
  ; expected : string
  ; actual : string
  }
[@@deriving sexp_of]

exception Refused of error

let refuse error = raise_notrace (Refused error)

module Decimal = struct
  (* Venue decimals arrive as strings and must stay exact. Parsing them into
     a Bigdecimal costs ~90ns and ~41 words per field; keeping the wire's own
     (mantissa, exponent) and rescaling integers costs a fraction of that,
     which is what the SBE path already does with the venue's mantissas.

     A pair is still a boxed int64 in a tuple, eight words with its option,
     on every price and size of every level. So a decimal whose mantissa and
     exponent fit one immediate int is held as that int, and only the rest
     are boxed -- the representation Zarith uses for [Z.t]:

     - immediate: [mantissa lsl 5 lor (exponent + 31)], for a mantissa within
       +/-(2^57 - 1) and an exponent in [-31, 0]. Seventeen digits always
       fit, eighteen mostly do. The bias keeps the low bits in exponent
       order, so comparing two immediates as ints compares them as pairs.
     - boxed: the [(int64 * int)] tuple, for everything else.

     Which form a value takes is a function of its (mantissa, exponent) and
     nothing else, so structural equality, [compare] and hashing all still
     work, and a packed and a boxed value are never equal. yyjson's in-place
     reader (yyjson_decimal.c) builds the immediate form itself and has to
     keep that layout.

     Rounding is [tie_to_pos_infinity] -- Base's [round_nearest] rounds a tie
     towards +infinity, and Bigdecimal.round agrees, including on negatives.
     Do not "fix" this to away-from-zero or half-even: it would silently
     disagree with the Bigdecimal-based converters feeding the same records. *)

  type t = Obj.t

  let exponent_bits = 5
  let exponent_bias = 31
  let max_packed_mantissa = (1 lsl 57) - 1
  let[@inline] is_packed (t : t) = Obj.is_int t
  let[@inline] packed (t : t) : int = Obj.obj t
  let[@inline] packed_mantissa t = packed t asr exponent_bits
  let[@inline] packed_exponent t = (packed t land exponent_bias) - exponent_bias
  let[@inline] wide (t : t) : int64 * int = Obj.obj t

  let[@inline] pack mantissa exponent : t =
    Obj.repr ((mantissa lsl exponent_bits) lor (exponent + exponent_bias))
  ;;

  (* Only yyjson's reader calls this, with an int it packed itself. *)
  let[@inline] unsafe_of_packed (p : int) : t = Obj.repr p

  let fits_packed m e =
    e >= -exponent_bias
    && e <= 0
    && Int64.( >= ) m (Int64.of_int (-max_packed_mantissa))
    && Int64.( <= ) m (Int64.of_int max_packed_mantissa)
  ;;

  let create ~mantissa ~exponent =
    if fits_packed mantissa exponent
    then pack (Int64.to_int_trunc mantissa) exponent
    else Obj.repr (mantissa, exponent)
  ;;

  let mantissa t = if is_packed t then Int64.of_int (packed_mantissa t) else fst (wide t)
  let exponent t = if is_packed t then packed_exponent t else snd (wide t)
  let zero = pack 0 0

  (* The immediate range is symmetric, so negating never changes the form. *)
  let neg t =
    if is_packed t
    then pack (-packed_mantissa t) (packed_exponent t)
    else (
      let m, e = wide t in
      Obj.repr (Int64.neg m, e))
  ;;

  let abs t =
    if is_packed t
    then pack (Int.abs (packed_mantissa t)) (packed_exponent t)
    else (
      let m, e = wide t in
      Obj.repr (Int64.abs m, e))
  ;;

  let sign t =
    if is_packed t then Int.sign (packed_mantissa t) else Int64.sign (fst (wide t))
  ;;

  let equal a b =
    if is_packed a || is_packed b
    then phys_equal a b
    else [%equal: int64 * int] (wide a) (wide b)
  ;;

  let compare a b =
    if is_packed a && is_packed b
    then Int.compare (packed a) (packed b)
    else [%compare: int64 * int] (mantissa a, exponent a) (mantissa b, exponent b)
  ;;

  let sexp_of_t t = [%sexp_of: int64 * int] (mantissa t, exponent t)

  let t_of_sexp sexp =
    let mantissa, exponent = [%of_sexp: int64 * int] sexp in
    create ~mantissa ~exponent
  ;;

  let pow10 = Array.init 19 ~f:(fun i -> Int64.pow 10L (Int64.of_int i))

  (* [Int64.max_value / 10^k], so that the overflow check before a multiply
     is a comparison rather than a division. *)
  let multiply_limit = Array.map pow10 ~f:(fun p -> Int64.( / ) Int64.max_value p)

  (* A mantissa above this cannot take another digit; one equal to it can
     take a digit up to the last of [Int64.max_value]. *)
  let push_limit = Int64.( / ) Int64.max_value 10L
  let last_digit = Int64.to_int_exn (Int64.rem Int64.max_value 10L)

  (* Rejects anything that is not a plain decimal -- exponent notation, stray
     characters, more than one point -- or whose mantissa does not fit an
     int64.

     The limit is the int64 itself, not a digit count. Eighteen digits always
     fit, but so does every nineteen-digit mantissa up to [Int64.max_value],
     and Binance's spot 24h volumes are among them: "17959668701.30000000" is
     1795966870130000000. [Int64.min_value] is refused along with the
     positive counterpart it does not have, so negating a mantissa never
     wraps.

     Zeros after the point are held back rather than folded in at once,
     because they are the one kind of digit that can be dropped without
     changing the value. What is kept is decided in this order, first match
     wins:

     1. every digit sent, if that fits the immediate form;
     2. without the trailing zeros, if that fits the immediate form;
     3. every digit sent, if the mantissa fits an int64;
     4. without the trailing zeros.

     So a decimal renders with the digits the venue sent unless keeping them
     would cost an allocation or overflow. yyjson_decimal.c applies the same
     rule to what it can pack, and has to keep agreeing with this. *)
  let of_string s =
    let n = String.length s in
    let neg = n > 0 && Char.equal s.[0] '-' in
    let start = if n > 0 && (neg || Char.equal s.[0] '+') then 1 else 0 in
    let mantissa = ref 0L in
    let exponent = ref 0 in
    let digits = ref 0 in
    let zeros = ref 0 in
    let points = ref 0 in
    let bad = ref false in
    let push d =
      incr digits;
      if
        Int64.( > ) !mantissa push_limit
        || (Int64.( = ) !mantissa push_limit && d > last_digit)
      then bad := true
      else (
        mantissa := Int64.( + ) (Int64.( * ) !mantissa 10L) (Int64.of_int d);
        if !points > 0 then decr exponent)
    in
    for i = start to n - 1 do
      match s.[i] with
      | '.' -> incr points
      | '0' when !points > 0 -> incr zeros
      | '0' .. '9' as c ->
        for _ = 1 to !zeros do
          push 0
        done;
        zeros := 0;
        push (Char.to_int c - 48)
      | _ -> bad := true
    done;
    if !bad || !points > 1 || !digits + !zeros = 0
    then None
    else (
      let m = !mantissa
      and e = !exponent in
      let zeros_fit =
        !zeros < Array.length pow10 && Int64.( <= ) m multiply_limit.(!zeros)
      in
      let m_z = if zeros_fit then Int64.( * ) m pow10.(!zeros) else m
      and e_z = e - !zeros in
      let mantissa, exponent =
        if zeros_fit && fits_packed m_z e_z
        then m_z, e_z
        else if fits_packed m e
        then m, e
        else if zeros_fit
        then m_z, e_z
        else m, e
      in
      Some (create ~mantissa:(if neg then Int64.neg mantissa else mantissa) ~exponent))
  ;;

  (* [m * 10^k], rounding half towards +infinity when [k] drops digits.

     Rounded from the quotient and remainder rather than by rounding [m] to a
     multiple of [p] and dividing: that intermediate overflows for a mantissa
     within [p/2] of the int64's edge, which [of_string] accepts. The quotient
     truncates towards zero, so a negative tie is already rounded up. *)
  let rescale m k =
    if k >= 0
    then Int64.( * ) m pow10.(k)
    else (
      let p = pow10.(-k) in
      let q = Int64.( / ) m p
      and r = Int64.rem m p in
      if Int64.( >= ) r 0L
      then if Int64.( >= ) (Int64.( * ) r 2L) p then Int64.succ q else q
      else if Int64.( > ) (Int64.( * ) (Int64.neg r) 2L) p
      then Int64.pred q
      else q)
  ;;

  exception Overflow

  let[@inline] scaled_pair_exn m e ~scale =
    let k = scale + e in
    if k >= Array.length pow10 || k <= -Array.length pow10
    then raise_notrace Overflow
    else if k > 0 && Int64.( > ) (Int64.abs m) multiply_limit.(k)
    then raise_notrace Overflow
    else rescale m k
  ;;

  (* The decimal times 10^scale, exactly, raising [Overflow] if the result
     will not fit an int64. The overflow check lives here and nowhere else:
     without it, every backend scaling a decimal into a destination's fixed
     point would re-derive it, and they would not all get it right.

     The raising form is the primitive because an encoder writing straight
     into a buffer drops the whole message when one value does not fit, and
     wants one handler for the message rather than a [Some] to allocate and
     take apart per field. *)
  let scaled_exn t ~scale =
    if is_packed t
    then scaled_pair_exn (Int64.of_int (packed_mantissa t)) (packed_exponent t) ~scale
    else (
      let m, e = wide t in
      scaled_pair_exn m e ~scale)
  ;;

  let scaled t ~scale =
    match scaled_exn t ~scale with
    | v -> Some v
    | exception Overflow -> None
  ;;

  (* For an integer destination with its own ceiling -- say a u32
     -- so the result is an [int] and never boxed. A value past [cap] is
     [cap]; one [scaled] refuses, or one below [Int.min_value], raises. *)
  let scaled_capped_exn t ~scale ~cap =
    let k = if is_packed t then scale + packed_exponent t else 0 in
    if is_packed t && k >= 0 && k < Array.length pow10
    then (
      (* The common case, in integer arithmetic: an immediate mantissa
         scaled up. The int64 bound comes first, so that what [scaled]
         refuses is refused here too rather than capped. *)
      let m = packed_mantissa t in
      if Int64.( > ) (Int64.of_int (Int.abs m)) multiply_limit.(k)
      then raise_notrace Overflow
      else (
        let p = Int64.to_int_exn pow10.(k) in
        if m > cap / p
        then cap
        else if m < Int.min_value / p
        then raise_notrace Overflow
        else m * p))
    else (
      let v = scaled_exn t ~scale in
      if Int64.( > ) v (Int64.of_int cap)
      then cap
      else (
        match Int64.to_int v with
        | Some v -> v
        | None -> raise_notrace Overflow))
  ;;

  (* Capped one past the largest value let through, so that the cap itself is
     never taken for a value. *)
  let scaled_int_exn t ~scale =
    let n = scaled_capped_exn t ~scale ~cap:Int.max_value in
    if n = Int.max_value then raise_notrace Overflow else n
  ;;

  let to_scaled s ~scale =
    match of_string s with
    | None -> None
    | Some t -> scaled t ~scale
  ;;

  (* The plain decimal denoted, with the digits [of_string] kept.
     [Int64.min_value] has no positive counterpart, and is not a mantissa any
     venue sends. *)
  let to_string t =
    let m = mantissa t
    and e = exponent t in
    if e >= 0
    then Int64.to_string m ^ String.make e '0'
    else (
      let k = -e in
      let digits = Int64.to_string (Int64.abs m) in
      let digits =
        if String.length digits > k
        then digits
        else String.make (k - String.length digits + 1) '0' ^ digits
      in
      let whole = String.length digits - k in
      sprintf
        "%s%s.%s"
        (if Int64.( < ) m 0L then "-" else "")
        (String.prefix digits whole)
        (String.suffix digits k))
  ;;
end

type 'a decoder = Yyjson.value -> 'a

let path_to_string path =
  match path with
  | [] -> "<root>"
  | path ->
    let buf = Buffer.create 32 in
    let add = function
      | Field name ->
        if Buffer.length buf > 0 then Buffer.add_char buf '.';
        Buffer.add_string buf name
      | Index i -> Buffer.add_string buf (sprintf "[%d]" i)
    in
    List.iter path ~f:add;
    Buffer.contents buf
;;

let to_string_hum { path; expected; actual } =
  sprintf "%s: expected %s, found %s" (path_to_string path) expected actual
;;

let type_name value =
  match Yyjson.typ value with
  | Yyjson.Str -> "string"
  | Yyjson.Num -> "number"
  | Yyjson.Bool -> "boolean"
  | Yyjson.Null -> "null"
  | Yyjson.Arr -> "array"
  | Yyjson.Obj -> "object"
  | Yyjson.Raw -> "raw"
  | Yyjson.ErrInvalid -> "invalid"
;;

(* Decoders return their value and raise on a refusal, rather than returning
   a result: an [Ok] is two words on every field of every level, and the
   success path is the only one that runs in production. The error and its
   path are built only once something has actually failed, as the exception
   unwinds through the members and indices that led to it. *)
let fail ~expected value = refuse { path = []; expected; actual = type_name value }
let in_field name e = Refused { e with path = Field name :: e.path }
let in_index i e = Refused { e with path = Index i :: e.path }

let run decode value =
  match decode value with
  | x -> Ok x
  | exception Refused e -> Error e
;;

(* Objects *)

let cursor value =
  match Yyjson.obj_cursor value with
  | Some cursor -> cursor
  | None -> fail ~expected:"object" value
;;

let required cursor key =
  match Yyjson.cursor_get cursor key with
  | Some value -> value
  | None ->
    refuse { path = [ Field key ]; expected = "a value"; actual = "no such member" }
;;

let optional cursor key = Yyjson.cursor_get cursor key

(* For objects used as maps, whose keys are not known ahead of time. When
   they are known, a cursor is cheaper. *)
let fold_members value ~init ~f =
  match Yyjson.obj_fold value ~init ~f with
  | Some acc -> acc
  | None -> fail ~expected:"object" value
;;

let members value =
  List.rev (fold_members value ~init:[] ~f:(fun acc name v -> (name, v) :: acc))
;;

(* Scalars *)

let string value =
  match Yyjson.string_value value with
  | Some s -> s
  | None -> fail ~expected:"string" value
;;

let bool value =
  match Yyjson.bool_value value with
  | Some b -> b
  | None -> fail ~expected:"boolean" value
;;

let float value =
  match Yyjson.float_value value with
  | Some f -> f
  | None -> fail ~expected:"number" value
;;

(* A decimal arrives as a JSON string and is kept exact: it cannot be scaled
   here, because a price's scale is fixed by its destination and a
   quantity's arrives at runtime from the instrument. See {!Decimal}.

   Read where yyjson holds the string, which builds the immediate form
   without copying the string or allocating anything. Only a decimal that
   does not pack takes the slow path -- a boxed one, or a refusal, which is
   also the path that can say what was found. The two apply the same rule
   (see test_jsondec). *)
let decimal value =
  let p = Yyjson.packed_decimal value in
  if p <> Yyjson.not_a_packed_decimal
  then Decimal.unsafe_of_packed p
  else (
    match Yyjson.string_value value with
    | None -> fail ~expected:"decimal string" value
    | Some s ->
      (match Decimal.of_string s with
       | Some d -> d
       | None ->
         refuse { path = []; expected = "decimal string"; actual = sprintf "%S" s }))
;;

(* [Yyjson.int64_value] already refuses a real and an unsigned value above
   Int64.max_int, so the distinction is reported rather than wrapped. *)
let int64 value =
  match Yyjson.int64_value value with
  | Some i -> i
  | None ->
    (match Yyjson.typ value with
     | Yyjson.Num -> fail ~expected:"integer representable as int64" value
     | _ -> fail ~expected:"integer" value)
;;

let uint64 value =
  match Yyjson.uint64_value value with
  | Some i -> i
  | None ->
    (match Yyjson.typ value with
     | Yyjson.Num -> fail ~expected:"non-negative integer" value
     | _ -> fail ~expected:"integer" value)
;;

let int value =
  match Int64.to_int (int64 value) with
  | Some i -> i
  | None -> fail ~expected:"integer representable as an OCaml int" value
;;

let null value =
  match Yyjson.typ value with
  | Yyjson.Null -> ()
  | _ -> fail ~expected:"null" value
;;

(* Venues send epoch times as bare integers without stating the unit:
   Binance uses milliseconds on almost every stream and microseconds on a
   few. The Json_encoding converter this replaces ([Encodings.time_auto])
   picks by magnitude, reading anything past the year 3000 expressed in
   milliseconds as microseconds instead. This has to agree with it exactly,
   or a generated decoder and the encoding it replaces would disagree on
   every timestamp of a stream that has not been migrated yet.

   Unlike that one, the value never passes through a float. *)
let microseconds_above = 32_503_680_000_000L

(* The bound is checked on the input, before the multiply. Checking the
   product instead does not work: a large enough value overflows the int64
   multiply and wraps into something that fits, so it would decode to a
   plausible-looking wrong time rather than be refused. *)
let timestamp value =
  match Yyjson.int64_value value with
  | None -> fail ~expected:"integer timestamp" value
  | Some i ->
    let factor = if Int64.( < ) i microseconds_above then 1_000_000L else 1_000L in
    let bound = Int64.( / ) (Int64.of_int Int.max_value) factor in
    if Int64.( > ) i bound || Int64.( < ) i (Int64.neg bound)
    then fail ~expected:"timestamp representable as an OCaml int" value
    else Time_ns.of_int_ns_since_epoch (Int64.to_int_exn (Int64.( * ) i factor))
;;

let const_string expected value =
  match Yyjson.string_value value with
  | Some s when String.equal s expected -> ()
  | Some s ->
    refuse { path = []; expected = sprintf "%S" expected; actual = sprintf "%S" s }
  | None -> fail ~expected:(sprintf "%S" expected) value
;;

(* A closed set of strings, and the discriminated union built on top of it.
   Both report the whole set on a mismatch: a venue that adds a case is the
   expected reason for one of these to fail, and the error has to say what
   was understood for that to be diagnosable from a log line alone. *)
let one_of cases =
  String.concat ~sep:" | " (List.map cases ~f:(fun (name, _) -> sprintf "%S" name))
;;

let enum_string cases value =
  match Yyjson.string_value value with
  | None -> fail ~expected:(one_of cases) value
  | Some s ->
    (match List.Assoc.find cases s ~equal:String.equal with
     | Some x -> x
     | None -> refuse { path = []; expected = one_of cases; actual = sprintf "%S" s })
;;

(* Structure *)

let nullable decode value =
  match Yyjson.typ value with
  | Yyjson.Null -> None
  | _ -> Some (decode value)
;;

(* One handler for the whole array rather than one per element: the index
   the fold had reached is what a failure needs, and it is there when the
   exception arrives. *)
let list decode value =
  let index = ref 0 in
  let step acc element =
    let x = decode element in
    incr index;
    x :: acc
  in
  match Yyjson.arr_fold value ~init:[] ~f:step with
  | None -> fail ~expected:"array" value
  | Some reversed -> List.rev reversed
  | exception Refused e -> raise_notrace (in_index !index e)
;;

(* A positional array — a venue's [price, quantity] level, say — where each
   position has its own type and the length is part of the contract. A book
   of 20 levels a side decodes 40 of these per frame, so how the positions
   are reached matters. Copying each level into an intermediate array first
   was the largest cost of a depth decode. Indexing each position instead
   re-checked the array's type and length every time; a cursor checks them
   once and steps, which decoded a 40-level book in 1600 ns against 1850. *)
let wrong_length value ~expected ~got =
  let actual =
    match got with
    | None -> type_name value
    | Some n -> sprintf "array of %d" n
  in
  refuse { path = []; expected = sprintf "array of %d" expected; actual }
;;

(* Only called once the length is known, so the element is always there. *)
let[@inline] position decode cursor i =
  let element = Option.value_exn (Yyjson.arr_cursor_next cursor) in
  try decode element with
  | Refused e -> raise_notrace (in_index i e)
;;

let tuple2 fa fb value =
  match Yyjson.arr_cursor value with
  | None -> wrong_length value ~expected:2 ~got:None
  | Some c when Yyjson.arr_remaining c <> 2 ->
    wrong_length value ~expected:2 ~got:(Some (Yyjson.arr_remaining c))
  | Some c ->
    let a = position fa c 0 in
    let b = position fb c 1 in
    a, b
;;

(* A [price, quantity] level, the one tuple a book decodes dozens of times a
   message. Both decimals are read off the array in place, so the tuple is
   the only allocation. Anything else -- a boxed decimal, a wrong length, a
   refusal -- goes through [tuple2], which decides the same values and says
   the same things about what it found. *)
let decimal_pair value =
  let a = Yyjson.packed_decimal_at value ~length:2 0 in
  let b = Yyjson.packed_decimal_at value ~length:2 1 in
  if a <> Yyjson.not_a_packed_decimal && b <> Yyjson.not_a_packed_decimal
  then Decimal.unsafe_of_packed a, Decimal.unsafe_of_packed b
  else tuple2 decimal decimal value
;;

let tuple3 fa fb fc value =
  match Yyjson.arr_cursor value with
  | None -> wrong_length value ~expected:3 ~got:None
  | Some c when Yyjson.arr_remaining c <> 3 ->
    wrong_length value ~expected:3 ~got:(Some (Yyjson.arr_remaining c))
  | Some c ->
    let a = position fa c 0 in
    let b = position fb c 1 in
    let c = position fc c 2 in
    a, b, c
;;

(* An [action, price, size] level as Deribit writes a book: a string and two
   JSON numbers. The numbers are read where yyjson holds them and arrive
   unboxed, so what is allocated is the tuple, its two boxed floats and the
   string, not a cursor, an option and a handle per position. Anything the
   fast path cannot vouch for -- another length, a position of another type,
   a freed document -- goes through [tuple3], which decides the same values
   and says the same things about what it found. *)
let string_float_float value =
  let price = Yyjson.float_at value ~length:3 1 in
  let size = Yyjson.float_at value ~length:3 2 in
  if Float.is_nan price || Float.is_nan size
  then tuple3 string float float value
  else (
    match Yyjson.string_at value ~length:3 0 with
    | Some action -> action, price, size
    | None -> tuple3 string float float value)
;;

let tuple4 fa fb fc fd value =
  match Yyjson.arr_cursor value with
  | None -> wrong_length value ~expected:4 ~got:None
  | Some c when Yyjson.arr_remaining c <> 4 ->
    wrong_length value ~expected:4 ~got:(Some (Yyjson.arr_remaining c))
  | Some c ->
    let a = position fa c 0 in
    let b = position fb c 1 in
    let c2 = position fc c 2 in
    let d = position fd c 3 in
    a, b, c2, d
;;

(* Sized from the array's length and filled as the elements are stepped, so
   the only allocation per element is what [decode] returns. The result
   array is created from the first decoded element, which is what makes
   this work for any element type, floats included. *)
let array decode value =
  match Yyjson.arr_length value with
  | None -> fail ~expected:"array" value
  | Some 0 -> [||]
  | Some n ->
    let decoded = ref [||] in
    (* The fold's own accumulator is lost with the exception, so the index
       a failure happened at is kept beside it. *)
    let reached = ref 0 in
    let step i element =
      reached := i;
      let x = decode element in
      if i = 0 then decoded := Array.create ~len:n x else !decoded.(i) <- x;
      i + 1
    in
    (match Yyjson.arr_fold value ~init:0 ~f:step with
     | _ -> !decoded
     | exception Refused e -> raise_notrace (in_index !reached e))
;;

(* Member shorthands *)

let req cursor key decode =
  let value = required cursor key in
  try decode value with
  | Refused e -> raise_notrace (in_field key e)
;;

let opt cursor key decode =
  match optional cursor key with
  | None -> None
  | Some value ->
    (try Some (decode value) with
     | Refused e -> raise_notrace (in_field key e))
;;

(* A discriminated union. The case decoder is handed the whole object rather
   than what is left after the discriminator was read, so a generated case
   decoder is the same function whether it is reached through a union or
   used on its own; it re-checks the discriminator as its own [const], which
   costs one extra member lookup per message.

   An absent discriminator and an unrecognised one are both errors naming
   the member, so a venue adding a case fails loudly at the frame that
   introduced it instead of decoding as something else. *)
let union ~discriminator cases value =
  let tag = req (cursor value) discriminator string in
  match List.Assoc.find cases tag ~equal:String.equal with
  | Some decode -> decode value
  | None ->
    refuse
      { path = [ Field discriminator ]
      ; expected = one_of cases
      ; actual = sprintf "%S" tag
      }
;;

(* Entry point *)

let of_string decode payload =
  match Yyjson.of_string payload with
  | exception Failure msg -> Error { path = []; expected = "valid JSON"; actual = msg }
  | doc ->
    Exn.protect
      ~f:(fun () -> run decode (Yyjson.value_of_doc doc))
      ~finally:(fun () -> Yyjson.free_doc doc)
;;
