open Core

(** Encoder backend over the same normalized schema IR as [Emit]. *)

type error = Emit.error

let to_string_hum = Emit.to_string_hum
let err fmt = Printf.ksprintf (fun message -> Error ({ message } : Emit.error)) fmt
let encoder_name name = "encode_" ^ Emit.def_type_name name

let scalar_expr scalar ~doc value =
  match (scalar : Ir.scalar) with
  | String -> Ok (sprintf "Yyjson.Mutable.string %s %s" doc value)
  | Bool -> Ok (sprintf "Yyjson.Mutable.bool %s %s" doc value)
  | Int -> Ok (sprintf "Yyjson.Mutable.sint %s %s" doc value)
  | Int64 -> Ok (sprintf "Yyjson.Mutable.sint64 %s %s" doc value)
  | Uint64 -> Ok (sprintf "Yyjson.Mutable.uint64 %s %s" doc value)
  | Float -> Ok (sprintf "Yyjson.Mutable.float %s %s" doc value)
  | Decimal ->
    Ok (sprintf "Yyjson.Mutable.string %s (Jsonx.Dec.Decimal.to_string %s)" doc value)
  | Timestamp ->
    err
      "timestamp encoding is ambiguous because decoding accepts several epoch units; use \
       an explicit wire integer representation"
;;

let rec expr_of_shape shape ~doc value =
  let open Result.Let_syntax in
  match (shape : Ir.shape) with
  | Scalar scalar -> scalar_expr scalar ~doc value
  | Const_string constant -> Ok (sprintf "Yyjson.Mutable.string %s %S" doc constant)
  | Ref name -> Ok (sprintf "%s %s %s" (encoder_name name) doc value)
  | Enum_string values ->
    let%map tags = Emit.enum_tags values in
    sprintf
      "(match %s with %s)"
      value
      (String.concat
         ~sep:" | "
         (List.map tags ~f:(fun (wire, tag) ->
            sprintf "`%s -> Yyjson.Mutable.string %s %S" tag doc wire)))
  | Nullable inner ->
    let%map some = expr_of_shape inner ~doc "value" in
    sprintf
      "(match %s with None -> Yyjson.Mutable.null %s | Some value -> %s)"
      value
      doc
      some
  | Array inner ->
    let%map element = expr_of_shape inner ~doc "element" in
    sprintf
      "(let array = Yyjson.Mutable.create_arr %s in\n\
      \  Array.iter %s ~f:(fun element -> Jsonx.Enc.add_element %s array (%s));\n\
      \  array)"
      doc
      value
      doc
      element
  | Tuple shapes ->
    let names = List.mapi shapes ~f:(fun i _ -> sprintf "v%d" i) in
    let%map elements =
      List.map2_exn shapes names ~f:(fun shape name -> expr_of_shape shape ~doc name)
      |> Result.all
    in
    sprintf
      "(let array = Yyjson.Mutable.create_arr %s in\n  let %s = %s in\n  %s\n  array)"
      doc
      (String.concat ~sep:", " names)
      value
      (String.concat
         ~sep:"\n"
         (List.map elements ~f:(fun element ->
            sprintf "Jsonx.Enc.add_element %s array (%s);" doc element)))
  | Union { discriminator = _; cases } ->
    Ok
      (sprintf
         "(match %s with\n%s)"
         value
         (String.concat
            ~sep:"\n"
            (List.map cases ~f:(fun (case : Ir.case) ->
               sprintf
                 " | `%s value -> %s %s value"
                 (Emit.constructor_of case.def)
                 (encoder_name case.def)
                 doc))))
  | Object _ -> err "%s" Emit.nested_object_refused
  | Object_or_array _ -> err "%s" Emit.object_or_array_refused
;;

let field_statement ~doc ~object_ (field : Ir.field) =
  let open Result.Let_syntax in
  match field.shape, field.presence with
  | Const_string _, _ ->
    let%map encoded = expr_of_shape field.shape ~doc "()" in
    sprintf "  Jsonx.Enc.add_member %s %s %S (%s);" doc object_ field.json_name encoded
  | _, Required ->
    let%map encoded = expr_of_shape field.shape ~doc ("value." ^ field.ocaml_name) in
    sprintf "  Jsonx.Enc.add_member %s %s %S (%s);" doc object_ field.json_name encoded
  | _, Optional ->
    let%map encoded = expr_of_shape field.shape ~doc "present" in
    sprintf
      "  Option.iter value.%s ~f:(fun present ->\n\
      \    Jsonx.Enc.add_member %s %s %S (%s));"
      field.ocaml_name
      doc
      object_
      field.json_name
      encoded
;;

let object_encoder ~type_name ~name fields =
  let open Result.Let_syntax in
  let%map statements =
    List.map fields ~f:(field_statement ~doc:"doc" ~object_:"object_") |> Result.all
  in
  String.concat
    ~sep:"\n"
    ([ sprintf "let %s doc (value : %s) =" name type_name
     ; "  let object_ = Yyjson.Mutable.create_obj doc in"
     ]
     @ statements
     @ [ "  object_"; ";;\n" ])
;;

let def_encoder (name, shape) =
  match (shape : Ir.shape) with
  | Object fields ->
    object_encoder ~type_name:(Emit.def_type_name name) ~name:(encoder_name name) fields
  | _ ->
    Result.map (expr_of_shape shape ~doc:"doc" "value") ~f:(fun expression ->
      sprintf "let %s doc value = %s\n" (encoder_name name) expression)
;;

let root_encoder root =
  let open Result.Let_syntax in
  match (root : Ir.shape) with
  | Object fields -> object_encoder ~type_name:"t" ~name:"encode" fields
  | Union _ ->
    let%map expression = expr_of_shape root ~doc:"doc" "value" in
    sprintf "let encode doc value = %s\n" expression
  | _ -> err "%s" Emit.root_refused
;;

let header t =
  sprintf
    "(* Generated by jsonenc_gen from %s. Do not edit; edit the schema. *)\n"
    t.Ir.id
;;

let ml (t : Ir.t) =
  let open Result.Let_syntax in
  let%bind () = Emit.check_def_names t.defs in
  let%bind types = List.map t.defs ~f:Emit.def_type_of |> Result.all in
  let%bind encoders = List.map t.defs ~f:def_encoder |> Result.all in
  let%bind root_type = Emit.root_mli t.root in
  let%map root_encoder = root_encoder t.root in
  let root_type = List.hd_exn root_type in
  String.concat
    ~sep:"\n"
    ([ header t ^ "\nopen! Core\n" ]
     @ types
     @ encoders
     @ [ root_type
       ; root_encoder
       ; "let to_string value = Jsonx.Enc.to_string (fun doc -> encode doc value)\n"
       ])
;;

let mli (t : Ir.t) =
  let open Result.Let_syntax in
  let%bind () = Emit.check_def_names t.defs in
  let%bind types = List.map t.defs ~f:Emit.def_type_of |> Result.all in
  let%map root = Emit.root_mli t.root in
  let root_type = List.hd_exn root in
  String.concat
    ~sep:"\n"
    (header t :: (types @ [ root_type; "val to_string : t -> string\n" ]))
;;
