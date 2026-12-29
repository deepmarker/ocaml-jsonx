open Core
open Alcotest

let dbn_int = Test_dbn_stubs.dbn_int
let dbn_rows_finish_unaligned = Test_dbn_stubs.dbn_rows_finish_unaligned

let int_boundaries () =
  let accepts s expected = check (option int64) s (Some expected) (dbn_int s) in
  let rejects what s = check (option int64) what None (dbn_int s) in
  accepts "0" 0L;
  accepts "-1" (-1L);
  accepts "9007199254740991" 9007199254740991L;
  accepts "-9007199254740991" (-9007199254740991L);
  rejects "int53 + 1" "9007199254740992";
  rejects "-int53 - 1" "-9007199254740992";
  rejects "int64 max" "9223372036854775807";
  rejects "int64 max + 1" "9223372036854775808";
  (* Values in [2^64 - 2^53 + 1, 2^64 - 1] previously wrapped to negative int53
     values because yyjson_get_sint reads the union's i64 directly without
     checking yyjson_is_uint. *)
  rejects "uint64 max (would wrap to -1)" "18446744073709551615";
  rejects "2^64 - int53 (would wrap to -int53)" "18437736874454810625";
  rejects "real" "1.5";
  rejects "string" {|"1"|}
;;

let rows_finish_unaligned () =
  List.iter [ 0; 1; 4; 7 ] ~f:(fun offset ->
    check bool (sprintf "offset %d" offset) true (dbn_rows_finish_unaligned offset))
;;

let () =
  run
    "jsondec_dbn"
    [ "dbn_int", [ test_case "boundaries and uint64 wraparound" `Quick int_boundaries ]
    ; ( "dbn_rows_finish"
      , [ test_case "unaligned buffer and empty range" `Quick rows_finish_unaligned ] )
    ]
;;
