open! Core
module Schema = Jsondec_gen.Schema
module Emit = Jsondec_gen.Emit
module Emit_enc = Jsondec_gen.Emit_enc
module Emit_meta = Jsondec_gen.Emit_meta
module Emit_dbn = Jsondec_gen.Emit_dbn

(* Shaped after [sbec], the SBE generator this repository already builds
   codecs with: a schema in, generated OCaml out, wired into a consumer's
   dune rule so the code cannot drift from the schema beside it. *)

let schema_arg = Command.Param.(anon ("SCHEMA.json" %: Command.Param.string))

let parse_or_exit filename =
  match Schema.of_string (In_channel.read_all filename) with
  | Ok ir -> ir
  | Error e ->
    prerr_endline (sprintf "%s: %s" filename (Schema.to_string_hum e));
    exit 1
;;

let dump =
  Command.basic
    ~summary:"parse a schema and print its normalised IR as a sexp"
    (let%map_open.Command filename = schema_arg in
     fun () -> print_s (Jsondec_gen.Ir.sexp_of_t (parse_or_exit filename)))
;;

let check =
  Command.basic
    ~summary:"parse schemas, reporting only failures"
    (let%map_open.Command filenames =
       anon (sequence ("SCHEMA.json" %: Command.Param.string))
     in
     fun () ->
       let failures =
         List.filter_map filenames ~f:(fun filename ->
           match Schema.of_string (In_channel.read_all filename) with
           | Ok _ -> None
           | Error e ->
             printf "FAIL %s\n  %s\n" filename (Schema.to_string_hum e);
             Some filename)
       in
       printf
         "%d/%d parsed\n"
         (List.length filenames - List.length failures)
         (List.length filenames);
       if not (List.is_empty failures) then exit 1)
;;

let gen =
  Command.basic
    ~summary:"generate an OCaml decoder for a schema"
    (let%map_open.Command filename = schema_arg
     and output =
       flag "-o" (optional string) ~doc:"FILE write here instead of standard output"
     and intf =
       flag "-intf" no_arg ~doc:" emit the interface rather than the implementation"
     in
     fun () ->
       let ir = parse_or_exit filename in
       let emitted = if intf then Emit.mli ir else Emit.ml ir in
       match emitted with
       | Error e ->
         prerr_endline (sprintf "%s: %s" filename (Emit.to_string_hum e));
         exit 1
       | Ok code ->
         (match output with
          | None -> print_string code
          | Some output -> Out_channel.write_all output ~data:code))
;;

let gen_encoder =
  Command.basic
    ~summary:"generate an OCaml direct yyjson encoder for a schema"
    (let%map_open.Command filename = schema_arg
     and output =
       flag "-o" (optional string) ~doc:"FILE write here instead of standard output"
     and intf =
       flag "-intf" no_arg ~doc:" emit the interface rather than the implementation"
     in
     fun () ->
       let ir = parse_or_exit filename in
       let emitted = if intf then Emit_enc.mli ir else Emit_enc.ml ir in
       match emitted with
       | Error e ->
         prerr_endline (sprintf "%s: %s" filename (Emit_enc.to_string_hum e));
         exit 1
       | Ok code ->
         (match output with
          | None -> print_string code
          | Some output -> Out_channel.write_all output ~data:code))
;;

let gen_meta =
  Command.basic
    ~summary:
      "generate a reader for a metadata projection of a schema: C++ over simdjson, or C \
       over yyjson"
    (let%map_open.Command filename = schema_arg
     and projection = anon ("PROJECTION.json" %: Command.Param.string)
     and output =
       flag "-o" (optional string) ~doc:"FILE write here instead of standard output"
     and part =
       choose_one
         ~if_nothing_chosen:(Default_to `Ml)
         [ flag "-intf" no_arg ~doc:" emit the OCaml interface"
           |> map ~f:(fun b -> Option.some_if b `Mli)
         ; flag "-cpp" no_arg ~doc:" emit the C++ reader, over simdjson"
           |> map ~f:(fun b -> Option.some_if b `Cpp)
         ; flag "-c" no_arg ~doc:" emit the C reader, over yyjson"
           |> map ~f:(fun b -> Option.some_if b `C)
         ]
     in
     fun () ->
       let ir = parse_or_exit filename in
       let meta =
         match Jsondec_gen.Meta.of_string ir (In_channel.read_all projection) with
         | Ok meta -> meta
         | Error e ->
           prerr_endline (sprintf "%s: %s" projection (Jsondec_gen.Meta.to_string_hum e));
           exit 1
       in
       let code =
         match part with
         | `Ml -> Emit_meta.ml ~ir ~meta
         | `Mli -> Emit_meta.mli ~ir ~meta
         | `Cpp -> Emit_meta.cpp ~ir ~meta
         | `C -> Emit_meta.c ~ir ~meta
       in
       match output with
       | None -> print_string code
       | Some output -> Out_channel.write_all output ~data:code)
;;

let gen_dbn =
  Command.basic
    ~summary:"generate a C reader that writes DBN records for a mapping of a schema"
    (let%map_open.Command filename = schema_arg
     and mapping = anon ("MAPPING.json" %: Command.Param.string)
     and output =
       flag "-o" (optional string) ~doc:"FILE write here instead of standard output"
     and header =
       flag "-header" no_arg ~doc:" emit the C header rather than the C source"
     in
     fun () ->
       let ir = parse_or_exit filename in
       let dbn =
         match Jsondec_gen.Dbn.of_string ir (In_channel.read_all mapping) with
         | Ok dbn -> dbn
         | Error e ->
           prerr_endline (sprintf "%s: %s" mapping (Jsondec_gen.Dbn.to_string_hum e));
           exit 1
       in
       (* A mapping names its schema, so that one cannot be run against the other by
          mistake. *)
       if not (String.equal dbn.schema (Filename.basename filename))
       then (
         prerr_endline
           (sprintf
              "%s: the mapping is for %s, not %s"
              mapping
              dbn.schema
              (Filename.basename filename));
         exit 1);
       let code =
         if header
         then Emit_dbn.header dbn ~schema_id:ir.id
         else Emit_dbn.source dbn ~schema_id:ir.id
       in
       match output with
       | None -> print_string code
       | Some output -> Out_channel.write_all output ~data:code)
;;

let command =
  Command.group
    ~summary:"JSON Schema to direct yyjson codec generators"
    [ "dump", dump
    ; "check", check
    ; "gen", gen
    ; "gen-encoder", gen_encoder
    ; "gen-meta", gen_meta
    ; "gen-dbn", gen_dbn
    ]
;;

let () = Command_unix.run command
