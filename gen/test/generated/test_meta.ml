open Core
open Alcotest
module M = Meta_sample

let full =
  {|{"head":{"n":7,"kind":"trade","junk":[1,{"kind":"no"}]},
     "opt":{"id":-3},
     "big":{"a":[[1,2],[3,{"x":"y"}]],"b":"skip me"},
     "levels":[{"seq":4,"ts":"1700000000200","tag":"a"},
               {"seq":9,"ts":"1700000000100"},
               {"seq":2,"ts":"1700000000300","tag":"c"}],
     "names":["x","y","z"],
     "we\"ird?":"kéy"}|}
;;

let read s =
  match M.read s with
  | Some t -> t
  | None -> failf "unexpected fallback on %s" s
;;

let falls_back what s = check bool what true (Option.is_none (M.read s))

let reads_projection () =
  let t = read full in
  check string "kind, past a nested decoy" "trade" t.kind;
  check (option int) "n" (Some 7) t.n;
  check (option int) "negative int" (Some (-3)) t.opt_id;
  check (option int) "min over elements" (Some 1700000000100) t.min_ts;
  check (option int) "max over elements" (Some 9) t.max_seq;
  check (option string) "first present" (Some "a") t.first_tag;
  check (option string) "last of scalars" (Some "z") t.last_name;
  check (option string) "escaped key, unescaped value" (Some "k\xc3\xa9y") t.weird
;;

let optional_absent () =
  let t = read {|{"head":{"kind":"k"}}|} in
  check string "kind" "k" t.kind;
  check (option int) "n" None t.n;
  check (option int) "opt.id" None t.opt_id;
  check (option int) "min_ts" None t.min_ts;
  check (option string) "last_name" None t.last_name;
  let t = read {|{"head":{"kind":"k"},"levels":[],"names":[]}|} in
  check (option int) "empty array reduces to none" None t.min_ts;
  check (option string) "empty array, no last" None t.last_name
;;

let first_duplicate_wins () =
  let t = read {|{"head":{"kind":"first","kind":"second"},"head":{"kind":"third"}}|} in
  check string "first occurrence" "first" t.kind
;;

