open Core

(** A market data mapping: what the frames of a wire schema become, checked against
    the schema's {!Ir}.

    The IR describes the wire and nothing else, so what a consumer makes of a
    message is stated beside the schema, as a metadata projection is
    ({!Meta}). A mapping selects the frames it handles ([when_]), names the
    few values the lane needs from them ([meta]) and describes the records
    ([records]). It is checked in full against the schema: a path to a member
    the schema does not declare, a side the schema allows and the mapping does
    not translate, a field that is not the type its destination needs, all
    refuse the mapping and name the field. Paths are wire names, as a
    projection's are, which is what lets a mapping be read against the
    venue's documentation.

    The conventions every record shares (the scaling, the layouts) belong to the destination and are not spelled in a mapping; see
    doc/jsondec-gen-md-backend.md. *)

type segment =
  | Member of string
  | Index of int (** the element at a position; absent if the array is shorter *)
  | Each (** every element of an array: a ["*"] *)
[@@deriving sexp_of, equal]

type path = segment list [@@deriving sexp_of, equal]

type token =
  | Lit of string
  | Digits (** one or more decimal digits *)
  | Rest (** whatever follows; last in a pattern *)
[@@deriving sexp_of]

type matcher =
  | Equals of string
  | Starts_with of string list (** with any of them *)
  | Matches of token list
[@@deriving sexp_of]

type when_ =
  { path : path
  ; matcher : matcher
  }
[@@deriving sexp_of]

type read =
  | String
  | Int
  | Digits (** a string of decimal digits, read as an integer *)
[@@deriving sexp_of, equal]

(** An integer the venue sends either as one or as a string of digits (OKX
    sends nearly every number as a string); which, the schema says. *)
type num =
  { path : path
  ; digits : bool
  }
[@@deriving sexp_of]

