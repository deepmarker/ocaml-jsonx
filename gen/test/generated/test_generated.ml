open Core
open Alcotest
module BT = Gen_decoders.Book_ticker
module DU = Gen_decoders.Depth_update
module SE = Gen_decoders.Stream_event
module NB = Gen_decoders.Nullable_bbo

(* Payload shapes as the venue (Binance) actually sends them. *)

let decimal name d expected_mantissa expected_exponent =
  check int64 (name ^ " mantissa") expected_mantissa (Jsonx.Dec.Decimal.mantissa d);
  check int (name ^ " exponent") expected_exponent (Jsonx.Dec.Decimal.exponent d)
;;

let book_ticker_payload =
  {|{"u":400900217,"s":"BTCUSDT","b":"62817.99","B":"5.21","a":"62818.00","A":"2.19"}|}
;;

let decodes_book_ticker () =
  match BT.of_string book_ticker_payload with
  | Error e -> failf "unexpected error: %s" (Jsonx.Dec.to_string_hum e)
  | Ok t ->
    check int64 "update id is exact" 400900217L t.BT.update_id;
    check string "symbol" "BTCUSDT" t.BT.symbol;
    (* Decimals are carried unscaled and exact, not through a float. *)
    decimal "bid_px" t.BT.bid_px 6281799L (-2);
    decimal "bid_qty" t.BT.bid_qty 521L (-2);
    decimal "ask_px" t.BT.ask_px 6281800L (-2);
    decimal "ask_qty" t.BT.ask_qty 219L (-2)
;;

(* An update id well above 2^53, where anything routed through a float would
   round. This is the class of bug the direct-decoding path exists to avoid. *)
let large_update_id () =
  let payload = {|{"u":9223372036854775807,"s":"X","b":"1","B":"1","a":"1","A":"1"}|} in
  match BT.of_string payload with
  | Error e -> failf "unexpected error: %s" (Jsonx.Dec.to_string_hum e)
  | Ok t -> check int64 "exact at int64 max" Int64.max_value t.BT.update_id
;;

(* A side with no resting order is [null], a named member can be too, and an
   absent nullable member is still a missing one. *)
let nullable_members () =
  match
    NB.of_string {|{"coin":"BTC","note":null,"bbo":[{"px":"64247.0","n":3},null]}|}
  with
  | Error e -> failf "unexpected error: %s" (Jsonx.Dec.to_string_hum e)
  | Ok t ->
    check (option (option string)) "null note is present and null" (Some None) t.NB.note;
    (match t.NB.bbo with
     | Some bid, None -> check int "bid orders" 3 bid.NB.n
     | _ -> fail "expected a bid and no ask");
    (match NB.of_string {|{"coin":"BTC","bbo":[null,null]}|} with
     | Ok t -> check bool "both sides empty" true (Option.is_none (fst t.NB.bbo))
     | Error e -> failf "absent note: %s" (Jsonx.Dec.to_string_hum e));
    check
      bool
      "a null where the schema forbids it is refused"
      true
      (Result.is_error (NB.of_string {|{"coin":null,"bbo":[null,null]}|}))
;;

let depth_payload =
  {|{"e":"depthUpdate","E":1785143892783,"T":1785143892782,"s":"BTCUSDT",
     "U":41,"u":42,"pu":40,
     "b":[["62817.99","5.21"],["62817.98","1.00"]],
     "a":[["62818.00","2.19"]]}|}
;;

let decodes_depth () =
  match DU.of_string depth_payload with
  | Error e -> failf "unexpected error: %s" (Jsonx.Dec.to_string_hum e)
  | Ok t ->
    check string "symbol" "BTCUSDT" t.DU.symbol;
    check int64 "event time" 1785143892783L t.DU.event_time;
    check int64 "first update id" 41L t.DU.first_update_id;
    check int64 "last update id" 42L t.DU.last_update_id;
    check (option int64) "pu is present here" (Some 40L) t.DU.prev_update_id;
    check int "bid levels" 2 (Array.length t.DU.bids);
    check int "ask levels" 1 (Array.length t.DU.asks);
    let px, qty = t.DU.bids.(0) in
    decimal "first bid px" px 6281799L (-2);
    decimal "first bid qty" qty 521L (-2);
    (* [T] is on the wire but not in the schema; unknown members are ignored
       rather than refused, which is what additionalProperties says. *)
    ()
;;

let optional_member_absent () =
  let payload = {|{"e":"depthUpdate","E":1,"s":"X","U":1,"u":2,"b":[],"a":[]}|} in
  match DU.of_string payload with
  | Error e -> failf "unexpected error: %s" (Jsonx.Dec.to_string_hum e)
  | Ok t ->
    check (option int64) "pu absent yields None" None t.DU.prev_update_id;
    check int "empty book" 0 (Array.length t.DU.bids)
;;

