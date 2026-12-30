open Core

(** {!Ir} into OCaml source.

    One backend among several the IR is meant to support: this one emits a
    record and a decoder over {!Jsonx.Dec}. A market data writer or a metadata
    projection would be siblings, reading the same IR, which is why the IR
    carries no notion of any of them.

    Shapes outside what this pass supports are refused rather than
    approximated. A generator that silently emits less than its schema
    promises is the failure mode worth designing against. *)

type error = { message : string } [@@deriving sexp_of]

let to_string_hum { message } = message
let err fmt = Printf.ksprintf (fun message -> Error { message }) fmt

(* The OCaml type a scalar decodes to, and the Jsonx.Dec accessor that reads
   it. A decimal stays unscaled and exact: see Jsonx.Dec.Decimal. *)
let scalar_type : Ir.scalar -> string = function
  | String -> "string"
  | Bool -> "bool"
  | Int -> "int"
  | Int64 -> "int64"
  | Uint64 -> "int64"
  | Float -> "float"
  | Decimal -> "Jsonx.Dec.Decimal.t"
  (* Qualified rather than bare: the generated .mli carries no [open Core]. *)
  | Timestamp -> "Core.Time_ns.Alternate_sexp.t"
;;

let scalar_accessor : Ir.scalar -> string = function
  | String -> "Jsonx.Dec.string"
  | Bool -> "Jsonx.Dec.bool"
  | Int -> "Jsonx.Dec.int"
  | Int64 -> "Jsonx.Dec.int64"
  | Uint64 -> "Jsonx.Dec.uint64"
  | Float -> "Jsonx.Dec.float"
  | Decimal -> "Jsonx.Dec.decimal"
  | Timestamp -> "Jsonx.Dec.timestamp"
;;

(* A $def becomes a type and a decoder named after it. The decoder raises, as
   the root's [decode] does; only [of_yyjson] and [of_string] return a
   result, and the names keep that distinction visible. *)
let def_type_name name =
  String.map (String.lowercase name) ~f:(fun c -> if Char.is_alphanum c then c else '_')
;;

let def_decoder_name name = "decode_" ^ def_type_name name

