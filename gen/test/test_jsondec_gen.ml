open Core
open Alcotest

(* The IR a bookTicker schema should normalise to. Written out by hand here
   so the parser has a target to be checked against, and so a change to the
   IR's shape shows up as a diff in one place. *)
let book_ticker : Jsondec_gen.Ir.t =
  let open Jsondec_gen.Ir in
  let ploc = child root_loc "properties" in
  let field json_name ocaml_name shape =
    { json_name; ocaml_name; shape; presence = Required; loc = child ploc json_name }
  in
  { id = "binance/book-ticker"
  ; type_name = "BookTicker"
  ; defs = []
  ; root =
      Object
        [ field "u" "update_id" (Scalar Int64)
        ; field "s" "symbol" (Scalar String)
        ; field "b" "bid_px" (Scalar Decimal)
        ; field "B" "bid_qty" (Scalar Decimal)
        ; field "a" "ask_px" (Scalar Decimal)
        ; field "A" "ask_qty" (Scalar Decimal)
        ]
  }
;;

let ir = testable Jsondec_gen.Ir.pp Jsondec_gen.Ir.equal

let round_trip () =
  (* [equal] and [sexp_of] are what the golden tests and the parser's own
     tests will lean on, so check they actually hold. *)
  check ir "equal to itself" book_ticker book_ticker;
  let other = { book_ticker with type_name = "Other" } in
  check bool "distinguishes a difference" false (Jsondec_gen.Ir.equal book_ticker other);
  let sexp = Jsondec_gen.Ir.sexp_of_t book_ticker in
  check bool "sexp is not empty" true (String.length (Sexp.to_string sexp) > 0)
;;

let locations () =
  let open Jsondec_gen.Ir in
  check string "root" "#" root_loc.pointer;
  check string "child" "#/properties" (child root_loc "properties").pointer;
  check string "nested" "#/properties/u" (child (child root_loc "properties") "u").pointer
;;

let load name = In_channel.read_all ("schemas/" ^ name)

let parse_book_ticker () =
  match Jsondec_gen.Schema.of_string (load "binance-book-ticker.json") with
  | Error e -> failf "unexpected error: %s" (Jsondec_gen.Schema.to_string_hum e)
  | Ok parsed ->
    check ir "the checked-in schema normalises as expected" book_ticker parsed
;;

let rejects () =
  let refused what payload =
    match Jsondec_gen.Schema.of_string payload with
    | Ok _ -> failf "%s: should have been refused" what
    | Error _ -> ()
  in
  (* A keyword the subset does not implement must be refused, not ignored:
     a schema that appears to promise more than the parser enforces is
     worse than no schema. *)
  refused
    "unsupported keyword"
    {|{"title":"T","type":"object","required":[],"properties":{},"patternProperties":{}}|};
  refused
    "unknown converter"
    {|{"title":"T","type":"object","required":["a"],
       "properties":{"a":{"type":"string","x-ocaml-converter":"nope"}}}|};
  refused
    "unknown integer converter"
    {|{"title":"T","type":"object","required":["a"],
       "properties":{"a":{"type":"integer","x-ocaml-converter":"nope"}}}|};
  refused
    "unknown repr"
    {|{"title":"T","type":"object","required":["a"],
       "properties":{"a":{"type":"integer","x-ocaml-repr":"i128"}}}|};
  (* Binance spells distinct fields [b] and [B]; without x-ocaml-name they
     both derive to "b", which must fail here rather than in the compiler. *)
  refused
    "OCaml name collision"
    {|{"title":"T","type":"object","required":["b","B"],
       "properties":{"b":{"type":"string"},"B":{"type":"string"}}}|};
  (* A union whose cases cannot be told apart is the one thing worse than no
     union: it would decode a frame as whichever case happened to match. *)
  refused
    "oneOf without a discriminator"
    {|{"title":"T","type":"object","required":["d"],
       "properties":{"d":{"oneOf":[{"$ref":"#/$defs/a"}]}},
       "$defs":{"a":{"type":"object","required":["e"],
                     "properties":{"e":{"const":"a"}}}}}|};
  refused
    "oneOf branch that is not a $ref"
    {|{"title":"T","type":"object","required":["d"],
       "properties":{"d":{"oneOf":[{"type":"string"}],"x-ocaml-discriminator":"e"}}}|};
  refused
    "union case with no const to discriminate on"
    {|{"title":"T","type":"object","required":["d"],
       "properties":{"d":{"oneOf":[{"$ref":"#/$defs/a"}],"x-ocaml-discriminator":"e"}},
       "$defs":{"a":{"type":"object","required":["s"],
                     "properties":{"s":{"type":"string"}}}}}|};
  refused "no title" {|{"type":"object","required":[],"properties":{}}|};
  refused "remote ref" {|{"title":"T","$ref":"https://example.com/x.json"}|};
  refused "not JSON" "{oops"
;;

(* Emit is otherwise exercised only through the goldens for the checked-in
   schemas, so the shapes no venue schema uses yet would reach nobody until
   the first schema that needed one. These cover exactly those. *)
let emits () =
  let generated what payload =
    match Jsondec_gen.Schema.of_string payload with
    | Error e -> failf "%s: %s" what (Jsondec_gen.Schema.to_string_hum e)
    | Ok ir ->
      (match Jsondec_gen.Emit.ml ir with
       | Error e -> failf "%s: %s" what (Jsondec_gen.Emit.to_string_hum e)
       | Ok source -> source)
  in
  let contains what source needle =
    check bool what true (String.is_substring source ~substring:needle)
  in
  (* An enum is a closed polymorphic variant over the wire's own spellings. *)
  let enum =
    generated
      "enum"
      {|{"title":"T","type":"object","required":["S"],
         "properties":{"S":{"enum":["BUY","SELL"],"x-ocaml-name":"side"}}}|}
  in
  contains "enum type" enum "side : [ `Buy | `Sell ]";
  contains "enum decoder" enum {|Jsonx.Dec.enum_string [ "BUY", `Buy; "SELL", `Sell ]|};
  (* A union may be the whole message, not only an envelope's payload. *)
  let root_union =
    generated
      "union root"
      {|{"title":"T","x-ocaml-discriminator":"e",
         "oneOf":[{"$ref":"#/$defs/a"},{"$ref":"#/$defs/b"}],
         "$defs":{"a":{"type":"object","required":["e"],
                       "properties":{"e":{"const":"A"}}},
                  "b":{"type":"object","required":["e"],
                       "properties":{"e":{"const":"B"}}}}}|}
  in
  contains "root variant" root_union "type t = [ `A of a | `B of b ]";
  contains "root decoder" root_union {|let decode = Jsonx.Dec.union ~discriminator:"e"|};
  contains "a case raises through" root_union {|"A", (fun v -> `A (decode_a v))|};
  (* A list may be the whole message too: a REST endpoint that answers with a
     bare array. *)
  let root_array =
    generated
      "array root"
      {|{"title":"T","type":"array","items":{"$ref":"#/$defs/row"},
         "$defs":{"row":{"type":"object","required":["id"],
                         "properties":{"id":{"type":"string"}}}}}|}
  in
  contains "root array type" root_array "type t = row array";
  contains "root array decoder" root_array "let decode = Jsonx.Dec.array decode_row";
  contains
    "root array result"
    root_array
    "let of_string payload = Jsonx.Dec.of_string decode payload";
  (* The root is the one place a refusal becomes a result. *)
  contains "root result" root_union "let of_yyjson value = Jsonx.Dec.run decode value";
  (* An object with nothing to read is still checked to be an object, without
     binding a cursor nothing uses -- which the build would refuse. *)
  let empty =
    generated
      "empty object"
      {|{"title":"T","type":"object","required":[],"properties":{}}|}
  in
  contains
    "empty object"
    empty
    "let decode value =\n  let (_ : Yyjson.obj_cursor) = Jsonx.Dec.cursor value in\n  ()";
  (* A timestamp's type is qualified, because the generated .mli has no
     [open Core] to resolve a bare [Time_ns]. *)
  let timestamp =
    generated
      "timestamp"
      {|{"title":"T","type":"object","required":["E"],
         "properties":{"E":{"type":"integer","x-ocaml-converter":"timestamp",
                            "x-ocaml-name":"event_time"}}}|}
  in
  contains "timestamp type" timestamp "event_time : Core.Time_ns.Alternate_sexp.t";
  contains "timestamp decoder" timestamp {|Jsonx.Dec.req c "E" Jsonx.Dec.timestamp|};
  (* No OCaml tag may start with a digit, and Binance's ticker periods do. *)
  let period =
    generated
      "enum starting with a digit"
      {|{"title":"T","type":"object","required":["e"],
         "properties":{"e":{"enum":["24hrTicker","1hTicker"],"x-ocaml-name":"period"}}}|}
  in
  contains "digit enum type" period "period : [ `V24hrticker | `V1hticker ]";
  contains
    "digit enum decoder"
    period
    {|Jsonx.Dec.enum_string [ "24hrTicker", `V24hrticker; "1hTicker", `V1hticker ]|};
  (match
     Jsondec_gen.Schema.of_string
       {|{"title":"T","type":"object","required":["x"],
          "properties":{"x":{"enum":["a-b","a_b"]}}}|}
   with
   | Error e ->
     failf
       "the colliding enum should still parse: %s"
       (Jsondec_gen.Schema.to_string_hum e)
   | Ok ir ->
     (match Jsondec_gen.Emit.ml ir with
      | Ok _ -> fail "enum values colliding on one tag should have been refused"
      | Error _ -> ()));
  (* Two $defs normalising to one OCaml name would shadow silently, since
     OCaml lets a type be redefined. *)
  match
    Jsondec_gen.Schema.of_string
      {|{"title":"T","type":"object","required":["x"],
         "properties":{"x":{"$ref":"#/$defs/a-b"}},
         "$defs":{"a-b":{"type":"string"},"a_b":{"type":"string"}}}|}
  with
  | Error e ->
    failf
      "the colliding schema should still parse: %s"
      (Jsondec_gen.Schema.to_string_hum e)
  | Ok ir ->
    (match Jsondec_gen.Emit.ml ir with
     | Ok _ -> fail "colliding $defs names should have been refused"
     | Error _ -> ())
;;

(* A projection is checked against the schema it reads: each of these
   names something the schema cannot back, and is refused with a message
   naming the field. *)
let meta_rejects () =
  let ir =
    match Jsondec_gen.Schema.of_string (load "meta-sample.json") with
    | Ok ir -> ir
    | Error e -> failf "sample schema: %s" (Jsondec_gen.Schema.to_string_hum e)
  in
  let projection ?(reject = "[]") fields =
    sprintf {|{"name":"p","reject_if_present":%s,"fields":[%s]}|} reject fields
  in
  let refused what ?reject fields =
    match Jsondec_gen.Meta.of_string ir (projection ?reject fields) with
    | Ok _ -> failf "%s: should have been refused" what
    | Error _ -> ()
  in
  let kind = {|{"name":"kind","path":["head","kind"]}|} in
  (match Jsondec_gen.Meta.of_string ir (projection kind) with
   | Ok _ -> ()
   | Error e -> failf "a valid projection: %s" (Jsondec_gen.Meta.to_string_hum e));
  refused "undeclared member" {|{"name":"x","path":["head","nope"]}|};
  refused "* without an array" {|{"name":"x","path":["head","*"]}|};
  refused "member of an array" {|{"name":"x","path":["levels","ts"],"read":"digits"}|};
  refused "array without reduce" {|{"name":"x","path":["levels","*","tag"]}|};
  refused "reduce without array" {|{"name":"x","path":["head","kind"],"reduce":"first"}|};
  refused "min of strings" {|{"name":"x","path":["levels","*","tag"],"reduce":"min"}|};
  refused "digits of an integer" {|{"name":"x","path":["head","n"],"read":"digits"}|};
  refused "int of a string" {|{"name":"x","path":["head","kind"],"read":"int"}|};
  refused "a container as a leaf" {|{"name":"x","path":["head"]}|};
  refused "unknown read" {|{"name":"x","path":["head","kind"],"read":"float"}|};
  refused
    "unknown reduce"
    {|{"name":"x","path":["levels","*","seq"],"read":"int","reduce":"sum"}|};
  refused "empty path" {|{"name":"x","path":[]}|};
  refused "not an identifier" {|{"name":"Kind","path":["head","kind"]}|};
  refused "a keyword" {|{"name":"type","path":["head","kind"]}|};
  refused "duplicate name" (kind ^ "," ^ kind);
  refused "same leaf twice" (kind ^ {|,{"name":"k2","path":["head","kind"]}|});
  refused "value and container" (kind ^ {|,{"name":"k2","path":["head","kind","x"]}|});
  refused "projected and rejected" ~reject:{|["head"]|} kind;
  refused "no fields" "";
  (* through an object-or-array, a member names the object branch and "*"
     the array's elements *)
  refused "object branch has no such member" {|{"name":"x","path":["either","nope"]}|};
  refused "array branch, no reduce" {|{"name":"x","path":["either","*","id"]}|};
  refused "the object-or-array as a leaf" {|{"name":"x","path":["either"]}|};
  match
    Jsondec_gen.Meta.of_string
      ir
      (projection
         {|{"name":"x","path":["either","id"]},{"name":"y","path":["either","*","at"],"read":"int","reduce":"max"}|})
  with
  | Ok _ -> ()
  | Error e -> failf "both branches: %s" (Jsondec_gen.Meta.to_string_hum e)
;;

(* A oneOf without a discriminator is told apart by JSON type: one object and
   one array, and nothing else. Only gen-meta reads it. *)
let object_or_array_rejects () =
  let schema either =
    sprintf
      {|{"title":"T","type":"object","properties":{"either":{"oneOf":%s}},
         "$defs":{"o":{"type":"object","properties":{"a":{"type":"string"}}}}}|}
      either
  in
  let parses what either =
    match Jsondec_gen.Schema.of_string (schema either) with
    | Ok ir -> ir
    | Error e -> failf "%s: %s" what (Jsondec_gen.Schema.to_string_hum e)
  in
  let refused what either =
    match Jsondec_gen.Schema.of_string (schema either) with
    | Ok _ -> failf "%s: should have been refused" what
    | Error _ -> ()
  in
  let ir =
    parses
      "object and array"
      {|[{"$ref":"#/$defs/o"},{"type":"array","items":{"type":"string"}}]|}
  in
  ignore
    (parses
       "array first"
       {|[{"type":"array","items":{"type":"string"}},{"$ref":"#/$defs/o"}]|}
     : Jsondec_gen.Ir.t);
  refused "two objects" {|[{"$ref":"#/$defs/o"},{"$ref":"#/$defs/o"}]|};
  refused "a string branch" {|[{"$ref":"#/$defs/o"},{"type":"string"}]|};
  refused
    "three branches"
    {|[{"$ref":"#/$defs/o"},{"type":"array","items":{"type":"string"}},{"type":"string"}]|};
  match Jsondec_gen.Emit.ml ir with
  | Ok _ -> fail "gen should refuse an object-or-array"
  | Error _ -> ()
;;

(* A mapping is checked in full against the schema it maps: each of these
   names something the schema cannot back, or something a message cannot
   carry, and is refused. *)
let md_rejects () =
  let ir =
    match Jsondec_gen.Schema.of_string (load "md-trade.json") with
    | Ok ir -> ir
    | Error e -> failf "trade schema: %s" (Jsondec_gen.Schema.to_string_hum e)
  in
  let book_ir =
    match Jsondec_gen.Schema.of_string (load "md-book.json") with
    | Ok ir -> ir
    | Error e -> failf "book schema: %s" (Jsondec_gen.Schema.to_string_hum e)
  in
  let valid ir what mapping =
    match Jsondec_gen.Md.of_string ir mapping with
    | Ok _ -> ()
    | Error e -> failf "%s: %s" what (Jsondec_gen.Md.to_string_hum e)
  in
  let refused ir ~mapping what ~pattern ~with_ ~says =
    if not (String.is_substring mapping ~substring:pattern)
    then failf "%s: the mapping has no %S to change" what pattern;
    match
      Jsondec_gen.Md.of_string ir (String.substr_replace_first mapping ~pattern ~with_)
    with
    | Ok _ -> failf "%s: should have been refused" what
    | Error e ->
      let message = Jsondec_gen.Md.to_string_hum e in
      (* refused, and for the reason the case is about *)
      if not (String.is_substring message ~substring:says)
      then failf "%s: refused, but for %S, which does not say %S" what message says
  in
  let trade = load "md-trade.md.json" in
  valid ir "the trade mapping" trade;
  let refuse = refused ir ~mapping:trade in
  refuse
    "an unknown key"
    ~pattern:{|"kind": "trade",|}
    ~with_:{|"kind": "trade", "bogus": 1,|}
    ~says:{|found the key|};
  refuse
    "an unknown kind"
    ~pattern:{|"kind": "trade"|}
    ~with_:{|"kind": "swap"|}
    ~says:{|unknown kind|};
  refuse
    "a side the schema allows and the mapping does not"
    ~pattern:{|"Buy": "B", "Sell": "A"|}
    ~with_:{|"Buy": "B"|}
    ~says:{|translates Buy and the schema allows|};
  refuse
    "a side the schema does not allow"
    ~pattern:{|"Buy": "B", "Sell": "A"|}
    ~with_:{|"Buy": "B", "Sell": "A", "Hold": "A"|}
    ~says:{|translates Buy/Hold/Sell|};
  refuse
    "a side that is not B or A"
    ~pattern:{|"Sell": "A"|}
    ~with_:{|"Sell": "N"|}
    ~says:{|is not B or A|};
  refuse
    "a unit but ms"
    ~pattern:{|"unit": "ms"|}
    ~with_:{|"unit": "us"|}
    ~says:{|only ms|};
  refuse
    "a sequence with a key it does not know"
    ~pattern:{|"sequence": { "path": ["seq"]|}
    ~with_:{|"sequence": { "reduce": "u32", "path": ["seq"]|}
    ~says:{|found the key|};
  refuse
    "each that names no array"
    ~pattern:{|"each": ["data", "*"]|}
    ~with_:{|"each": ["data"]|}
    ~says:{|each must name an array|};
  refuse
    "a price path the schema does not declare"
    ~pattern:{|"price": { "path": ["p"]|}
    ~with_:{|"price": { "path": ["nope"]|}
    ~says:{|declares no member|};
  refuse
    "a price that is not a decimal"
    ~pattern:{|"price": { "path": ["p"]|}
    ~with_:{|"price": { "path": ["s"]|}
    ~says:{|price must be a decimal|};
  refuse
    "a size scale that is not qty"
    ~pattern:{|"scale": "qty"|}
    ~with_:{|"scale": "price"|}
    ~says:{|scale|};
  refuse
    "an optional member as a record field"
    ~pattern:{|"price": { "path": ["p"]|}
    ~with_:{|"price": { "path": ["L"]|}
    ~says:{|optional in the schema|};
  refuse
    "a when on an optional member"
    ~pattern:{|"when": { "path": ["topic"]|}
    ~with_:{|"when": { "path": ["type"]|}
    ~says:{|must be required|};
  refuse
    "an empty prefix"
    ~pattern:{|"starts_with": "publicTrade."|}
    ~with_:{|"starts_with": ""|}
    ~says:{|empty starts_with|};
  refuse
    "a name that is a keyword"
    ~pattern:{|"name": "typ"|}
    ~with_:{|"name": "type"|}
    ~says:{|plain lowercase OCaml identifier|};
  refuse
    "a default on a required member"
    ~pattern:{|{ "name": "sym", "path": ["data", 0, "s"] }|}
    ~with_:{|{ "name": "sym", "path": ["data", 0, "s"], "default": "x" }|}
    ~says:{|has a default but the schema requires it|};
  refuse
    "an integer read as a string"
    ~pattern:{|{ "name": "ts", "path": ["ts"], "read": "int" }|}
    ~with_:{|{ "name": "ts", "path": ["ts"], "read": "string" }|}
    ~says:{|cannot be read as|};
  refuse
    "a path through a member that is no object"
    ~pattern:{|"path": ["data", 0, "s"]|}
    ~with_:{|"path": ["ts", "s"]|}
    ~says:{|where the schema has no object|};
  refuse
    "an array path without a reduce"
    ~pattern:{|"path": ["data", "*", "T"], "read": "int", "reduce": "min"|}
    ~with_:{|"path": ["data", "*", "T"], "read": "int"|}
    ~says:{|needs a reduce|};
  let book = load "md-book.md.json" in
  valid book_ir "the book mapping" book;
  let refuse = refused book_ir ~mapping:book in
  refuse
    "a snapshot value the schema does not allow"
    ~pattern:{|"equals": "snapshot"|}
    ~with_:{|"equals": "full"|}
    ~says:{|does not allow|};
  refuse
    "a level position the schema does not have"
    ~pattern:{|"size": 1 }|}
    ~with_:{|"size": 2 }|}
    ~says:{|no level position|};
  refuse
    "an event time whose last candidate is optional"
    ~pattern:{|"first_of": [["cts"], ["ts"]]|}
    ~with_:{|"first_of": [["ts"], ["cts"]]|}
    ~says:{|must be required|};
  refuse
    "a side that is not B or A"
    ~pattern:{|"side": "B"|}
    ~with_:{|"side": "X"|}
    ~says:{|is not B or A|};
  refuse
    "a side that is not an array"
    ~pattern:{|"path": ["data", "b"]|}
    ~with_:{|"path": ["data", "s"]|}
    ~says:{|must be an array|};
  refuse
    "a pattern with a * in the middle"
    ~pattern:{|"orderbook.<digits>.*"|}
    ~with_:{|"order*book"|}
    ~says:{|only ends a pattern|};
  refuse
    "a snapshot path that is not an enum"
    ~pattern:{|"snapshot": { "path": ["type"]|}
    ~with_:{|"snapshot": { "path": ["ts"]|}
    ~says:{|must be an enum|};
  (* A venue whose pushes are always deltas says so, in the one spelling. *)
  let snapshot_object = {|{ "path": ["type"], "equals": "snapshot", "default": true }|} in
  if not (String.is_substring book ~substring:snapshot_object)
  then failf "the book mapping has no %S to change" snapshot_object;
  valid
    book_ir
    "a book that is never a snapshot"
    (String.substr_replace_first book ~pattern:snapshot_object ~with_:{|"never"|});
  refuse
    "a snapshot rule that is some other string"
    ~pattern:snapshot_object
    ~with_:{|"sometimes"|}
    ~says:{|the string form is|}
;;

(* What a mapping of a venue that sends its numbers as strings adds: an exact
   channel, digit strings, a transit from the record's own time, a first id that
   depends on the message, and a quote. Each is refused for a reason of its
   own. *)
let md_okx_rejects () =
  let ir name =
    match Jsondec_gen.Schema.of_string (load name) with
    | Ok ir -> ir
    | Error e -> failf "%s: %s" name (Jsondec_gen.Schema.to_string_hum e)
  in
  let refused ir ~mapping what ~pattern ~with_ ~says =
    if not (String.is_substring mapping ~substring:pattern)
    then failf "%s: the mapping has no %S to change" what pattern;
    match
      Jsondec_gen.Md.of_string ir (String.substr_replace_first mapping ~pattern ~with_)
    with
    | Ok _ -> failf "%s: should have been refused" what
    | Error e ->
      let message = Jsondec_gen.Md.to_string_hum e in
      if not (String.is_substring message ~substring:says)
      then failf "%s: refused, but for %S, which does not say %S" what message says
  in
  let valid ir what mapping =
    match Jsondec_gen.Md.of_string ir mapping with
    | Ok _ -> ()
    | Error e -> failf "%s: %s" what (Jsondec_gen.Md.to_string_hum e)
  in
  let trades_ir = ir "md-okx-trades.json" in
  let trades = load "md-okx-trades.md.json" in
  valid trades_ir "the okx trades mapping" trades;
  let refuse = refused trades_ir ~mapping:trades in
  refuse
    "a transit that is a string but not ts_event"
    ~pattern:{|"transit_from": "ts_event"|}
    ~with_:{|"transit_from": "now"|}
    ~says:{|the string form|};
  refuse
    "a sequence that is an enum"
    ~pattern:{|"sequence": { "path": ["tradeId"]|}
    ~with_:{|"sequence": { "path": ["side"]|}
    ~says:{|must be an integer, or a string of digits|};
  refuse
    "an empty equals"
    ~pattern:{|"equals": "trades"|}
    ~with_:{|"equals": ""|}
    ~says:{|an empty equals|};
  refuse
    "equals and starts_with together"
    ~pattern:{|"equals": "trades"|}
    ~with_:{|"equals": "trades", "starts_with": "t"|}
    ~says:{|takes one of|};
  refuse
    "a default on a digits read"
    ~pattern:{|"read": "digits", "reduce": "min"|}
    ~with_:{|"read": "digits", "reduce": "min", "default": "0"|}
    ~says:{|an integer has no default|};
  let books_ir = ir "md-okx-books.json" in
  let books = load "md-okx-books.md.json" in
  valid books_ir "the okx books mapping" books;
  let refuse = refused books_ir ~mapping:books in
  refuse
    "a digits read of an integer"
    ~pattern:{|{ "name": "seq_id", "path": ["data", 0, "seqId"], "read": "int" }|}
    ~with_:{|{ "name": "seq_id", "path": ["data", 0, "seqId"], "read": "digits" }|}
    ~says:{|cannot be read as|};
  refuse
    "a delta that adds something that is not a number"
    ~pattern:{|"plus": 1|}
    ~with_:{|"plus": "one"|}
    ~says:{|first_id.delta.plus|};
  refuse
    "a delta path the schema does not declare"
    ~pattern:{|"delta": { "path": ["data", 0, "prevSeqId"]|}
    ~with_:{|"delta": { "path": ["data", 0, "prev"]|}
    ~says:{|declares no member|};
  refuse
    "a first_id with a key it does not know"
    ~pattern:{|"plus": 1 }|}
    ~with_:{|"plus": 1, "times": 2 }|}
    ~says:{|found the key|};
  let bbo_ir = ir "md-okx-bbo.json" in
  let bbo = load "md-okx-bbo.md.json" in
  valid bbo_ir "the okx bbo mapping" bbo;
  let refuse = refused bbo_ir ~mapping:bbo in
  refuse
    "a count position the schema does not have"
    ~pattern:{|"bids"], "price": 0, "size": 1, "count": 3|}
    ~with_:{|"bids"], "price": 0, "size": 1, "count": 4|}
    ~says:{|no level position|};
  refuse
    "a price that is not a decimal"
    ~pattern:{|"asks"], "price": 0|}
    ~with_:{|"asks"], "price": 2|}
    ~says:{|price and size must be decimals|};
  refuse
    "a quote side that is not an array of levels"
    ~pattern:{|"path": ["data", 0, "bids"]|}
    ~with_:{|"path": ["data", 0, "ts"]|}
    ~says:{|must be an array of levels|};
  refuse
    "an envelope transit without a unit"
    ~pattern:{|"transit_from": "ts_event"|}
    ~with_:{|"transit_from": { "path": ["data", 0, "ts"] }|}
    ~says:{|unit|};
  let option_ir = ir "md-option.json" in
  let option = load "md-option.md.json" in
  valid option_ir "the option ticker mapping" option;
  let refuse = refused option_ir ~mapping:option in
  refuse
    "a field it does not know"
    ~pattern:{|"index_px"|}
    ~with_:{|"index"|}
    ~says:{|found the key|};
  refuse
    "a number that is a string"
    ~pattern:{|"mark_price"|}
    ~with_:{|"state"|}
    ~says:{|mark_px must be a number|};
  refuse
    "a whole ticker told by a value the schema does not have"
    ~pattern:{|"equals": "snapshot"|}
    ~with_:{|"equals": "full"|}
    ~says:{|does not allow|};
  refuse
    "no prefix at all"
    ~pattern:{|"incremental_ticker."|}
    ~with_:{|""|}
    ~says:{|an empty starts_with|}
;;

(* What a venue whose numbers are JSON numbers adds (Deribit): an action per level, sides
   that are members of the frame, and trades of several instruments. *)
let md_number_rejects () =
  let refuser name =
    let ir =
      match Jsondec_gen.Schema.of_string (load (name ^ ".json")) with
      | Ok ir -> ir
      | Error e -> failf "%s: %s" name (Jsondec_gen.Schema.to_string_hum e)
    in
    let mapping = load (name ^ ".md.json") in
    let check what mapping ~says =
      match Jsondec_gen.Md.of_string ir mapping, says with
      | Ok _, None -> ()
      | Ok _, Some _ -> failf "%s: should have been refused" what
      | Error e, None -> failf "%s: %s" what (Jsondec_gen.Md.to_string_hum e)
      | Error e, Some says ->
        let message = Jsondec_gen.Md.to_string_hum e in
        if not (String.is_substring message ~substring:says)
        then failf "%s: refused, but for %S, which does not say %S" what message says
    in
    check name mapping ~says:None;
    fun what ~pattern ~with_ ~says ->
      if not (String.is_substring mapping ~substring:pattern)
      then failf "%s: the mapping has no %S to change" what pattern;
      check what (String.substr_replace_first mapping ~pattern ~with_) ~says:(Some says)
  in
  let refuse = refuser "md-number-book" in
  refuse
    "a level of a string and a number"
    ~pattern:{|"price": 1|}
    ~with_:{|"price": 0|}
    ~says:{|must be decimals, or numbers|};
  refuse
    "an action that is a number"
    ~pattern:{|"at": 0|}
    ~with_:{|"at": 2|}
    ~says:{|action must be a string|};
  refuse
    "an action the level does not have"
    ~pattern:{|"at": 0|}
    ~with_:{|"at": 3|}
    ~says:{|no level position|};
  refuse
    "no action that removes"
    ~pattern:{|"removes": "delete", |}
    ~with_:""
    ~says:{|removes|};
  let refuse = refuser "md-number-quote" in
  refuse
    "a price that is not a number"
    ~pattern:{|"best_bid_price"|}
    ~with_:{|"instrument_name"|}
    ~says:{|bid.price must be a number|};
  refuse
    "a count"
    ~pattern:{|"best_bid_amount"]|}
    ~with_:{|"best_bid_amount"], "count": 1|}
    ~says:{|found the key|};
  let refuse = refuser "md-number-trades" in
  refuse
    "an each that is not an array"
    ~pattern:{|"each": ["data", "*"]|}
    ~with_:{|"each": ["data"]|}
    ~says:{|each must|};
  refuse
    "a side without one of its values"
    ~pattern:{|, "sell": "A"|}
    ~with_:""
    ~says:{|side.map translates|};
  refuse
    "a price that may be absent"
    ~pattern:{|"price": ["price"]|}
    ~with_:{|"price": ["iv"]|}
    ~says:{|price|};
  refuse
    "a volatility that is a string"
    ~pattern:{|"iv": ["iv"]|}
    ~with_:{|"iv": ["trade_id"]|}
    ~says:{|iv must be a number|};
  refuse
    "a mark the schema does not have"
    ~pattern:{|"mark_px": ["mark_price"]|}
    ~with_:{|"mark_px": ["mark"]|}
    ~says:{|declares no member|}
;;

let () =
  run
    "jsondec_gen"
    [ ( "ir"
      , [ test_case "round trip" `Quick round_trip
        ; test_case "locations" `Quick locations
        ] )
    ; ( "schema"
      , [ test_case "book ticker" `Quick parse_book_ticker
        ; test_case "rejects" `Quick rejects
        ] )
    ; "emit", [ test_case "shapes no venue schema uses yet" `Quick emits ]
    ; ( "meta"
      , [ test_case "rejects" `Quick meta_rejects
        ; test_case "object or array" `Quick object_or_array_rejects
        ] )
    ; ( "md"
      , [ test_case "rejects" `Quick md_rejects
        ; test_case "rejects (strings, quotes)" `Quick md_okx_rejects
        ; test_case "rejects (numbers, fills)" `Quick md_number_rejects
        ] )
    ]
;;