let reports_failures () =
  let fails what expected result =
    match result with
    | Ok _ -> failf "%s: should have been refused" what
    | Error e -> check string what expected (Jsonx.Dec.to_string_hum e)
  in
  fails
    "missing member names the field"
    "A: expected a value, found no such member"
    (BT.of_string {|{"u":1,"s":"X","b":"1","B":"1","a":"1"}|});
  fails
    "wrong type names the field"
    "s: expected string, found number"
    (BT.of_string {|{"u":1,"s":5,"b":"1","B":"1","a":"1","A":"1"}|});
  fails
    "a JSON number is not a decimal"
    "b: expected decimal string, found number"
    (BT.of_string {|{"u":1,"s":"X","b":1.5,"B":"1","a":"1","A":"1"}|});
  fails "not an object" "<root>: expected object, found array" (BT.of_string "[]");
  (* A required member the venue omitted. *)
  fails
    "missing required E"
    "E: expected a value, found no such member"
    (DU.of_string {|{"e":"depthUpdate","s":"X","U":1,"u":2,"b":[],"a":[]}|});
  (* The discriminator has to match. *)
  fails
    "wrong discriminator"
    {|e: expected "depthUpdate", found "trade"|}
    (DU.of_string {|{"e":"trade","E":1,"s":"X","U":1,"u":2,"b":[],"a":[]}|});
  (* A malformed level must name the array index and the position within it,
     or a bad level in a deep book is unfindable. *)
  fails
    "level of the wrong length"
    "b[0]: expected array of 2, found array of 3"
    (DU.of_string
       {|{"e":"depthUpdate","E":1,"s":"X","U":1,"u":2,"b":[["1","2","3"]],"a":[]}|});
  fails
    "bad element inside a level"
    "b[1][0]: expected decimal string, found number"
    (DU.of_string
       {|{"e":"depthUpdate","E":1,"s":"X","U":1,"u":2,"b":[["1","2"],[3,"4"]],"a":[]}|})
;;

(* Combined-stream frames, copied verbatim from the venue so the union is
   exercised against what it actually sends rather than something invented to
   suit the schema. *)

let depth_frame =
  {|{"stream":"btcusdt@depth@100ms","data":{"e":"depthUpdate","E":1785143892783,"T":1785143892782,"s":"BTCUSDT","U":41,"u":42,"pu":40,"b":[["62817.99","5.21"]],"a":[["62818.00","2.19"]]}}|}
;;

let trade_frame =
  {|{"stream":"btcusdt@trade","data":{"e":"trade","E":1785143892783,"T":1785143892782,"s":"BTCUSDT","t":123,"p":"62818.00","q":"0.1","m":false}}|}
;;

let dispatches_on_the_discriminator () =
  (match SE.of_string depth_frame with
   | Error e -> failf "depth: %s" (Jsonx.Dec.to_string_hum e)
   | Ok { SE.stream; data = `Depth_update d } ->
     check string "stream" "btcusdt@depth@100ms" stream;
     check int64 "first update id" 41L d.SE.first_update_id;
     check int "bid levels" 1 (Array.length d.SE.bids)
   | Ok _ -> fail "the depth frame decoded as the wrong case");
  match SE.of_string trade_frame with
  | Error e -> failf "trade: %s" (Jsonx.Dec.to_string_hum e)
  | Ok { SE.stream; data = `Trade t } ->
    check string "stream" "btcusdt@trade" stream;
    check int64 "trade id" 123L t.SE.trade_id;
    (* Generated through the timestamp converter, so this also proves a
       [Core.Time_ns.Alternate_sexp.t] field compiles in both the .ml and the
       .mli -- which a text assertion on the emitted source cannot. *)
    check
      (option int)
      "trade time, read as milliseconds"
      (Some 1_785_143_892_782_000_000)
      (Option.map t.SE.trade_time ~f:Time_ns.to_int_ns_since_epoch);
    check bool "buyer is maker" false t.SE.buyer_is_maker;
    decimal "price" t.SE.price 6281800L (-2)
  | Ok _ -> fail "the trade frame decoded as the wrong case"
;;

(* A venue adding an event must fail at the frame that introduced it, naming
   what the schema does understand -- not decode as one of the cases it
   happens to share members with. *)
let unknown_discriminator () =
  let frame = {|{"stream":"btcusdt@kline_1m","data":{"e":"kline","E":1,"s":"X"}}|} in
  match SE.of_string frame with
  | Ok _ -> fail "an unmodelled event should have been refused"
  | Error e ->
    check
      string
      "names the member and the cases it knows"
      {|data.e: expected "depthUpdate" | "trade", found "kline"|}
      (Jsonx.Dec.to_string_hum e)
;;

let absent_discriminator () =
  match SE.of_string {|{"stream":"x","data":{"E":1}}|} with
  | Ok _ -> fail "an event with no discriminator should have been refused"
  | Error e ->
    check
      string
      "names the missing member"
      "data.e: expected a value, found no such member"
      (Jsonx.Dec.to_string_hum e)
;;

let () =
  run
    "generated"
    [ ( "book_ticker"
      , [ test_case "decodes a real frame" `Quick decodes_book_ticker
        ; test_case "large update id" `Quick large_update_id
        ] )
    ; ( "depth_update"
      , [ test_case "decodes a real frame" `Quick decodes_depth
        ; test_case "optional member absent" `Quick optional_member_absent
        ] )
    ; ( "stream_event"
      , [ test_case
            "dispatches on the discriminator"
            `Quick
            dispatches_on_the_discriminator
        ; test_case "unknown discriminator" `Quick unknown_discriminator
        ; test_case "absent discriminator" `Quick absent_discriminator
        ] )
    ; "nullable", [ test_case "null members decode as options" `Quick nullable_members ]
    ; "errors", [ test_case "reports failures" `Quick reports_failures ]
    ]
;;