(* Enums and unions become polymorphic variants, so they can sit wherever a
   type can -- as an envelope's [data] member, say -- without the generator
   inventing a name for the type and hoisting a declaration for it.

   A wire spelling that does not start with a letter -- Binance's
   "24hrTicker" -- cannot be a tag as it stands, so it gets a leading V
   rather than a refusal: the spelling is the venue's to choose. *)
let constructor_of name =
  let tag = String.capitalize (def_type_name name) in
  if String.is_empty tag || not (Char.is_alpha tag.[0]) then "V" ^ tag else tag
;;

(* Two enum values normalising to one tag -- "a-b" and "a_b" -- would leave
   the decoder unable to say which it read, so they are refused, as
   colliding $defs names are. *)
let enum_tags values =
  let tags = List.map values ~f:(fun v -> v, constructor_of v) in
  match List.find_a_dup tags ~compare:(fun (_, a) (_, b) -> String.compare a b) with
  | None -> Ok tags
  | Some (value, tag) ->
    err "enum value %S is not alone in mapping to the OCaml tag `%s" value tag
;;

(* A tuple or an option needs parentheses wherever it nests. Something
   already wrapped, or a single word, does not: doubling them up is noise in
   code people have to read. *)
let parenthesise ty =
  if
    (not (String.mem ty ' '))
    || (String.is_prefix ty ~prefix:"(" && String.is_suffix ty ~suffix:")")
  then ty
  else sprintf "(%s)" ty
;;

let poly_variant alternatives = sprintf "[ %s ]" (String.concat ~sep:" | " alternatives)

let nested_object_refused =
  "nested objects are not supported; give it a $defs entry and $ref it"
;;

(* A decoder would need a type for "object or array"; nothing has needed one
   yet, only gen-meta's projections, which read through it. *)
let object_or_array_refused =
  "a oneOf of an object and an array is read by gen-meta only; a decoder for it is not \
   generated"
;;

let rec type_of_shape (shape : Ir.shape) =
  let open Result.Let_syntax in
  match shape with
  | Scalar s -> Ok (scalar_type s)
  | Const_string _ -> Ok "unit"
  | Ref name -> Ok (def_type_name name)
  | Enum_string values ->
    let%map tags = enum_tags values in
    poly_variant (List.map tags ~f:(fun (_, tag) -> "`" ^ tag))
  | Union { discriminator = _; cases } ->
    Ok
      (poly_variant
         (List.map cases ~f:(fun (c : Ir.case) ->
            sprintf "`%s of %s" (constructor_of c.def) (def_type_name c.def))))
  | Nullable inner ->
    let%map ty = type_of_shape inner in
    sprintf "%s option" (parenthesise ty)
  | Array inner ->
    let%map ty = type_of_shape inner in
    sprintf "%s array" (parenthesise ty)
  | Tuple shapes ->
    let%map tys = List.map shapes ~f:type_of_shape |> Result.all in
    sprintf "(%s)" (String.concat ~sep:" * " (List.map tys ~f:parenthesise))
  | Object _ -> err "%s" nested_object_refused
  | Object_or_array _ -> err "%s" object_or_array_refused
;;

(* The outermost type of a definition or a record field needs no parentheses
   of its own; only a nested one does. *)
let type_of_shape_bare shape =
  Result.map (type_of_shape shape) ~f:(fun ty ->
    if String.is_prefix ty ~prefix:"(" && String.is_suffix ty ~suffix:")"
    then String.drop_suffix (String.drop_prefix ty 1) 1
    else ty)
;;

let rec decoder_of_shape (shape : Ir.shape) =
  let open Result.Let_syntax in
  match shape with
  | Scalar s -> Ok (scalar_accessor s)
  | Const_string expected -> Ok (sprintf "(Jsonx.Dec.const_string %S)" expected)
  | Ref name -> Ok (def_decoder_name name)
  | Enum_string values ->
    let%map tags = enum_tags values in
    sprintf
      "(Jsonx.Dec.enum_string [ %s ])"
      (String.concat
         ~sep:"; "
         (List.map tags ~f:(fun (v, tag) -> sprintf "%S, `%s" v tag)))
  | Union { discriminator; cases } ->
    (* One case per line. A three-hundred-character line is legible to the
       compiler and useless in a review diff, which is the only reason these
       files are checked in at all. *)
    Ok
      (sprintf
         "(Jsonx.Dec.union ~discriminator:%S\n     [ %s ])"
         discriminator
         (String.concat
            ~sep:"\n     ; "
            (List.map cases ~f:(fun (c : Ir.case) ->
               sprintf
                 "%S, (fun v -> `%s (%s v))"
                 c.tag
                 (constructor_of c.def)
                 (def_decoder_name c.def)))))
  | Nullable inner ->
    let%map d = decoder_of_shape inner in
    sprintf "(Jsonx.Dec.nullable %s)" d
  | Array inner ->
    let%map d = decoder_of_shape inner in
    sprintf "(Jsonx.Dec.array %s)" d
  (* A book level. Decoded by a dedicated reader because a depth frame holds
     dozens of them; it decides exactly what [tuple2] would. *)
  | Tuple [ Scalar Decimal; Scalar Decimal ] -> Ok "Jsonx.Dec.decimal_pair"
  (* An [action, price, size] level, with its numbers as JSON numbers. *)
  | Tuple [ Scalar String; Scalar Float; Scalar Float ] ->
    Ok "Jsonx.Dec.string_float_float"
  | Tuple [ a; b ] ->
    let%bind da = decoder_of_shape a in
    let%map db = decoder_of_shape b in
    sprintf "(Jsonx.Dec.tuple2 %s %s)" da db
  | Tuple [ a; b; c ] ->
    let%bind da = decoder_of_shape a in
    let%bind db = decoder_of_shape b in
    let%map dc = decoder_of_shape c in
    sprintf "(Jsonx.Dec.tuple3 %s %s %s)" da db dc
  | Tuple [ a; b; c; d ] ->
    let%bind da = decoder_of_shape a in
    let%bind db = decoder_of_shape b in
    let%bind dc = decoder_of_shape c in
    let%map dd = decoder_of_shape d in
    sprintf "(Jsonx.Dec.tuple4 %s %s %s %s)" da db dc dd
  | Tuple shapes ->
    err
      "positional arrays of %d elements are not supported (2, 3 or 4)"
      (List.length shapes)
  | Object _ -> err "%s" nested_object_refused
  | Object_or_array _ -> err "%s" object_or_array_refused
;;

(* What a field contributes: its record entry, if any, and the binding that
   reads it. A [const] contributes only a check — there is nothing to store,
   since its value is known from the schema. *)
type emitted =
  { record_entry : (string * string) option (** name, type *)
  ; binding : string
  }

let field_of (f : Ir.field) =
  let open Result.Let_syntax in
  let%bind accessor = decoder_of_shape f.shape in
  match f.shape with
  | Ir.Const_string _ ->
    Ok
      { record_entry = None
      ; binding = sprintf "  let () = Jsonx.Dec.req c %S %s in" f.json_name accessor
      }
  | _ ->
    let%map ty = type_of_shape f.shape in
    (match f.presence with
     | Ir.Required ->
       { record_entry = Some (f.ocaml_name, ty)
       ; binding =
           sprintf "  let %s = Jsonx.Dec.req c %S %s in" f.ocaml_name f.json_name accessor
       }
     | Ir.Optional ->
       { record_entry = Some (f.ocaml_name, sprintf "%s option" (parenthesise ty))
       ; binding =
           sprintf "  let %s = Jsonx.Dec.opt c %S %s in" f.ocaml_name f.json_name accessor
       })
;;

(* $defs are emitted in declaration order, so a definition that refers to a
   later one will not compile. That is a loud failure rather than a silent
   one, and ordering them is the schema author's business for now. *)
let unwrap_decoder d =
  if String.is_prefix d ~prefix:"(" && String.is_suffix d ~suffix:")"
  then String.drop_suffix (String.drop_prefix d 1) 1
  else d
;;

let record_of ~type_name emitted =
  let entries = List.filter_map emitted ~f:(fun e -> e.record_entry) in
  match entries with
  | [] -> sprintf "type %s = unit [@@deriving sexp_of]\n" type_name
  | entries ->
    let lines =
      List.mapi entries ~f:(fun i (name, ty) ->
        sprintf "  %c %s : %s" (if i = 0 then '{' else ';') name ty)
    in
    sprintf
      "type %s =\n%s\n  }\n[@@deriving sexp_of]\n"
      type_name
      (String.concat ~sep:"\n" lines)
;;

(* The construction is annotated with its type because two records in one
   generated module may share a field name -- a union's cases routinely do --
   and OCaml would otherwise resolve the fields against whichever record was
   declared last, which is a type error at best and the wrong record at
   worst.

   The decoder raises [Jsonx.Dec.Refused] rather than returning a result, so
   the bindings are plain [let]s: see Jsonx.Dec's decoders. An object with no
   members to read still has to be checked to be an object. *)
let decoder_of ~type_name ~decoder_name emitted =
  let entries = List.filter_map emitted ~f:(fun e -> e.record_entry) in
  let construct =
    match entries with
    | [] -> "  ()"
    | entries ->
      sprintf
        "  ({ %s } : %s)"
        (String.concat ~sep:"; " (List.map entries ~f:fst))
        type_name
  in
  let cursor =
    match emitted with
    | [] -> "  let (_ : Yyjson.obj_cursor) = Jsonx.Dec.cursor value in"
    | _ -> "  let c = Jsonx.Dec.cursor value in"
  in
  String.concat
    ~sep:"\n"
    ([ sprintf "let %s value =" decoder_name; cursor ]
     @ List.map emitted ~f:(fun e -> e.binding)
     @ [ construct; ";;\n" ])
;;

(* Two $defs whose names normalise to the same OCaml identifier would shadow
   one another silently -- OCaml lets a type be redefined -- so they are
   refused here rather than surfacing as a puzzling error in generated code
   that nobody wrote. *)
let check_def_names defs =
  let seen = String.Table.create () in
  let clash =
    List.find_map defs ~f:(fun (name, _) ->
      let key = def_type_name name in
      match Hashtbl.add seen ~key ~data:name with
      | `Ok -> None
      | `Duplicate -> Some (Hashtbl.find_exn seen key, name, key))
  in
  match clash with
  | None -> Ok ()
  | Some (a, b, key) -> err "$defs %S and %S both map to the OCaml type name %S" a b key
;;

let record_def name fields =
  let open Result.Let_syntax in
  let%map emitted = List.map fields ~f:field_of |> Result.all in
  let type_name = def_type_name name in
  record_of ~type_name emitted
  ^ "\n"
  ^ decoder_of ~type_name ~decoder_name:(def_decoder_name name) emitted
;;

let def_of (name, (shape : Ir.shape)) =
  match shape with
  | Object fields -> record_def name fields
  | _ ->
    let open Result.Let_syntax in
    let%bind ty = type_of_shape_bare shape in
    let%map decoder = decoder_of_shape shape in
    sprintf
      "type %s = %s [@@deriving sexp_of]\n\nlet %s = %s\n"
      (def_type_name name)
      ty
      (def_decoder_name name)
      (unwrap_decoder decoder)
;;

let def_type_of (name, (shape : Ir.shape)) =
  match shape with
  | Object fields ->
    Result.map
      (List.map fields ~f:field_of |> Result.all)
      ~f:(fun emitted -> record_of ~type_name:(def_type_name name) emitted)
  | _ ->
    Result.map (type_of_shape_bare shape) ~f:(fun ty ->
      sprintf "type %s = %s [@@deriving sexp_of]\n" (def_type_name name) ty)
;;

(* The root is where a refusal becomes a result, once per message: every
   decoder beneath it raises. *)
let entry_points =
  "\n\
   let of_yyjson value = Jsonx.Dec.run decode value\n\
   let of_string payload = Jsonx.Dec.of_string decode payload\n"
;;

let root_refused =
  "the root of a schema must be an object, an array or a discriminated union"
;;

let root_ml (root : Ir.shape) =
  let open Result.Let_syntax in
  match root with
  | Ir.Object fields ->
    let%map emitted = List.map fields ~f:field_of |> Result.all in
    [ record_of ~type_name:"t" emitted
    ; decoder_of ~type_name:"t" ~decoder_name:"decode" emitted ^ entry_points
    ]
  | Ir.Union _ | Ir.Array _ ->
    let%bind ty = type_of_shape_bare root in
    let%map decoder = decoder_of_shape root in
    [ sprintf "type t = %s [@@deriving sexp_of]\n" ty
    ; sprintf "let decode = %s\n" (unwrap_decoder decoder) ^ entry_points
    ]
  | _ -> err "%s" root_refused
;;

let root_mli (root : Ir.shape) =
  let open Result.Let_syntax in
  let vals =
    "val of_yyjson : Yyjson.value -> (t, Jsonx.Dec.error) result\n\
     val of_string : string -> (t, Jsonx.Dec.error) result\n"
  in
  match root with
  | Ir.Object fields ->
    let%map emitted = List.map fields ~f:field_of |> Result.all in
    [ record_of ~type_name:"t" emitted; vals ]
  | Ir.Union _ | Ir.Array _ ->
    let%map ty = type_of_shape_bare root in
    [ sprintf "type t = %s [@@deriving sexp_of]\n" ty; vals ]
  | _ -> err "%s" root_refused
;;

let header (t : Ir.t) =
  sprintf "(* Generated by jsondec_gen from %s. Do not edit; edit the schema. *)\n" t.id
;;

let ml (t : Ir.t) =
  let open Result.Let_syntax in
  let%bind () = check_def_names t.defs in
  let%bind defs = List.map t.defs ~f:def_of |> Result.all in
  let%map root = root_ml t.root in
  (* [open!]: a schema whose types need nothing from Core would otherwise be
     an unused open, which the build refuses. *)
  String.concat ~sep:"\n" ((header t ^ "\nopen! Core\n") :: (defs @ root))
;;

let mli (t : Ir.t) =
  let open Result.Let_syntax in
  let%bind () = check_def_names t.defs in
  let%bind defs = List.map t.defs ~f:def_type_of |> Result.all in
  let%map root = root_mli t.root in
  String.concat ~sep:"\n" (header t :: (defs @ root))
;;