let fallbacks () =
  falls_back "required object absent" {|{"opt":{"id":1}}|};
  falls_back "required member absent" {|{"head":{"n":1}}|};
  falls_back "rejected member" {|{"head":{"kind":"k"},"error":{}}|};
  falls_back "rejected member, even first" {|{"error":1,"head":{"kind":"k"}}|};
  falls_back "string expected" {|{"head":{"kind":1}}|};
  falls_back "object expected" {|{"head":"k"}|};
  falls_back "array expected" {|{"head":{"kind":"k"},"levels":{}}|};
  falls_back "element not an object" {|{"head":{"kind":"k"},"levels":[1]}|};
  falls_back "not digits" {|{"head":{"kind":"k"},"levels":[{"ts":"12a"}]}|};
  falls_back "signed digits" {|{"head":{"kind":"k"},"levels":[{"ts":"-1"}]}|};
  falls_back "digits as a number" {|{"head":{"kind":"k"},"levels":[{"ts":1}]}|};
  falls_back
    "too many digits"
    {|{"head":{"kind":"k"},"levels":[{"ts":"1234567890123456789"}]}|};
  falls_back "int beyond OCaml's" {|{"head":{"kind":"k","n":9223372036854775807}}|};
  falls_back
    "uint64 max beyond OCaml's"
    {|{"head":{"kind":"k","n":18446744073709551615}}|};
  falls_back "float for an int" {|{"head":{"kind":"k","n":1.5}}|};
  falls_back "malformed" {|{"head":{"kind":"k"}|};
  falls_back "trailing value" {|{"head":{"kind":"k"}} 1|};
  falls_back "trailing garbage" {|{"head":{"kind":"k"}} x|};
  falls_back "root not an object" {|[{"head":{"kind":"k"}}]|};
  falls_back "empty" ""
;;

(* Off-projection members are not validated: that is the point. *)
let skips_the_rest () =
  let t =
    read {|{"head":{"kind":"k"},"other":{"deep":[{"n":"not what any schema says"}]}}|}
  in
  check string "kind" "k" t.kind
;;

(* One member, an object on some messages and an array on others: what is
   read depends on which it is, and the other branch's fields stay absent. *)
let object_or_array () =
  let t = read {|{"head":{"kind":"k"},"either":{"id":"solo","at":5}}|} in
  check (option string) "object: its id" (Some "solo") t.one_id;
  check (option string) "object: no element's id" None t.first_id;
  check (option int) "object: no element's at" None t.min_at;
  let t =
    read {|{"head":{"kind":"k"},"either":[{"at":7},{"id":"b","at":3},{"id":"c"}]}|}
  in
  check (option string) "array: no object id" None t.one_id;
  check (option string) "array: first id present" (Some "b") t.first_id;
  check (option int) "array: least at" (Some 3) t.min_at;
  let t = read {|{"head":{"kind":"k"}}|} in
  check (option string) "absent" None t.one_id;
  falls_back "neither object nor array" {|{"head":{"kind":"k"},"either":"x"}|};
  falls_back "an element not an object" {|{"head":{"kind":"k"},"either":[1]}|};
  falls_back
    "a branch value of the wrong type"
    {|{"head":{"kind":"k"},"either":{"id":1}}|}
;;

let reuse () =
  let big =
    sprintf
      {|{"head":{"kind":"big"},"names":[%s]}|}
      (String.concat ~sep:"," (List.init 50_000 ~f:(sprintf "\"n%d\"")))
  in
  for _ = 1 to 3 do
    check string "big" "big" (read big).kind;
    check (option string) "big last" (Some "n49999") (read big).last_name;
    check string "small after big" "k" (read {|{"head":{"kind":"k"}}|}).kind
  done
;;

let bigstring_of_string s =
  let open Stdlib.Bigarray in
  let b = Array1.create char c_layout (String.length s) in
  String.iteri s ~f:(fun i c -> Array1.set b i c);
  b
;;

(* The slice is what is read: whatever surrounds it is not JSON. *)
let bigstring_slice () =
  let whole = bigstring_of_string full in
  let expected = M.read full in
  check bool "whole buffer" true (Poly.equal expected (M.read_bigstring whole));
  let len = String.length full in
  let framed = bigstring_of_string ("}}}" ^ full ^ "{{{") in
  check
    bool
    "inner slice"
    true
    (Poly.equal expected (M.read_bigstring framed ~pos:3 ~len));
  check
    bool
    "pos alone runs to the end"
    true
    (Poly.equal expected (M.read_bigstring (bigstring_of_string ("}}}" ^ full)) ~pos:3));
  check
    bool
    "empty slice at the end"
    true
    (Option.is_none (M.read_bigstring whole ~pos:len))
;;

(* A slice outside the buffer raises, including where [pos + len] overflows. *)
let bigstring_bounds () =
  let buf = bigstring_of_string full in
  let dim = String.length full in
  let rejects what ?pos ?len () =
    check_raises what (Invalid_argument "read_bigstring") (fun () ->
      ignore (M.read_bigstring ?pos ?len buf : M.t option))
  in
  rejects "negative pos" ~pos:(-1) ();
  rejects "least pos" ~pos:Int.min_value ();
  rejects "negative len" ~len:(-1) ();
  rejects "pos past the end" ~pos:(dim + 1) ();
  rejects "pos past the end, empty" ~pos:(dim + 1) ~len:0 ();
  rejects "len past the end" ~len:(dim + 1) ();
  rejects "slice past the end" ~pos:1 ~len:dim ();
  rejects "pos + len overflows, large pos" ~pos:Int.max_value ~len:32 ();
  rejects "pos + len overflows, large len" ~pos:1 ~len:Int.max_value ()
;;

let () =
  run
    "meta"
    [ ( "read"
      , [ test_case "projection" `Quick reads_projection
        ; test_case "optional absent" `Quick optional_absent
        ; test_case "first duplicate wins" `Quick first_duplicate_wins
        ; test_case "skips the rest" `Quick skips_the_rest
        ; test_case "object or array" `Quick object_or_array
        ; test_case "buffer reuse" `Quick reuse
        ] )
    ; "fallback", [ test_case "cases" `Quick fallbacks ]
    ; ( "bigstring"
      , [ test_case "slice" `Quick bigstring_slice
        ; test_case "bounds" `Quick bigstring_bounds
        ] )
    ]
;;
