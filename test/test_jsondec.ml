open Core
open Alcotest
module Decimal = Jsonx.Dec.Decimal

let dec f payload = Jsonx.Dec.of_string f payload
let root f = dec (fun v -> f (Jsonx.Dec.cursor v))

(* Every assertion runs after [of_string] has freed the document, so a
   passing test is also evidence that nothing returned borrows it. *)
let check_ok name expected actual =
  match actual with
  | Ok x -> check string name expected x
  | Error e -> failf "%s: unexpected error %s" name (Jsonx.Dec.to_string_hum e)
;;

let check_err name expected = function
  | Ok _ -> failf "%s: expected a failure" name
  | Error e -> check string name expected (Jsonx.Dec.to_string_hum e)
;;

let scalars () =
  check_ok
    "string member"
    "BTCUSDT"
    (root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) {|{"s":"BTCUSDT"}|});
  check_ok
    "exact int64"
    "9223372036854775807"
    (root
       (fun c -> Int64.to_string (Jsonx.Dec.req c "u" Jsonx.Dec.int64))
       {|{"u":9223372036854775807}|});
  check_ok
    "embedded NUL survives"
    "a\000b"
    (root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) "{\"s\":\"a\\u0000b\"}");
  check_ok
    "absent optional"
    "none"
    (root
       (fun c -> Option.value (Jsonx.Dec.opt c "nope" Jsonx.Dec.string) ~default:"none")
       {|{"s":"x"}|})
;;

let integer_boundaries () =
  let int64_of s = dec (fun v -> Int64.to_string (Jsonx.Dec.int64 v)) s in
  check_ok "2^53+1 stays exact" "9007199254740993" (int64_of "9007199254740993");
  check_ok "int64 min" "-9223372036854775808" (int64_of "-9223372036854775808");
  (* Must be refused rather than wrapped to -1. *)
  check_err
    "u64 above int64 max"
    "<root>: expected integer representable as int64, found number"
    (int64_of "18446744073709551615");
  check_ok
    "u64 bit pattern via uint64"
    "-1"
    (dec (fun v -> Int64.to_string (Jsonx.Dec.uint64 v)) "18446744073709551615");
  check_err
    "real is not an integer"
    "<root>: expected integer representable as int64, found number"
    (int64_of "3.5");
  (* [int] must refuse rather than truncate to 63 bits. *)
  check_err
    "does not fit an OCaml int"
    "<root>: expected integer representable as an OCaml int, found number"
    (dec (fun v -> Int.to_string (Jsonx.Dec.int v)) "9223372036854775807")
;;