(** What a record's transit is measured from. *)
type transit =
  | Event_time (** the record's own time: the venue stamps nothing else *)
  | Time_from of num (** an envelope time *)
[@@deriving sexp_of]

type reduce =
  | Min
  | Max
  | First
  | Last
[@@deriving sexp_of, equal]

type meta_field =
  { name : string
  ; path : path
  ; read : read
  ; reduce : reduce option
  ; default : string option (** what an absent string reads as *)
  ; optional : bool
    (** an integer then comes with a presence flag, a string as a null
        pointer *)
  ; values : string list option (** the strings a schema enum allows *)
  }
[@@deriving sexp_of]

type trade =
  { each : path (** to the array of fills, ending in [Each] *)
  ; price : path
  ; size : path
  ; side : path
  ; side_map : (string * char) list
  ; ts_event : num
  ; sequence : num
  ; transit_from : transit
  }
[@@deriving sexp_of]

(** How a book message says it is a snapshot: a member of an enum, with what an
    absent member reads as. *)
type snapshot =
  { path : path
  ; equals : string
  ; default : bool
  }
[@@deriving sexp_of]

(** What a level says is done to it, for a venue that says so (Deribit). *)
type action =
  { index : int
  ; removes : string list (** the level is gone, whatever its size *)
  ; sets : string list
  }
[@@deriving sexp_of]

type book =
  { sides : (path * char) list
  ; price_index : int
  ; size_index : int
  ; numbers : bool (** prices and sizes are JSON numbers, not strings *)
  ; action : action option
  ; snapshot : snapshot option
    (** [None] for a venue whose messages are always deltas (Binance's diff
        depth): none ever replaces the book *)
  ; ts_event : num list (** the first one present *)
  ; first_id : num
  ; first_id_delta : (num * int) option
    (** what a delta's first id is, where it is not [first_id]: the number plus
        a constant *)
  ; last_id : num
  ; transit_from : transit
  }
[@@deriving sexp_of]

type best_level =
  { path : path (** to the array of levels, best first *)
  ; price_index : int
  ; size_index : int
  ; count_index : int option (** a level with no count reads as zero *)
  ; count_digits : bool
  }
[@@deriving sexp_of]

type quote_side =
  | Best_level of best_level
  | Members of
      { price : path
      ; size : path
      } (** two JSON numbers; a size of zero is a side with no order *)
[@@deriving sexp_of]

type quote =
  { bid : quote_side
  ; ask : quote_side
  ; ts_event : num list (** the first one present *)
  ; sequence : num option
  ; transit_from : transit
  }
[@@deriving sexp_of]

(** A number of an option's ticker. Each is a member the venue may leave out of a
    message, or send as null, to say it has not changed. *)
type option_field =
  | Mark_px
  | Forward_px
  | Index_px
  | Open_interest
  | Volume
  | Bid_px
  | Bid_qty
  | Ask_px
  | Ask_qty
  | Delta
  | Gamma
  | Vega
  | Theta
  | Rho
  | Mark_iv
  | Bid_iv
  | Ask_iv
[@@deriving sexp_of, equal, enumerate]

(** What a venue computes of an option, sent whole once and then as changes. Unlike
    the other records it is not made from one frame alone: the reader keeps, for each
    option, what the frames so far have said. *)
type option_ticker =
  { replaces : snapshot (** whether a frame is the whole ticker, or a change *)
  ; is_option : path
    (** the member a whole ticker has if it is an option's: other instruments' share
        the channel *)
  ; fields : (option_field * path) list (** one not mapped is always absent *)
  ; greeks_scale : int
  ; iv_scale : int
  ; ts_event : num
  ; transit_from : transit
  }
[@@deriving sexp_of]

(** Trades of options and of other instruments, each naming its own: a frame may hold
    several instruments'. The reader takes them out of the frame, and each is then a
    message of its own. Prices and sizes are JSON numbers. *)
type fills =
  { each : path (** to the array of fills, ending in [Each] *)
  ; symbol : path
  ; is_option : path (** the member an option's has *)
  ; price : path
  ; size : path
  ; side : path
  ; side_map : (string * char) list
  ; mark_px : path
  ; index_px : path
  ; iv : path
  ; iv_scale : int
  ; block : path (** the member a block trade has *)
  ; combo : path (** the member the leg of a combo has *)
  ; ts_event : num
  ; sequence : num
  }
[@@deriving sexp_of]

type records =
  | Trade of trade
  | Fills of fills
  | Book of book
  | Quote of quote
  | Option_ticker of option_ticker
[@@deriving sexp_of]

type t =
  { name : string
  ; schema : string (** the schema file the mapping names *)
  ; when_ : when_
  ; meta : meta_field list
  ; records : records
  }
[@@deriving sexp_of]

type error = Meta.error

let to_string_hum = Meta.to_string_hum
let errf = Meta.errf

(* {1 The mapping file} *)

type spec_meta =
  { s_name : string
  ; s_path : path
  ; s_read : string option
  ; s_reduce : string option
  ; s_default : string option
  }

type spec_when =
  { w_path : path
  ; w_equals : string option
  ; w_starts_with : string list option
  ; w_matches : string option
  }

let refuse_here expected actual =
  Jsonx.Dec.refuse { Jsonx.Dec.path = []; expected; actual }
;;

let segment : segment Jsonx.Dec.decoder =
  fun v ->
  match Yyjson.string_value v with
  | Some "*" -> Each
  | Some s -> Member s
  | None ->
    (match Yyjson.int64_value v with
     | Some i when Int64.(i >= 0L) -> Index (Int64.to_int_exn i)
     | _ -> refuse_here "a member name, \"*\" or a position" (Jsonx.Dec.type_name v))
;;

let path : path Jsonx.Dec.decoder = Jsonx.Dec.list segment

let known v keys =
  (* A key the mapping does not know is a mistake, not an extension: the
     generator refuses it, as it refuses an unknown schema keyword. *)
  List.iter (Jsonx.Dec.members v) ~f:(fun (k, _) ->
    if not (List.mem keys k ~equal:String.equal)
    then
      refuse_here
        (sprintf "one of %s" (String.concat ~sep:", " keys))
        (sprintf "the key %S" k))
;;

let decode_meta : spec_meta Jsonx.Dec.decoder =
  fun v ->
  known v [ "name"; "path"; "read"; "reduce"; "default" ];
  let c = Jsonx.Dec.cursor v in
  { s_name = Jsonx.Dec.req c "name" Jsonx.Dec.string
  ; s_path = Jsonx.Dec.req c "path" path
  ; s_read = Jsonx.Dec.opt c "read" Jsonx.Dec.string
  ; s_reduce = Jsonx.Dec.opt c "reduce" Jsonx.Dec.string
  ; s_default = Jsonx.Dec.opt c "default" Jsonx.Dec.string
  }
;;

let one_or_more : string list Jsonx.Dec.decoder =
  fun v ->
  match Yyjson.string_value v with
  | Some s -> [ s ]
  | None -> Jsonx.Dec.list Jsonx.Dec.string v
;;

let decode_when : spec_when Jsonx.Dec.decoder =
  fun v ->
  known v [ "path"; "equals"; "starts_with"; "matches" ];
  let c = Jsonx.Dec.cursor v in
  { w_path = Jsonx.Dec.req c "path" path
  ; w_equals = Jsonx.Dec.opt c "equals" Jsonx.Dec.string
  ; w_starts_with = Jsonx.Dec.opt c "starts_with" one_or_more
  ; w_matches = Jsonx.Dec.opt c "matches" Jsonx.Dec.string
  }
;;

let decode_spec =
  fun v ->
  known v [ "name"; "schema"; "description"; "when"; "meta"; "records" ];
  let c = Jsonx.Dec.cursor v in
  let name = Jsonx.Dec.req c "name" Jsonx.Dec.string in
  let schema = Jsonx.Dec.req c "schema" Jsonx.Dec.string in
  let when_ = Jsonx.Dec.req c "when" decode_when in
  let meta = Jsonx.Dec.req c "meta" (Jsonx.Dec.list decode_meta) in
  let records = Jsonx.Dec.req c "records" Fn.id in
  name, schema, when_, meta, records
;;

(* {1 Checking against the IR} *)

let int_like (shape : Ir.shape) =
  match shape with
  | Scalar (Int | Int64 | Timestamp) -> true
  | _ -> false
;;

let string_like (shape : Ir.shape) =
  match shape with
  | Scalar String | Enum_string _ | Const_string _ -> true
  | _ -> false
;;

(* Walk [path] through [shape]: whether every member on it is required, whether
   it crosses an array, and what is at the end. A position in an array counts
   as required, the way the lane treats it: the first fill of a push that has
   none is not a push it can name. *)
let rec walk ir shape (path : path) ~required ~crosses =
  let open Result.Let_syntax in
  let%bind shape = Meta.resolve ir shape in
  match path, shape with
  | [], leaf -> Ok (required, crosses, leaf)
  | Each :: rest, Ir.Array elt ->
    if crosses
    then errf "crosses two arrays, which a path may not"
    else walk ir elt rest ~required ~crosses:true
  | Each :: _, _ -> errf "\"*\" where the schema has no array"
  | Index _ :: rest, Ir.Array elt -> walk ir elt rest ~required ~crosses
  | Index i :: rest, Ir.Tuple shapes ->
    (match List.nth shapes i with
     | Some s -> walk ir s rest ~required ~crosses
     | None -> errf "position %d where the schema's tuple has %d" i (List.length shapes))
  | Index _ :: _, _ -> errf "a position where the schema has no array"
  | Member m :: rest, Ir.Object fields ->
    (match List.find fields ~f:(fun f -> String.equal f.json_name m) with
     | None -> errf "the schema declares no member %S here" m
     | Some f ->
       walk
         ir
         f.shape
         rest
         ~required:(required && Ir.equal_presence f.presence Required)
         ~crosses)
  | Member m :: _, _ -> errf "member %S where the schema has no object" m
;;

let leaf ir (root : Ir.shape) path = walk ir root path ~required:true ~crosses:false

let in_ what r =
  Result.map_error r ~f:(fun ({ message } : Meta.error) ->
    ({ message = sprintf "%s: %s" what message } : Meta.error))
;;

let reduce_of_string = function
  | "min" -> Ok Min
  | "max" -> Ok Max
  | "first" -> Ok First
  | "last" -> Ok Last
  | s -> errf "unknown reduce %S (min, max, first or last)" s
;;

let enum_values (shape : Ir.shape) =
  match shape with
  | Enum_string l -> Some l
  | Const_string s -> Some [ s ]
  | _ -> None
;;

let check_meta ir (s : spec_meta) =
  let open Result.Let_syntax in
  in_
    (sprintf "meta %S" s.s_name)
    (let%bind name = Meta.identifier "field name" s.s_name in
     let%bind read =
       match s.s_read with
       | None | Some "string" -> Ok String
       | Some "int" -> Ok Int
       | Some "digits" -> Ok Digits
       | Some r -> errf "unknown read %S (string, int or digits)" r
     in
     let%bind reduce =
       match s.s_reduce with
       | None -> Ok None
       | Some r -> Result.map (reduce_of_string r) ~f:Option.some
     in
     let%bind required, crosses, leaf = leaf ir ir.root s.s_path in
     let%bind () =
       match read, leaf with
       | String, l when string_like l -> Ok ()
       | Int, l when int_like l -> Ok ()
       | Digits, Scalar String -> Ok ()
       | _ -> errf "cannot be read as %s" (Sexp.to_string (sexp_of_read read))
     in
     let%bind () =
       match crosses, reduce, read with
       | true, None, _ -> errf "crosses an array, so it needs a reduce"
       | false, Some _, _ -> errf "crosses no array, so it takes no reduce"
       | true, Some (Min | Max), String -> errf "a string reduces with first or last only"
       | _ -> Ok ()
     in
     let%bind () =
       match s.s_default, read with
       | None, _ -> Ok ()
       | Some _, (Int | Digits) -> errf "an integer has no default"
       | Some _, String when required && not crosses ->
         errf "has a default but the schema requires it"
       | Some d, String ->
         (match enum_values leaf with
          | Some vs when not (List.mem vs d ~equal:String.equal) ->
            errf "the default %S is not one the schema allows" d
          | _ -> Ok ())
     in
     Ok
       { name
       ; path = s.s_path
       ; read
       ; reduce
       ; default = s.s_default
       ; optional = ((not required) || crosses) && Option.is_none s.s_default
       ; values = enum_values leaf
       })
;;

(* A pattern is literal text, [<digits>], and a trailing [*]. *)
let tokens_of_pattern p =
  let n = String.length p in
  let rec go i lit acc =
    let flush () = if String.is_empty lit then acc else Lit lit :: acc in
    if i >= n
    then Ok (List.rev (flush ()))
    else if Char.equal p.[i] '*'
    then
      if i = n - 1
      then Ok (List.rev (Rest :: flush ()))
      else errf "a * only ends a pattern"
    else if String.is_prefix (String.drop_prefix p i) ~prefix:"<digits>"
    then go (i + 8) "" (Digits :: flush ())
    else go (i + 1) (lit ^ String.make 1 p.[i]) acc
  in
  match go 0 "" [] with
  | Ok [] -> errf "an empty pattern"
  | r -> r
;;

let check_when ir (w : spec_when) =
  let open Result.Let_syntax in
  in_
    "when"
    (let%bind required, crosses, l = leaf ir ir.root w.w_path in
     let%bind () =
       if string_like l then Ok () else errf "the frames are told apart by a string"
     in
     let%bind () =
       if required && not crosses
       then Ok ()
       else errf "the member that selects a mapping must be required"
     in
     let%bind matcher =
       match w.w_equals, w.w_starts_with, w.w_matches with
       | Some p, None, None when not (String.is_empty p) -> Ok (Equals p)
       | Some _, None, None -> errf "an empty equals"
       | None, Some (_ :: _ as ps), None when not (List.exists ps ~f:String.is_empty) ->
         Ok (Starts_with ps)
       | None, Some _, None -> errf "an empty starts_with"
       | None, None, Some p -> Result.map (tokens_of_pattern p) ~f:(fun t -> Matches t)
       | None, None, None -> errf "needs equals, starts_with or matches"
       | _ -> errf "takes one of equals, starts_with and matches"
     in
     Ok { path = w.w_path; matcher })
;;

(* {1 Records} *)

let member v key = Option.bind (Yyjson.obj_get v key) ~f:Option.some

let get what v key =
  match member v key with
  | Some x -> Ok x
  | None -> errf "%s has no %S" what key
;;

let only what v keys =
  match Jsonx.Dec.run (fun v -> known v keys) v with
  | Ok () -> Ok ()
  | Error e -> errf "%s: %s" what (Jsonx.Dec.to_string_hum e)
;;

let decode what d v =
  Result.map_error (Jsonx.Dec.run d v) ~f:(fun e ->
    ({ message = sprintf "%s: %s" what (Jsonx.Dec.to_string_hum e) } : Meta.error))
;;

let path_of what v key =
  let open Result.Let_syntax in
  let%bind x = get what v key in
  decode (sprintf "%s.%s" what key) path x
;;

let string_of what v key =
  let open Result.Let_syntax in
  let%bind x = get what v key in
  decode (sprintf "%s.%s" what key) Jsonx.Dec.string x
;;

let opt_string_of what v key =
  match member v key with
  | None -> Ok None
  | Some x ->
    Result.map (decode (sprintf "%s.%s" what key) Jsonx.Dec.string x) ~f:Option.some
;;

let int_of what v key =
  let open Result.Let_syntax in
  let%bind x = get what v key in
  decode (sprintf "%s.%s" what key) Jsonx.Dec.int x
;;

(* A field of a record: a path, and the leaf it reaches, relative to [base]
   (the array element a fill is) or to the root. *)
let record_leaf ir ~base ~what path =
  let open Result.Let_syntax in
  let%bind required, crosses, l =
    match base with
    | Some shape -> walk ir shape path ~required:true ~crosses:false
    | None -> leaf ir ir.root path
  in
  if crosses
  then errf "%s crosses an array" what
  else if not required
  then errf "%s is optional in the schema, and a record cannot be written without it" what
  else Ok l
;;

let unit_ms what v =
  let open Result.Let_syntax in
  let%bind u = string_of what v "unit" in
  if String.equal u "ms" then Ok () else errf "%s: unit %S (only ms)" what u
;;

let single_char what s =
  if String.length s = 1 then Ok s.[0] else errf "%s: %S is not one character" what s
;;

(* An integer field of a record: one the venue sent as an integer, or as a string
   of digits, as the schema says. *)
let num_of ir ~base ~what path =
  let open Result.Let_syntax in
  let%bind l = record_leaf ir ~base ~what path in
  if int_like l
  then Ok { path; digits = false }
  else (
    match l with
    | Scalar String -> Ok { path; digits = true }
    | _ -> errf "%s must be an integer, or a string of digits" what)
;;

(* What a transit is measured from: the record's own time, or an envelope's. *)
let transit_of ir v =
  let open Result.Let_syntax in
  match Yyjson.string_value v with
  | Some "ts_event" -> Ok Event_time
  | Some s -> errf "transit_from: %S (the string form is \"ts_event\")" s
  | None ->
    let%bind () = only "transit_from" v [ "path"; "unit" ] in
    let%bind () = unit_ms "transit_from" v in
    let%bind p = path_of "transit_from" v "path" in
    let%map n = num_of ir ~base:None ~what:"transit_from" p in
    Time_from n
;;

(* The same, for a field the schema may leave out: the record then needs the
   frame to have it, and the reader declines one that does not. For the rule
   that gives a delta its first id. *)
let num_optional ir ~what path =
  let open Result.Let_syntax in
  let%bind _, crosses, l = leaf ir ir.root path in
  if crosses
  then errf "%s crosses an array" what
  else if int_like l
  then Ok { path; digits = false }
  else (
    match l with
    | Scalar String -> Ok { path; digits = true }
    | _ -> errf "%s must be an integer, or a string of digits" what)
;;

(* The event time of a record: one path, or the first of several that is there
   (the matching engine's time where a frame has one, the envelope's where it
   does not). Every candidate is an integer, or a string of digits, in
   milliseconds; the last must be required, so that there is always a time. *)
let ts_sources ir tv =
  let open Result.Let_syntax in
  let%bind () = only "ts_event" tv [ "path"; "first_of"; "unit" ] in
  let%bind () = unit_ms "ts_event" tv in
  let%bind paths =
    match member tv "path", member tv "first_of" with
    | Some _, None ->
      let%map p = path_of "ts_event" tv "path" in
      [ p ]
    | None, Some f -> decode "ts_event.first_of" (Jsonx.Dec.list path) f
    | None, None -> errf "ts_event needs a path or first_of"
    | Some _, Some _ -> errf "ts_event takes a path or first_of, not both"
  in
  let%bind () =
    if List.is_empty paths then errf "ts_event: first_of is empty" else Ok ()
  in
  let%bind nums =
    List.map paths ~f:(fun p ->
      let%bind _, crosses, l = leaf ir ir.root p in
      if crosses
      then errf "ts_event: a path may not cross an array"
      else if int_like l
      then Ok { path = p; digits = false }
      else (
        match l with
        | Scalar String -> Ok { path = p; digits = true }
        | _ -> errf "ts_event: each must be an integer, or a string of digits"))
    |> Result.all
  in
  let%bind required, _, _ = leaf ir ir.root (List.last_exn paths) in
  let%map () =
    if required then Ok () else errf "ts_event: the last candidate must be required"
  in
  nums
;;

(* The array of fills, and what it holds. *)
let each_of ir v =
  let open Result.Let_syntax in
  let%bind each = path_of "records" v "each" in
  let%bind _, crosses, element = leaf ir ir.root each in
  let%bind () =
    match List.last each, crosses with
    | Some Each, true -> Ok ()
    | _ -> errf "each must name an array, ending in \"*\""
  in
  match%bind Meta.resolve ir element with
  | Ir.Object _ -> Ok (each, element)
  | _ -> errf "each must reach objects"
;;

(* The side of a fill: every value the schema allows, as a letter. *)
let side_of ir ~base v =
  let open Result.Let_syntax in
  let%bind side_v = get "records" v "side" in
  let%bind () = only "side" side_v [ "path"; "map" ] in
  let%bind p = path_of "side" side_v "path" in
  let%bind l = record_leaf ir ~base ~what:"side" p in
  let%bind allowed =
    match enum_values l with
    | Some vs -> Ok vs
    | None -> errf "side must be an enum in the schema"
  in
  let%bind m = get "side" side_v "map" in
  let%bind pairs = decode "side.map" Jsonx.Dec.members m in
  let letter (k, x) =
    let%bind s = decode (sprintf "side.map.%s" k) Jsonx.Dec.string x in
    let%bind c = single_char "side.map" s in
    if Char.equal c 'B' || Char.equal c 'A'
    then Ok (k, c)
    else errf "side.map: %S is not B or A" s
  in
  let%bind mapped = List.map pairs ~f:letter |> Result.all in
  let keys = List.map mapped ~f:fst |> List.sort ~compare:String.compare in
  let want = List.sort allowed ~compare:String.compare in
  if [%equal: string list] keys want
  then Ok (p, mapped)
  else
    errf
      "side.map translates %s and the schema allows %s"
      (String.concat ~sep:"/" keys)
      (String.concat ~sep:"/" want)
;;

(* A JSON number the schema lets the venue leave out or send as null. *)
let check_number ?base ir ~what path =
  let open Result.Let_syntax in
  let%bind _, crosses, l =
    match base with
    | Some shape -> walk ir shape path ~required:true ~crosses:false
    | None -> leaf ir ir.root path
  in
  if crosses
  then errf "%s crosses an array" what
  else (
    match l with
    | Scalar Float | Nullable (Scalar Float) -> Ok ()
    | _ -> errf "%s must be a number" what)
;;

let check_trade ir v =
  let open Result.Let_syntax in
  let%bind () =
    only
      "records"
      v
      [ "kind"; "each"; "price"; "size"; "side"; "ts_event"; "sequence"; "transit_from" ]
  in
  let%bind each, element = each_of ir v in
  let base = Some element in
  let%bind price_v = get "records" v "price" in
  let%bind size_v = get "records" v "size" in
  let%bind ts_v = get "records" v "ts_event" in
  let%bind seq_v = get "records" v "sequence" in
  let%bind transit_v = get "records" v "transit_from" in
  let%bind price =
    let%bind () = only "price" price_v [ "path"; "scale" ] in
    let%bind scale = string_of "price" price_v "scale" in
    let%bind () =
      if String.equal scale "price" then Ok () else errf "price: scale %S" scale
    in
    let%bind p = path_of "price" price_v "path" in
    let%bind l = record_leaf ir ~base ~what:"price" p in
    match l with
    | Scalar Decimal -> Ok p
    | _ -> errf "price must be a decimal"
  in
  let%bind size =
    let%bind () = only "size" size_v [ "path"; "scale" ] in
    let%bind scale = string_of "size" size_v "scale" in
    let%bind () =
      if String.equal scale "qty" then Ok () else errf "size: scale %S" scale
    in
    let%bind p = path_of "size" size_v "path" in
    let%bind l = record_leaf ir ~base ~what:"size" p in
    match l with
    | Scalar Decimal -> Ok p
    | _ -> errf "size must be a decimal"
  in
  let%bind side, side_map = side_of ir ~base v in
  let%bind ts_event =
    let%bind () = only "ts_event" ts_v [ "path"; "unit" ] in
    let%bind () = unit_ms "ts_event" ts_v in
    let%bind p = path_of "ts_event" ts_v "path" in
    num_of ir ~base ~what:"ts_event" p
  in
  let%bind sequence =
    let%bind () = only "sequence" seq_v [ "path" ] in
    let%bind p = path_of "sequence" seq_v "path" in
    num_of ir ~base ~what:"sequence" p
  in
  let%bind transit_from = transit_of ir transit_v in
  Ok (Trade { each; price; size; side; side_map; ts_event; sequence; transit_from })
;;

let check_fills ir v =
  let open Result.Let_syntax in
  let%bind () =
    only
      "records"
      v
      [ "kind"
      ; "each"
      ; "symbol"
      ; "is_option"
      ; "price"
      ; "size"
      ; "side"
      ; "mark_px"
      ; "index_px"
      ; "iv"
      ; "iv_scale"
      ; "block"
      ; "combo"
      ; "ts_event"
      ; "sequence"
      ; "transit_from"
      ]
  in
  let%bind each, element = each_of ir v in
  let base = Some element in
  let required what ok ~says =
    let%bind p = path_of "records" v what in
    let%bind l = record_leaf ir ~base ~what p in
    if ok l then Ok p else errf "%s must be %s" what says
  in
  let is_number : Ir.shape -> bool = function
    | Scalar Float -> true
    | _ -> false
  in
  let number what =
    let%bind p = path_of "records" v what in
    let%map () = check_number ~base:element ir ~what p in
    p
  in
  let present what =
    let%bind p = path_of "records" v what in
    let%bind _, crosses, _ = walk ir element p ~required:true ~crosses:false in
    if crosses then errf "%s crosses an array" what else Ok p
  in
  let%bind symbol = required "symbol" string_like ~says:"a string" in
  let%bind is_option = present "is_option" in
  let%bind price = required "price" is_number ~says:"a number" in
  let%bind size = required "size" is_number ~says:"a number" in
  let%bind side, side_map = side_of ir ~base v in
  let%bind mark_px = number "mark_px" in
  let%bind index_px = number "index_px" in
  let%bind iv = number "iv" in
  let%bind iv_scale = int_of "records" v "iv_scale" in
  let%bind block = present "block" in
  let%bind combo = present "combo" in
  let%bind ts_event =
    let%bind ts_v = get "records" v "ts_event" in
    let%bind () = only "ts_event" ts_v [ "path"; "unit" ] in
    let%bind () = unit_ms "ts_event" ts_v in
    let%bind p = path_of "ts_event" ts_v "path" in
    num_of ir ~base ~what:"ts_event" p
  in
  let%bind sequence =
    let%bind seq_v = get "records" v "sequence" in
    let%bind () = only "sequence" seq_v [ "path" ] in
    let%bind p = path_of "sequence" seq_v "path" in
    num_of ir ~base ~what:"sequence" p
  in
  let%bind () =
    match%bind get "records" v "transit_from" >>= transit_of ir with
    | Event_time -> Ok ()
    | Time_from _ -> errf "transit_from of fills is \"ts_event\""
  in
  Ok
    (Fills
       { each
       ; symbol
       ; is_option
       ; price
       ; size
       ; side
       ; side_map
       ; mark_px
       ; index_px
       ; iv
       ; iv_scale
       ; block
       ; combo
       ; ts_event
       ; sequence
       })
;;

let check_snapshot ir v key =
  let open Result.Let_syntax in
  let%bind snap_v = get "records" v key in
  let%bind () = only key snap_v [ "path"; "equals"; "default" ] in
  let%bind p = path_of key snap_v "path" in
  let%bind equals = string_of key snap_v "equals" in
  let%bind d = get key snap_v "default" in
  let%bind default = decode (key ^ ".default") Jsonx.Dec.bool d in
  let%bind required, _, l = leaf ir ir.root p in
  let%bind () =
    match enum_values l with
    | Some vs when List.mem vs equals ~equal:String.equal -> Ok ()
    | Some _ -> errf "%s: the schema does not allow %S" key equals
    | None -> errf "%s must be an enum in the schema" key
  in
  if required && default
  then errf "%s: a default is for a member the schema leaves optional" key
  else Ok { path = p; equals; default }
;;

let check_book ir v =
  let open Result.Let_syntax in
  let%bind () =
    only
      "records"
      v
      [ "kind"
      ; "sides"
      ; "level"
      ; "snapshot"
      ; "ts_event"
      ; "first_id"
      ; "last_id"
      ; "transit_from"
      ]
  in
  let%bind level_v = get "records" v "level" in
  let%bind () = only "level" level_v [ "price"; "size"; "action" ] in
  let%bind action =
    match member level_v "action" with
    | None -> Ok None
    | Some av ->
      let what = "level.action" in
      let%bind () = only what av [ "at"; "removes"; "sets" ] in
      let values key =
        let%bind x = get what av key in
        decode (sprintf "%s.%s" what key) one_or_more x
      in
      let%bind index = int_of what av "at" in
      let%bind removes = values "removes" in
      let%map sets = values "sets" in
      Some { index; removes; sets }
  in
  let%bind price_index = int_of "level" level_v "price" in
  let%bind size_index = int_of "level" level_v "size" in
  let%bind sides_v = get "records" v "sides" in
  let%bind sides =
    let%bind items = decode "sides" (Jsonx.Dec.list Fn.id) sides_v in
    if List.is_empty items
    then errf "sides: none"
    else
      List.mapi items ~f:(fun i s ->
        let what = sprintf "sides[%d]" i in
        let%bind () = only what s [ "path"; "side" ] in
        let%bind p = path_of what s "path" in
        let%bind ch = string_of what s "side" in
        let%bind c = single_char what ch in
        let%bind () =
          if Char.equal c 'B' || Char.equal c 'A'
          then Ok ()
          else errf "%s: %S is not B or A" what ch
        in
        let%bind l = record_leaf ir ~base:None ~what p in
        let%bind numbers =
          match%bind Meta.resolve ir l with
          | Ir.Array elt ->
            (match%bind Meta.resolve ir elt with
             | Ir.Tuple shapes ->
               let at i =
                 match List.nth shapes i with
                 | Some shape -> Meta.resolve ir shape
                 | None -> errf "%s: no level position %d" what i
               in
               let%bind price_shape = at price_index in
               let%bind size_shape = at size_index in
               let%bind () =
                 match action with
                 | None -> Ok ()
                 | Some { index; _ } ->
                   let%bind l = at index in
                   if string_like l
                   then Ok ()
                   else errf "%s: a level's action must be a string" what
               in
               (match price_shape, size_shape with
                | Scalar Decimal, Scalar Decimal -> Ok false
                | Scalar Float, Scalar Float -> Ok true
                | _ ->
                  errf "%s: a level's price and size must be decimals, or numbers" what)
             | _ -> errf "%s: a level must be a positional array" what)
          | _ -> errf "%s must be an array" what
        in
        Ok (numbers, (p, c)))
      |> Result.all
  in
  let%bind numbers =
    let all = List.map sides ~f:fst in
    match List.all_equal all ~equal:Bool.equal with
    | Some numbers -> Ok numbers
    | None -> errf "sides: the levels of one have numbers and those of another do not"
  in
  let sides = List.map sides ~f:snd in
  let%bind snapshot =
    let%bind snap_v = get "records" v "snapshot" in
    match Yyjson.string_value snap_v with
    | Some "never" -> Ok None
    | Some s -> errf "snapshot: %S (the string form is \"never\")" s
    | None -> Result.map (check_snapshot ir v "snapshot") ~f:Option.some
  in
  let%bind ts_event =
    let%bind ts_v = get "records" v "ts_event" in
    ts_sources ir ts_v
  in
  let%bind first_id, first_id_delta =
    let%bind fv = get "records" v "first_id" in
    let%bind () = only "first_id" fv [ "path"; "delta" ] in
    let%bind p = path_of "first_id" fv "path" in
    let%bind id = num_of ir ~base:None ~what:"first_id" p in
    match member fv "delta" with
    | None -> Ok (id, None)
    | Some d ->
      let%bind () = only "first_id.delta" d [ "path"; "plus" ] in
      let%bind dp = path_of "first_id.delta" d "path" in
      let%bind plus = int_of "first_id.delta" d "plus" in
      let%map dn = num_optional ir ~what:"first_id.delta" dp in
      id, Some (dn, plus)
  in
  let%bind last_id =
    let%bind fv = get "records" v "last_id" in
    let%bind () = only "last_id" fv [ "path" ] in
    let%bind p = path_of "last_id" fv "path" in
    num_of ir ~base:None ~what:"last_id" p
  in
  let%bind transit_from =
    let%bind tv = get "records" v "transit_from" in
    transit_of ir tv
  in
  Ok
    (Book
       { sides
       ; price_index
       ; size_index
       ; numbers
       ; action
       ; snapshot
       ; ts_event
       ; first_id
       ; first_id_delta
       ; last_id
       ; transit_from
       })
;;

let check_quote ir v =
  let open Result.Let_syntax in
  let%bind () =
    only "records" v [ "kind"; "bid"; "ask"; "ts_event"; "sequence"; "transit_from" ]
  in
  let members what sv =
    let%bind () = only what sv [ "price"; "size" ] in
    let number key =
      let%bind p = path_of what sv key in
      match%bind record_leaf ir ~base:None ~what:(what ^ "." ^ key) p with
      | Scalar Float -> Ok p
      | _ -> errf "%s.%s must be a number" what key
    in
    let%bind price = number "price" in
    let%map size = number "size" in
    Members { price; size }
  in
  let best_level what sv =
    let%bind () = only what sv [ "path"; "price"; "size"; "count" ] in
    let%bind p = path_of what sv "path" in
    let%bind price_index = int_of what sv "price" in
    let%bind size_index = int_of what sv "size" in
    let%bind count_index =
      match member sv "count" with
      | None -> Ok None
      | Some _ -> Result.map (int_of what sv "count") ~f:Option.some
    in
    let%bind l = record_leaf ir ~base:None ~what p in
    let%bind elt =
      match%bind Meta.resolve ir l with
      | Ir.Array elt -> Meta.resolve ir elt
      | _ -> errf "%s must be an array of levels" what
    in
    let%bind shapes =
      match elt with
      | Ir.Tuple shapes -> Ok shapes
      | _ -> errf "%s: a level must be a positional array" what
    in
    let at i =
      match List.nth shapes i with
      | Some sh -> Meta.resolve ir sh
      | None -> errf "%s: no level position %d" what i
    in
    let%bind price_shape = at price_index in
    let%bind size_shape = at size_index in
    let%bind count_shape =
      match count_index with
      | None -> Ok None
      | Some i -> Result.map (at i) ~f:Option.some
    in
    let%bind () =
      match price_shape, size_shape with
      | Scalar Decimal, Scalar Decimal -> Ok ()
      | _ -> errf "%s: a level's price and size must be decimals" what
    in
    let%bind count_digits =
      match count_shape with
      | None -> Ok false
      | Some shape when int_like shape -> Ok false
      | Some (Scalar String) -> Ok true
      | Some _ ->
        errf "%s: a level's count must be an integer, or a string of digits" what
    in
    Ok (Best_level { path = p; price_index; size_index; count_index; count_digits })
  in
  let side what =
    let%bind sv = get "records" v what in
    match member sv "path" with
    | Some _ -> best_level what sv
    | None -> members what sv
  in
  let%bind bid = side "bid" in
  let%bind ask = side "ask" in
  let%bind ts_event =
    let%bind tv = get "records" v "ts_event" in
    ts_sources ir tv
  in
  let%bind sequence =
    match member v "sequence" with
    | None -> Ok None
    | Some sv ->
      let%bind () = only "sequence" sv [ "path" ] in
      let%bind p = path_of "sequence" sv "path" in
      num_of ir ~base:None ~what:"sequence" p |> Result.map ~f:Option.some
  in
  let%bind transit_from =
    let%bind tv = get "records" v "transit_from" in
    transit_of ir tv
  in
  Ok (Quote { bid; ask; ts_event; sequence; transit_from })
;;

let option_field_name field =
  Sexp.to_string (sexp_of_option_field field) |> String.uncapitalize
;;

let check_option_ticker ir v =
  let open Result.Let_syntax in
  let names = List.map all_of_option_field ~f:option_field_name in
  let%bind () =
    only
      "records"
      v
      [ "kind"
      ; "replaces"
      ; "is_option"
      ; "fields"
      ; "greeks_scale"
      ; "iv_scale"
      ; "ts_event"
      ; "transit_from"
      ]
  in
  let%bind replaces = check_snapshot ir v "replaces" in
  let%bind is_option = path_of "records" v "is_option" in
  let%bind _, crosses, _ = leaf ir ir.root is_option in
  let%bind () = if crosses then errf "is_option crosses an array" else Ok () in
  let%bind fields_v = get "records" v "fields" in
  let%bind () = only "fields" fields_v names in
  let%bind fields =
    List.filter_map all_of_option_field ~f:(fun field ->
      let what = option_field_name field in
      member fields_v what
      |> Option.map ~f:(fun _ ->
        let%bind p = path_of "fields" fields_v what in
        let%map () = check_number ir ~what p in
        field, p))
    |> Result.all
  in
  let%bind greeks_scale = int_of "records" v "greeks_scale" in
  let%bind iv_scale = int_of "records" v "iv_scale" in
  let%bind ts_v = get "records" v "ts_event" in
  let%bind ts_event =
    match%bind ts_sources ir ts_v with
    | [ n ] -> Ok n
    | _ -> errf "ts_event of an option's ticker is one path"
  in
  let%bind transit_from =
    match%bind get "records" v "transit_from" >>= transit_of ir with
    | Event_time -> Ok Event_time
    | Time_from _ -> errf "transit_from of an option's ticker is \"ts_event\""
  in
  Ok
    (Option_ticker
       { replaces; is_option; fields; greeks_scale; iv_scale; ts_event; transit_from })
;;

(* Everything is checked inside the decoder: the values it reads point into
   the document, which [Jsonx.Dec.of_string] frees before it returns. *)
let check ir v =
  let open Result.Let_syntax in
  let name, schema, when_, meta, records = decode_spec v in
  let%bind name = Meta.identifier "mapping name" name in
  let%bind when_ = check_when ir when_ in
  let%bind meta = List.map meta ~f:(check_meta ir) |> Result.all in
  let%bind () =
    match List.find_a_dup meta ~compare:(fun a b -> String.compare a.name b.name) with
    | Some f -> errf "meta %S is declared twice" f.name
    | None -> Ok ()
  in
  let%bind records =
    in_
      "records"
      (let%bind kind =
         match Yyjson.obj_get records "kind" with
         | None -> errf "no kind"
         | Some k -> decode "kind" Jsonx.Dec.string k
       in
       match kind with
       | "trade" -> check_trade ir records
       | "book" -> check_book ir records
       | "quote" -> check_quote ir records
       | "fills" -> check_fills ir records
       | "option_ticker" -> check_option_ticker ir records
       | k -> errf "unknown kind %S (trade, fills, book, quote or option_ticker)" k)
  in
  Ok { name; schema; when_; meta; records }
;;

let of_string ir payload =
  match Jsonx.Dec.of_string (check ir) payload with
  | Error e -> Error ({ message = Jsonx.Dec.to_string_hum e } : Meta.error)
  | Ok checked -> checked
;;