let error_paths () =
  check_err
    "missing member"
    "s: expected a value, found no such member"
    (root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) {|{"x":1}|});
  check_err
    "wrong type names the field"
    "s: expected string, found number"
    (root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) {|{"s":1}|});
  check_err
    "not an object"
    "<root>: expected object, found array"
    (root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) "[]");
  (* Only that it is reported, not raised; the wording is yyjson's. *)
  (match root (fun c -> Jsonx.Dec.req c "s" Jsonx.Dec.string) "{oops" with
   | Ok _ -> fail "malformed JSON should not decode"
   | Error e ->
     check string "malformed JSON is reported" "valid JSON" e.Jsonx.Dec.expected);
  (* The failing index and the nested field must both reach the path. *)
  let level v = Jsonx.Dec.req (Jsonx.Dec.cursor v) "p" Jsonx.Dec.string in
  check_err
    "array index and nested field"
    "b[1].p: expected string, found number"
    (root
       (fun c -> Jsonx.Dec.req c "b" (Jsonx.Dec.list level))
       {|{"b":[{"p":"1.0"},{"p":2}]}|});
  (* An optional member that is present still has to decode, and says so. *)
  check_err
    "a present optional member"
    "s: expected string, found number"
    (root (fun c -> Jsonx.Dec.opt c "s" Jsonx.Dec.string) {|{"s":1}|})
;;

let structure () =
  let join xs = String.concat ~sep:"," xs in
  check_ok
    "list of strings"
    "1.0,2.0"
    (root
       (fun c -> join (Jsonx.Dec.req c "b" (Jsonx.Dec.list Jsonx.Dec.string)))
       {|{"b":["1.0","2.0"]}|});
  check_ok
    "array preserves order"
    "a,b,c"
    (root
       (fun c ->
          join (Array.to_list (Jsonx.Dec.req c "b" (Jsonx.Dec.array Jsonx.Dec.string))))
       {|{"b":["a","b","c"]}|});
  check_ok
    "empty array"
    ""
    (root
       (fun c ->
          join (Array.to_list (Jsonx.Dec.req c "b" (Jsonx.Dec.array Jsonx.Dec.string))))
       {|{"b":[]}|});
  check_ok
    "nullable collapses null"
    "none"
    (root
       (fun c ->
          Option.value
            (Jsonx.Dec.req c "s" (Jsonx.Dec.nullable Jsonx.Dec.string))
            ~default:"none")
       {|{"s":null}|});
  let depth_update c =
    Jsonx.Dec.req c "e" (Jsonx.Dec.const_string "depthUpdate");
    "ok"
  in
  check_ok "const discriminator" "ok" (root depth_update {|{"e":"depthUpdate"}|});
  check_err
    "wrong discriminator"
    {|e: expected "depthUpdate", found "trade"|}
    (root depth_update {|{"e":"trade"}|})
;;

let enums () =
  let show v =
    match Jsonx.Dec.enum_string [ "BUY", `Buy; "SELL", `Sell ] v with
    | `Buy -> "buy"
    | `Sell -> "sell"
  in
  check_ok "maps a known string" "buy" (dec show {|"BUY"|});
  check_ok "and the other case" "sell" (dec show {|"SELL"|});
  (* A venue adding a case has to fail at the frame that introduced it,
     naming the set that was understood -- otherwise the only evidence is a
     value quietly missing downstream. *)
  check_err
    "an unknown case lists the set"
    {|<root>: expected "BUY" | "SELL", found "SHORT"|}
    (dec show {|"SHORT"|});
  check_err
    "not a string at all"
    {|<root>: expected "BUY" | "SELL", found number|}
    (dec show "5")
;;

let unions () =
  let event =
    Jsonx.Dec.union
      ~discriminator:"e"
      [ ( "trade"
        , fun v ->
            sprintf "trade %Ld" (Jsonx.Dec.req (Jsonx.Dec.cursor v) "t" Jsonx.Dec.int64)
        )
      ; ("depthUpdate", fun _ -> "depth")
      ]
  in
  check_ok "selects the case" "trade 7" (dec event {|{"e":"trade","t":7}|});
  check_ok "and the other" "depth" (dec event {|{"e":"depthUpdate"}|});
  check_err
    "an unknown tag names the member"
    {|e: expected "trade" | "depthUpdate", found "kline"|}
    (dec event {|{"e":"kline"}|});
  check_err
    "a case's own refusal keeps its path"
    "t: expected integer, found string"
    (dec event {|{"e":"trade","t":"7"}|})
;;

(* A record read in the document's own key order, which is the case the
   cursor optimises, and the shape a generated decoder produces. *)
let depth_update () =
  let decode c =
    Jsonx.Dec.req c "e" (Jsonx.Dec.const_string "depthUpdate");
    let event_time = Jsonx.Dec.req c "E" Jsonx.Dec.int64 in
    let symbol = Jsonx.Dec.req c "s" Jsonx.Dec.string in
    let first = Jsonx.Dec.req c "U" Jsonx.Dec.int64 in
    let last = Jsonx.Dec.req c "u" Jsonx.Dec.int64 in
    let bids = Jsonx.Dec.req c "b" (Jsonx.Dec.list (Jsonx.Dec.array Jsonx.Dec.string)) in
    sprintf "%s %Ld %Ld-%Ld %d" symbol event_time first last (List.length bids)
  in
  check_ok
    "binance depth update"
    "SUIUSDT 1769040135865 9715935278415-9715935286029 2"
    (root
       decode
       {|{"e":"depthUpdate","E":1769040135865,"s":"SUIUSDT","U":9715935278415,"u":9715935286029,"b":[["1.4695","8017.6"],["1.4725","187.6"]],"a":[]}|})
;;

let member_iteration () =
  let names v = String.concat ~sep:"," (List.map (Jsonx.Dec.members v) ~f:fst) in
  check_ok "names in document order" "a,b,c" (dec names {|{"a":1,"b":2,"c":3}|});
  check_ok "empty object" "" (dec names {|{}|});
  (* Keys are length-correct, as everywhere else. *)
  check_ok "NUL in a key" "a\000b" (dec names "{\"a\\u0000b\":1}");
  let total v =
    Int.to_string
      (Jsonx.Dec.fold_members v ~init:0 ~f:(fun acc _ x -> acc + Jsonx.Dec.int x))
  in
  check_ok "fold reaches every value" "6" (dec total {|{"a":1,"b":2,"c":3}|});
  check_err "not an object" "<root>: expected object, found array" (dec names "[]")
;;

let show_decimal d = sprintf "%Ld e%d" (Decimal.mantissa d) (Decimal.exponent d)

let tuples () =
  let level v =
    let a, b = Jsonx.Dec.tuple2 Jsonx.Dec.decimal Jsonx.Dec.decimal v in
    sprintf "%s / %s" (show_decimal a) (show_decimal b)
  in
  check_ok
    "a price/quantity level"
    "14695 e-4 / 80176 e-1"
    (dec level {|["1.4695","8017.6"]|});
  (* The length is part of the contract, so neither short nor long passes. *)
  check_err
    "too short"
    "<root>: expected array of 2, found array of 1"
    (dec level {|["1.0"]|});
  check_err
    "too long"
    "<root>: expected array of 2, found array of 3"
    (dec level {|["1.0","2.0","3.0"]|});
  check_err "not an array" "<root>: expected array of 2, found object" (dec level {|{}|});
  (* The failing position has to reach the path, or a bad level in a deep
     book is unfindable. *)
  check_err
    "a bad element names its index"
    "[1]: expected decimal string, found number"
    (dec level {|["1.0",2.0]|});
  let triple v =
    let s, i, b = Jsonx.Dec.tuple3 Jsonx.Dec.string Jsonx.Dec.int Jsonx.Dec.bool v in
    sprintf "%s/%d/%b" s i b
  in
  check_ok "tuple3" "a/1/true" (dec triple {|["a",1,true]|});
  check_err
    "tuple3 too short"
    "<root>: expected array of 3, found array of 2"
    (dec triple {|["a",1]|});
  let quad v =
    let s, i, b, f =
      Jsonx.Dec.tuple4 Jsonx.Dec.string Jsonx.Dec.int Jsonx.Dec.bool Jsonx.Dec.decimal v
    in
    sprintf "%s/%d/%b/%s" s i b (Jsonx.Dec.Decimal.to_string f)
  in
  check_ok "tuple4" "a/1/true/2.50" (dec quad {|["a",1,true,"2.50"]|});
  check_err
    "tuple4 too long"
    "<root>: expected array of 4, found array of 5"
    (dec quad {|["a",1,true,"2.50",0]|});
  check_err
    "tuple4 names the failing position"
    "[3]: expected decimal string, found number"
    (dec quad {|["a",1,true,2]|});
  (* [array] fills a presized result; a failure part way must still name
     its index, and a later good element must not hide it. *)
  let strings v =
    String.concat ~sep:"," (Array.to_list (Jsonx.Dec.array Jsonx.Dec.string v))
  in
  check_ok "array of strings" "a,b,c" (dec strings {|["a","b","c"]|});
  check_err
    "array names the first bad index"
    "[1]: expected string, found number"
    (dec strings {|["a",1,"c",2]|});
  check_err
    "array on a non-array"
    "<root>: expected array, found object"
    (dec strings {|{}|});
  let floats v =
    String.concat
      ~sep:","
      (Array.to_list (Array.map (Jsonx.Dec.array Jsonx.Dec.float v) ~f:Float.to_string))
  in
  check_ok "array of floats" "1.5,2.,3.25" (dec floats "[1.5,2,3.25]");
  let levels v =
    Int.to_string
      (Array.length
         (Jsonx.Dec.array (Jsonx.Dec.tuple2 Jsonx.Dec.decimal Jsonx.Dec.decimal) v))
  in
  check_ok "array of levels" "2" (dec levels {|[["1.0","2.0"],["3.0","4.0"]]|});
  check_err
    "a bad level names both indices"
    "[1][0]: expected decimal string, found number"
    (dec levels {|[["1.0","2.0"],[3,"4.0"]]|});
  let list_of_strings v = String.concat ~sep:"," (Jsonx.Dec.list Jsonx.Dec.string v) in
  check_err
    "list names the bad index"
    "[2]: expected string, found number"
    (dec list_of_strings {|["a","b",3]|})
;;

let decimal_member () =
  let read key = root (fun c -> show_decimal (Jsonx.Dec.req c key Jsonx.Dec.decimal)) in
  check_ok "decimal member" "6281799 e-2" (read "b" {|{"b":"62817.99"}|});
  check_ok "integral decimal" "1 e0" (read "b" {|{"b":"1"}|});
  check_ok
    "a boxed decimal"
    "1234567890123456789 e0"
    (read "b" {|{"b":"1234567890123456789"}|});
  (* A venue decimal is a string on the wire; a JSON number is not one, and
     silently accepting it would lose the exactness the type promises. *)
  check_err
    "a JSON number is not a decimal string"
    "b: expected decimal string, found number"
    (read "b" {|{"b":62817.99}|});
  check_err
    "malformed decimal is refused"
    {|b: expected decimal string, found "1e-8"|}
    (read "b" {|{"b":"1e-8"}|})
;;

let decimal_parse () =
  let parse s = Option.value_map (Decimal.of_string s) ~default:"none" ~f:show_decimal in
  check string "plain" "6281799 e-2" (parse "62817.99");
  check string "negative" "-521 e-2" (parse "-5.21");
  check string "integer" "1000000 e0" (parse "1000000");
  check string "leading plus" "521 e-2" (parse "+5.21");
  check string "trailing zeros kept" "6861580 e-2" (parse "68615.80");
  (* Anything that is not a plain decimal must be refused, not guessed. *)
  check string "exponent notation" "none" (parse "1e-8");
  check string "two points" "none" (parse "1.2.3");
  check string "stray character" "none" (parse "12a4");
  check string "empty" "none" (parse "");
  check string "sign only" "none" (parse "-");
  (* The limit is the int64, not a digit count: nineteen digits fit up to
     [Int64.max_value], and not one past it. *)
  check string "nineteen digits" "1234567890123456789 e0" (parse "1234567890123456789");
  check
    string
    "the largest mantissa"
    "9223372036854775807 e0"
    (parse "9223372036854775807");
  check string "one past it" "none" (parse "9223372036854775808");
  check string "twenty digits" "none" (parse "12345678901234567890");
  check
    string
    "the most negative"
    "-9223372036854775807 e0"
    (parse "-9223372036854775807");
  check string "min_value, which has no negation" "none" (parse "-9223372036854775808");
  (* Spot 24h volumes Binance sent on 2026-09-14: nineteen digits as sent,
     but their trailing zeros are what stops them being immediate, so they
     go. *)
  check string "a spot volume" "179596687013 e-1" (parse "17959668701.30000000");
  check string "another" "21503818426 e0" (parse "21503818426.00000000");
  check
    string
    "trailing zeros past the limit"
    "179596687013 e0"
    (parse "179596687013.000000000");
  (* When even without them the decimal is boxed, the digits sent are kept
     as long as the int64 holds them. *)
  check
    string
    "boxed keeps its zeros"
    "2345678901234567890 e-1"
    (parse "234567890123456789.0");
  check
    string
    "but not what packs without them"
    "123456789012345678 e0"
    (parse "123456789012345678.0");
  check
    string
    "a zero that would overflow"
    "9223372036854775807 e-3"
    (parse "9223372036854775.8070");
  (* A zero followed by a digit is significant, and overflows like one. *)
  check string "an inner zero past the limit" "none" (parse "9223372036854775.8080")
;;

(* The line between the two forms, seen from outside: whatever form a value
   takes, it is the same value, and equal to itself built any other way. *)
let decimal_forms () =
  let d s = Option.value_exn (Decimal.of_string s) in
  let roundtrip what s = check string what s (Decimal.to_string (d s)) in
  roundtrip "the largest immediate mantissa" "144115188075855871";
  roundtrip "one past it" "144115188075855872";
  roundtrip "the smallest" "-144115188075855871";
  roundtrip "one below" "-144115188075855872";
  roundtrip "thirty-one decimals" "0.0000000000000000000000000000001";
  roundtrip "thirty-two" "0.00000000000000000000000000000001";
  roundtrip "a boxed spot size" "1795966870130000001";
  let equal what expected a b = check bool what expected (Decimal.equal a b) in
  let create mantissa exponent = Decimal.create ~mantissa ~exponent in
  equal
    "parsed and created agree when immediate"
    true
    (d "62817.99")
    (create 6281799L (-2));
  equal "and when boxed" true (d "1795966870130000001") (create 1795966870130000001L 0);
  equal
    "boxed values compare by content"
    true
    (create Int64.max_value (-3))
    (create Int64.max_value (-3));
  equal
    "an immediate and a boxed are different"
    false
    (create 1L 0)
    (create Int64.max_value 0);
  equal "the exponent counts" false (d "1.0") (d "1");
  equal "a positive exponent is boxed and still equal" true (create 5L 2) (create 5L 2);
  let ordered what a b = check bool what true (Decimal.compare a b < 0) in
  ordered "by mantissa" (d "1") (d "2");
  ordered "then by exponent" (create 1L (-2)) (create 1L (-1));
  ordered "across forms" (d "5") (d "1234567890123456789");
  ordered "negative across forms" (d "-1234567890123456789") (d "-5");
  check
    string
    "neg of the immediate edge"
    "144115188075855871"
    (Decimal.to_string (Decimal.neg (d "-144115188075855871")));
  check
    string
    "neg of a boxed"
    "-1795966870130000001"
    (Decimal.to_string (Decimal.neg (d "1795966870130000001")));
  check string "abs" "5.21" (Decimal.to_string (Decimal.abs (d "-5.21")));
  check bool "sign" true (Sign.equal Sign.Neg (Decimal.sign (d "-0.1")));
  check bool "zero" true (Decimal.equal Decimal.zero (d "0"));
  let sexp_roundtrip s =
    let x = d s in
    check
      bool
      ("sexp round trips " ^ s)
      true
      (Decimal.equal x (Decimal.t_of_sexp (Decimal.sexp_of_t x)))
  in
  List.iter
    [ "62817.99"; "-0.5"; "1795966870130000001"; "0.00000000000000000000000000000001" ]
    ~f:sexp_roundtrip
;;

let decimal_scaled () =
  let show = Option.value_map ~default:"none" ~f:Int64.to_string in
  let scaled s ~scale = show (Decimal.to_scaled s ~scale) in
  check string "price scale" "62817990000000" (scaled "62817.99" ~scale:9);
  check string "exact tick" "1" (scaled "0.000000001" ~scale:9);
  check string "size scale" "521000000" (scaled "5.21" ~scale:8);
  (* Ties round towards +infinity, matching Bigdecimal.round. *)
  check string "positive tie" "1" (scaled "0.0000000005" ~scale:9);
  check string "negative tie" "0" (scaled "-0.0000000005" ~scale:9);
  check string "negative tie, larger" "-2" (scaled "-0.0000000025" ~scale:9);
  check string "overflows int64" "none" (scaled "99999999999" ~scale:9);
  check
    string
    "a boxed decimal scales"
    "17959668701"
    (scaled "17959668701.30000001" ~scale:0)
;;

let decimal_scaled_created () =
  let show = Option.value_map ~default:"none" ~f:Int64.to_string in
  let scaled (mantissa, exponent) ~scale =
    show (Decimal.scaled (Decimal.create ~mantissa ~exponent) ~scale)
  in
  check string "at the price scale" "62817990000000" (scaled (6281799L, -2) ~scale:9);
  check string "a negative keeps its sign" "-521000000" (scaled (-521L, -2) ~scale:8);
  check string "dropping digits rounds" "1" (scaled (6L, -4) ~scale:3);
  check
    string
    "overflow is none, not a wrap"
    "none"
    (scaled (Int64.max_value, 0) ~scale:1);
  check string "exponent out of range" "none" (scaled (1L, 0) ~scale:19);
  check string "zero cannot overflow" "0" (scaled (0L, 0) ~scale:18);
  (* A mantissa at the int64's edge, which [of_string] accepts, rounds without
     overflowing on the way. *)
  check string "the edge rounds up" "9223372037" (scaled (Int64.max_value, -9) ~scale:0);
  check
    string
    "the negative edge rounds down"
    "-9223372037"
    (scaled (Int64.neg Int64.max_value, -9) ~scale:0);
  check string "a negative tie still rounds up" "-2" (scaled (-25L, -1) ~scale:0);
  check
    string
    "a tie at the widest divisor"
    "1"
    (scaled (500000000000000000L, -18) ~scale:0);
  (* The immediate edge, where a multiply leaves the OCaml int but not
     necessarily the int64. *)
  check
    string
    "an immediate scaled by 1e9 overflows"
    "none"
    (scaled (144115188075855871L, 0) ~scale:9);
  check
    string
    "but 1e1 fits"
    "1441151880758558710"
    (scaled (144115188075855871L, 0) ~scale:1)
;;

(* [scaled_exn] and [scaled_capped_exn] are [scaled] for an encoder that
   raises once per message instead of taking an option apart per field. The
   capped one computes an immediate decimal scaled up in integer arithmetic
   of its own, so both are held to [scaled] over every form, sign and
   direction of scale -- the overflow edge above all, where capping instead
   of refusing would publish a value the old path dropped. *)
let decimal_scaled_raising () =
  let show f =
    try Int64.to_string (f ()) with
    | Decimal.Overflow -> "overflow"
  in
  let show_int f =
    try Int.to_string (f ()) with
    | Decimal.Overflow -> "overflow"
  in
  let st = Random.State.make [| 20260915 |] in
  let digits n =
    String.init n ~f:(fun _ -> Char.of_int_exn (48 + Random.State.int st 10))
  in
  let random () =
    let sign = if Random.State.bool st then "-" else "" in
    let whole = digits (1 + Random.State.int st 19) in
    match Random.State.int st 3 with
    | 0 -> sign ^ whole
    | _ -> sprintf "%s%s.%s" sign whole (digits (Random.State.int st 12))
  in
  let edges =
    [ "0"
    ; "1"
    ; "-1"
    ; "4294967295"
    ; "4294967296"
    ; "0.5"
    ; "-0.5"
    ; "144115188075855871"
    ; "-144115188075855871"
    ; "9223372036854775807"
    ; "-9223372036854775807"
    ; "922337203685477580"
    ; "92233720368547758.07"
    ; "4611686018427387903"
    ; "4611686018427387904"
    ; "-4611686018427387904"
    ; "-4611686018427387905"
    ]
  in
  let caps = [ 1; 0xFFFF_FFFF; Int.max_value ] in
  let disagreements s =
    match Decimal.of_string s with
    | None -> []
    | Some d ->
      List.concat_map (List.range (-20) 21) ~f:(fun scale ->
        let expected_exn =
          Option.value_map
            (Decimal.scaled d ~scale)
            ~default:"overflow"
            ~f:Int64.to_string
        in
        let got_exn = show (fun () -> Decimal.scaled_exn d ~scale) in
        let exn_mismatch =
          Option.some_if
            (not (String.equal expected_exn got_exn))
            (sprintf
               "scaled_exn %s ~scale:%d: %s, scaled says %s"
               s
               scale
               got_exn
               expected_exn)
        in
        exn_mismatch
        :: List.map caps ~f:(fun cap ->
          let expected =
            match Decimal.scaled d ~scale with
            | None -> "overflow"
            | Some v when Int64.( > ) v (Int64.of_int cap) -> Int.to_string cap
            | Some v ->
              Option.value_map (Int64.to_int v) ~default:"overflow" ~f:Int.to_string
          in
          let got = show_int (fun () -> Decimal.scaled_capped_exn d ~scale ~cap) in
          Option.some_if
            (not (String.equal expected got))
            (sprintf
               "scaled_capped_exn %s ~scale:%d ~cap:%d: %s, expected %s"
               s
               scale
               cap
               got
               expected))
        |> List.filter_opt)
  in
  let corpus = edges @ List.init 3_000 ~f:(fun _ -> random ()) in
  check
    (list string)
    "agree with scaled"
    []
    (List.concat_map corpus ~f:disagreements |> Fn.flip List.take 5)
;;

(* [Jsonx.Dec.decimal] reads through [Yyjson.packed_decimal], which parses in C
   off the document and falls back to [Decimal.of_string] for anything it
   does not pack. The two must agree on every string -- on the value, and on
   whether it is immediate, since the C side builds the immediate form
   itself -- or which frames decode, and how, would depend on which path
   ran. Edge cases first, then seeded corpora over the characters and
   lengths that matter. *)
let decimal_in_place () =
  let expected_packed = function
    | None -> Yyjson.not_a_packed_decimal
    | Some d ->
      let m = Decimal.mantissa d
      and e = Decimal.exponent d in
      let limit = Int64.of_int ((1 lsl 57) - 1) in
      if
        e >= -31
        && e <= 0
        && Int64.( <= ) (Int64.abs m) limit
        && not (Int64.equal m Int64.min_value)
      then (Int64.to_int_exn m lsl 5) lor (e + 31)
      else Yyjson.not_a_packed_decimal
  in
  let read f json =
    match dec f json with
    | Ok x -> x
    | Error e -> failf "%s: %s" json (Jsonx.Dec.to_string_hum e)
  in
  let disagreements s =
    let parsed = Decimal.of_string s in
    let json = sprintf "%S" s in
    let packed = read Yyjson.packed_decimal json in
    let decoded =
      match dec Jsonx.Dec.decimal json with
      | Ok d -> Some d
      | Error _ -> None
    in
    let show = Option.value_map ~default:"none" ~f:show_decimal in
    List.filter_opt
      [ Option.some_if
          (packed <> expected_packed parsed)
          (sprintf
             "in place %S: expected=%d got=%d (%s)"
             s
             (expected_packed parsed)
             packed
             (show parsed))
      ; Option.some_if
          (not ([%equal: Decimal.t option] decoded parsed))
          (sprintf
             "Jsonx.Dec.decimal %S: expected=%s got=%s"
             s
             (show parsed)
             (show decoded))
      ]
  in
  let edge_cases =
    [ "62817.99"
    ; "-5.21"
    ; "+5.21"
    ; "1000000"
    ; "68615.80"
    ; "0.00304"
    ; ".5"
    ; "5."
    ; "007.5"
    ; "-0"
    ; "0"
    ; ".0"
    ; "0."
    ; "-.000"
    ; "99999999999999999"
    ; "-99999999999999999"
    ; "0.0000000000000001"
    ; "999999999999999999"
    ; "1234567890123456789"
    ; "0.00000000000000001"
    ; "0.000000000000000001"
    ; "1e-8"
    ; "1E5"
    ; "1.2.3"
    ; "12a4"
    ; ""
    ; "-"
    ; "+"
    ; "."
    ; "--5"
    ; "+-5"
    ; " 5"
    ; "5 "
    ; "0x10"
    ; "inf"
    ; "nan"
    ; "1_000"
    ; "17959668701.30000000"
    ; "21503818426.00000000"
    ; "0.000000000000000000"
    ; "12345678901.00000001"
    ; "9223372036854775807"
    ; "9223372036854775808"
    ; "-9223372036854775808"
    ; "12345678901234567890"
    ; "9223372036854775.8070"
    ; "9223372036854775.8080"
    ; "179596687013.000000000"
    ; "144115188075855871"
    ; "144115188075855872"
    ; "-144115188075855871"
    ; "-144115188075855872"
    ; "14411518807585587.10"
    ; "14411518807585587.20"
    ; "1441151880758558.710"
    ; "0.0000000000000000000000000000001"
    ; "0.00000000000000000000000000000001"
    ; "0.10000000000000000000000000000000"
    ; "0.00000000000000000000000000000010"
    ; "1.0000000000000000000000000000000000000000"
    ; "123456789012345678.0"
    ; "234567890123456789.0"
    ]
  in
  check (list string) "edge cases" [] (List.concat_map edge_cases ~f:disagreements);
  let st = Random.State.make [| 20260913 |] in
  let alphabet = "01234567890123456789012345678901234567890123456789.-+e" in
  let random () =
    String.init (Random.State.int st 23) ~f:(fun _ ->
      alphabet.[Random.State.int st (String.length alphabet)])
  in
  let mismatches =
    List.concat_map (List.init 20_000 ~f:(fun _ -> random ())) ~f:disagreements
  in
  check (list string) "20000 random strings" [] (List.take mismatches 5);
  (* Around the immediate form's edges: sixteen to twenty significant digits,
     a point anywhere, and runs of trailing zeros, which are what the two
     sides' shared rule is about. *)
  let digits n =
    String.init n ~f:(fun _ -> Char.of_int_exn (48 + Random.State.int st 10))
  in
  let long () =
    let sign = if Random.State.int st 3 = 0 then "-" else "" in
    let significant = digits (15 + Random.State.int st 6) in
    let at = Random.State.int st (String.length significant + 1) in
    let zeros = String.make (Random.State.int st 35) '0' in
    let body = String.prefix significant at ^ "." ^ String.drop_prefix significant at in
    sign ^ body ^ zeros
  in
  let mismatches =
    List.concat_map (List.init 20_000 ~f:(fun _ -> long ())) ~f:disagreements
  in
  check (list string) "20000 long decimals" [] (List.take mismatches 5);
  (* Neither reads a number as a decimal: a venue decimal is a string. *)
  check int "a JSON number" Yyjson.not_a_packed_decimal (read Yyjson.packed_decimal "1.5");
  check int "a boolean" Yyjson.not_a_packed_decimal (read Yyjson.packed_decimal "true")
;;

(* The unit is decided by magnitude, as [Encodings.time_auto] decides it, and
   the two must agree exactly. The threshold is the year 3000 in
   milliseconds, which as nanoseconds does not fit an OCaml int -- so just
   below it a value is read as milliseconds and then refused, not wrapped. *)
let timestamps () =
  let ns v = Int.to_string (Time_ns.to_int_ns_since_epoch (Jsonx.Dec.timestamp v)) in
  check_ok "milliseconds" "1785143892783000000" (dec ns "1785143892783");
  check_ok
    "microseconds, above the threshold"
    "1785143892783123000"
    (dec ns "1785143892783123");
  check_ok
    "exactly the threshold is microseconds"
    "32503680000000000"
    (dec ns "32503680000000");
  check_err
    "just below it is milliseconds, and too large"
    "<root>: expected timestamp representable as an OCaml int, found number"
    (dec ns "32503679999999");
  (* The same trap on the other branch: as nanoseconds this overflows int64
     itself, so a guard on the product would see a wrapped value that fits. *)
  check_err
    "microseconds too large to scale are refused, not wrapped"
    "<root>: expected timestamp representable as an OCaml int, found number"
    (dec ns "9300000000000000");
  check_err
    "a real is not a timestamp"
    "<root>: expected integer timestamp, found number"
    (dec ns "1.5");
  (* Binance's "0"-means-absent quirk is the caller's business, not this
     converter's: a string is refused. *)
  check_err
    "a string is refused"
    "<root>: expected integer timestamp, found string"
    (dec ns {|"0"|})
;;

(* What the success path is for: a decimal that fits costs nothing, and a
   level of two costs only its tuple. Measured rather than assumed, because
   one [Some] or [Ok] creeping back in would show up nowhere else. *)
let allocation () =
  let doc =
    Yyjson.of_string {|[["62817.99","5.21000000"],["62817.98","17959668701.30000000"]]|}
  in
  let root = Yyjson.value_of_doc doc in
  let levels = Option.value_exn (Yyjson.array_values root) in
  let price =
    Option.value_exn (Yyjson.arr_get (Option.value_exn (Yyjson.arr_get root 0)) 0)
  in
  let words f =
    ignore (Sys.opaque_identity (f ()));
    let before = Gc.minor_words () in
    for _ = 1 to 1000 do
      ignore (Sys.opaque_identity (f ()))
    done;
    (Gc.minor_words () - before) / 1000
  in
  check int "a decimal" 0 (words (fun () -> Jsonx.Dec.decimal price));
  (* The tuple (3), yyjson's array cursor with its option (6), and a value
     handle with its option for each position (10). Nothing per decimal, the
     boxed-looking spot size included: without its trailing zeros it packs. *)
  check
    int
    "a level"
    19
    (words (fun () -> Jsonx.Dec.tuple2 Jsonx.Dec.decimal Jsonx.Dec.decimal levels.(1)));
  check
    int
    "a level through decimal_pair: the tuple alone"
    3
    (words (fun () -> Jsonx.Dec.decimal_pair levels.(1)));
  Yyjson.free_doc doc
;;

(* [decimal_pair] is a faster [tuple2 decimal decimal], and nothing else: on
   every input the two must decode the same pair or refuse with the same
   message, including the inputs that make the fast path give up. *)
let decimal_pairs () =
  let outcome decode json =
    match dec decode json with
    | Ok (a, b) -> sprintf "%s / %s" (show_decimal a) (show_decimal b)
    | Error e -> "error: " ^ Jsonx.Dec.to_string_hum e
  in
  let disagreement json =
    let generic = outcome (Jsonx.Dec.tuple2 Jsonx.Dec.decimal Jsonx.Dec.decimal) json
    and pair = outcome Jsonx.Dec.decimal_pair json in
    Option.some_if
      (not (String.equal generic pair))
      (sprintf "%s: tuple2=%s decimal_pair=%s" json generic pair)
  in
  let st = Random.State.make [| 20260914 |] in
  let digits n =
    String.init n ~f:(fun _ -> Char.of_int_exn (48 + Random.State.int st 10))
  in
  let element () =
    match Random.State.int st 8 with
    | 0 -> sprintf "%S" (digits (18 + Random.State.int st 3))
    | 1 -> "1.5"
    | 2 -> {|"1e-8"|}
    | 3 -> "null"
    | 4 -> {|["1"]|}
    | _ ->
      let whole = digits (1 + Random.State.int st 9) in
      sprintf {|"%s.%s"|} whole (digits (Random.State.int st 9))
  in
  let random () =
    match Random.State.int st 10 with
    | 0 -> "[" ^ element () ^ "]"
    | 1 -> sprintf "[%s,%s,%s]" (element ()) (element ()) (element ())
    | 2 -> {|{"p":"1"}|}
    | 3 -> {|"1.0"|}
    | _ -> sprintf "[%s,%s]" (element ()) (element ())
  in
  let edges =
    [ {|["62817.99","5.21"]|}
    ; {|["62817.99","17959668701.30000000"]|}
    ; {|["1795966870130000001","5"]|}
    ; {|["5","1795966870130000001"]|}
    ; {|[]|}
    ; {|["1"]|}
    ; {|["1","2","3"]|}
    ; {|[1,"2"]|}
    ; {|["1",2]|}
    ; {|["x","2"]|}
    ; "{}"
    ; "null"
    ]
  in
  let corpus = edges @ List.init 5_000 ~f:(fun _ -> random ()) in
  check
    (list string)
    "same as tuple2"
    []
    (List.filter_map corpus ~f:disagreement |> Fn.flip List.take 5)
;;

(* [string_float_float] is a faster [tuple3 string float float], and nothing
   else: the same triple or the same refusal on every input, including the ones
   that make the fast path give up. *)
let string_float_floats () =
  let outcome decode json =
    match dec decode json with
    | Ok (a, b, c) -> sprintf "%S / %h / %h" a b c
    | Error e -> "error: " ^ Jsonx.Dec.to_string_hum e
  in
  let disagreement json =
    let generic =
      outcome (Jsonx.Dec.tuple3 Jsonx.Dec.string Jsonx.Dec.float Jsonx.Dec.float) json
    and level = outcome Jsonx.Dec.string_float_float json in
    Option.some_if
      (not (String.equal generic level))
      (sprintf "%s: tuple3=%s string_float_float=%s" json generic level)
  in
  let st = Random.State.make [| 20261218 |] in
  let element () =
    match Random.State.int st 9 with
    | 0 -> {|"new"|}
    | 1 -> "64000.5"
    | 2 -> "10"
    | 3 -> "-0.25"
    | 4 -> "1e300"
    | 5 -> "null"
    | 6 -> {|"1"|}
    | 7 -> "[1]"
    | _ -> "18446744073709551615"
  in
  let random () =
    match Random.State.int st 8 with
    | 0 -> sprintf "[%s]" (element ())
    | 1 -> sprintf "[%s,%s]" (element ()) (element ())
    | 2 -> sprintf "[%s,%s,%s,%s]" (element ()) (element ()) (element ()) (element ())
    | 3 -> {|{"a":1}|}
    | _ -> sprintf "[%s,%s,%s]" (element ()) (element ()) (element ())
  in
  let edges =
    [ {|["new",64000.5,10]|}; {|["delete",63999,0]|}; {|[]|}; "{}"; "null"; {|"x"|} ]
  in
  let corpus = edges @ List.init 5_000 ~f:(fun _ -> random ()) in
  check
    (list string)
    "same as tuple3"
    []
    (List.filter_map corpus ~f:disagreement |> Fn.flip List.take 5)
;;

(* What it is for: a level costs its tuple, its string and its two boxed
   floats, and not a cursor, a handle and an option per position. *)
let string_float_float_allocation () =
  let doc = Yyjson.of_string {|["new",64000.5,10]|} in
  let level = Yyjson.value_of_doc doc in
  let words f =
    ignore (Sys.opaque_identity (f ()));
    let before = Gc.minor_words () in
    for _ = 1 to 1000 do
      ignore (Sys.opaque_identity (f ()))
    done;
    (Gc.minor_words () - before) / 1000
  in
  let generic =
    words (fun () ->
      Jsonx.Dec.tuple3 Jsonx.Dec.string Jsonx.Dec.float Jsonx.Dec.float level)
  and fast = words (fun () -> Jsonx.Dec.string_float_float level) in
  (* The tuple (4), the string (2) and the two floats (4), and the option of
     the string it was read through (2). *)
  check int "a level" 12 fast;
  check bool "far below the generic reader" true (fast * 2 < generic);
  Yyjson.free_doc doc
;;

let () =
  run
    "jsondec"
    [ ( "decimal"
      , [ test_case "of_string" `Quick decimal_parse
        ; test_case "forms" `Quick decimal_forms
        ; test_case "to_scaled" `Quick decimal_scaled
        ; test_case "scaled" `Quick decimal_scaled_created
        ; test_case "scaled, raising" `Quick decimal_scaled_raising
        ; test_case "in place" `Quick decimal_in_place
        ; test_case "allocation" `Quick allocation
        ] )
    ; ( "runtime"
      , [ test_case "scalars" `Quick scalars
        ; test_case "integer boundaries" `Quick integer_boundaries
        ; test_case "error paths" `Quick error_paths
        ; test_case "structure" `Quick structure
        ; test_case "enums" `Quick enums
        ; test_case "unions" `Quick unions
        ; test_case "timestamps" `Quick timestamps
        ; test_case "member iteration" `Quick member_iteration
        ; test_case "decimal member" `Quick decimal_member
        ; test_case "tuples" `Quick tuples
        ; test_case "decimal pairs" `Quick decimal_pairs
        ; test_case "string float float" `Quick string_float_floats
        ; test_case "string float float allocation" `Quick string_float_float_allocation
        ; test_case "depth update" `Quick depth_update
        ] )
    ]
;;
