open Core

(** JSON Schema (a deliberate subset) into {!Ir}.

    The subset is small on purpose. Anything outside it is {e refused},
    naming the offending pointer, rather than quietly ignored: a schema that
    appears to promise something the generated parser does not enforce is
    worse than no schema. That is also why this does not build on
    [Json_schema] from json-data-encoding, which drops keywords it does not
    model and would discard the [x-ocaml-*] annotations entirely. *)

type error =
  { pointer : string
  ; message : string
  }
[@@deriving sexp_of]

let to_string_hum { pointer; message } = sprintf "%s: %s" pointer message
let err loc message = Error { pointer = loc.Ir.pointer; message }
let errf loc fmt = Printf.ksprintf (fun s -> err loc s) fmt

let of_jsondec loc (e : Jsonx.Dec.error) =
  { pointer = loc.Ir.pointer; message = Jsonx.Dec.to_string_hum e }
;;

(* Runs a Jsonx.Dec decoder, which raises, as a step in this parser, which
   returns results. *)
let lift loc decode value =
  match Jsonx.Dec.run decode value with
  | Ok x -> Ok x
  | Error e -> Error (of_jsondec loc e)
;;

(* Every keyword the subset understands. A schema object carrying anything
   else is refused. *)
let known_keywords =
  String.Set.of_list
    [ "$schema"
    ; "$id"
    ; "$ref"
    ; "$defs"
    ; "title"
    ; "description"
    ; "type"
    ; "properties"
    ; "required"
    ; "additionalProperties"
    ; "items"
    ; "prefixItems"
    ; "const"
    ; "enum"
    ; "oneOf"
    ; "x-ocaml-name"
    ; "x-ocaml-type-name"
    ; "x-ocaml-repr"
    ; "x-ocaml-converter"
    ; "x-ocaml-discriminator"
    ; "x-ocaml-nullable"
    ]
;;

let members loc value =
  match lift loc Jsonx.Dec.members value with
  | Error _ as e -> e
  | Ok ms -> Ok (String.Map.of_alist_reduce ms ~f:(fun _ last -> last))
;;

let reject_unknown loc map =
  let unknown = List.filter (Map.keys map) ~f:(fun k -> not (Set.mem known_keywords k)) in
  match unknown with
  | [] -> Ok ()
  | ks -> errf loc "unsupported keyword(s): %s" (String.concat ~sep:", " ks)
;;

let opt_string loc map key =
  match Map.find map key with
  | None -> Ok None
  | Some v -> Result.map (lift (Ir.child loc key) Jsonx.Dec.string v) ~f:Option.some
;;

let string_list loc map key =
  match Map.find map key with
  | None -> Ok []
  | Some v -> lift (Ir.child loc key) (Jsonx.Dec.list Jsonx.Dec.string) v
;;

(* An OCaml field name. Derived by lowercasing when the schema does not say,
   which is why [x-ocaml-name] exists: Binance spells distinct fields [u] and
   [U], [b] and [B], and those would collide. Collisions are caught below. *)
let ocaml_name_of loc ~json_name ~annotated =
  match annotated with
  | Some name -> Ok name
  | None ->
    let candidate =
      String.map (String.lowercase json_name) ~f:(fun c ->
        if Char.is_alphanum c then c else '_')
    in
    if String.is_empty candidate || not (Char.is_alpha candidate.[0])
    then errf loc "cannot derive an OCaml name from %S; give it an x-ocaml-name" json_name
    else Ok candidate
;;

let scalar_of loc ~typ ~repr ~converter =
  match typ, repr, converter with
  | "string", _, Some "decimal" -> Ok Ir.Decimal
  | "string", _, Some c -> errf loc "unknown converter %S" c
  | "string", _, None -> Ok Ir.String
  | "boolean", _, _ -> Ok Ir.Bool
  | "number", _, _ -> Ok Ir.Float
  | "integer", _, Some "timestamp" -> Ok Ir.Timestamp
  | "integer", _, Some c -> errf loc "unknown converter %S for an integer" c
  | "integer", None, _ -> Ok Ir.Int
  | "integer", Some "int", _ -> Ok Ir.Int
  | "integer", Some "int64", _ -> Ok Ir.Int64
  | "integer", Some "uint64", _ -> Ok Ir.Uint64
  | "integer", Some r, _ -> errf loc "unknown x-ocaml-repr %S for an integer" r
  | t, _, _ -> errf loc "unsupported type %S" t
;;

(* A union case's wire tag is the [const] its [$defs] entry gives the
   discriminator. Reading it while the union is parsed -- rather than leaving
   it to a later pass -- is the reason the already-parsed [$defs] are
   threaded through everything below: an [Ir.t] is then never observable in a
   half-resolved state, and no backend has to know that such a state exists. *)
let tag_of ~defs loc ~discriminator ~def =
  match List.Assoc.find defs def ~equal:String.equal with
  | None ->
    errf
      loc
      "no $defs entry named %S (a case must be declared before the union that uses it)"
      def
  | Some (Ir.Object fields) ->
    (match List.find fields ~f:(fun f -> String.equal f.Ir.json_name discriminator) with
     | Some { Ir.shape = Ir.Const_string tag; _ } -> Ok tag
     | Some _ ->
       errf
         loc
         "%S in $defs/%s must be a const for a union to discriminate on it"
         discriminator
         def
     | None -> errf loc "$defs/%s has no %S member to discriminate on" def discriminator)
  | Some _ -> errf loc "$defs/%s is not an object, so it cannot be a union case" def
;;

let rec shape_of ~defs loc value =
  let open Result.Let_syntax in
  let%bind map = members loc value in
  let%bind () = reject_unknown loc map in
  let%bind shape =
    match Map.find map "$ref" with
    | Some r ->
      let rloc = Ir.child loc "$ref" in
      let%bind target = lift rloc Jsonx.Dec.string r in
      (match String.chop_prefix target ~prefix:"#/$defs/" with
       | Some name -> Ok (Ir.Ref name)
       | None -> errf rloc "only local #/$defs/ references are supported, got %S" target)
    | None -> shape_of_body ~defs loc map
  in
  (* [x-ocaml-nullable] says the member may be [null] on the wire, which the
     keyword set of the supported subset cannot say of a [$ref] or a bare
     type. Decoded as an option. *)
  match Map.find map "x-ocaml-nullable" with
  | None -> Ok shape
  | Some v ->
    let%map nullable = lift (Ir.child loc "x-ocaml-nullable") Jsonx.Dec.bool v in
    if nullable then Ir.Nullable shape else shape

(* [oneOf] is looked for before [type], [const] and [enum], since a union
   carries none of them. *)
and shape_of_body ~defs loc map =
  match Map.find map "oneOf" with
  | Some branches -> union_of ~defs loc map branches
  | None -> shape_of_typed ~defs loc map

and shape_of_typed ~defs loc map =
  let open Result.Let_syntax in
  let%bind const = opt_string loc map "const" in
  match const with
  | Some c -> Ok (Ir.Const_string c)
  | None ->
    let%bind enum = string_list loc map "enum" in
    if not (List.is_empty enum)
    then Ok (Ir.Enum_string enum)
    else (
      let%bind typ = opt_string loc map "type" in
      match typ with
      | None -> err loc "no type, $ref, const, enum or oneOf"
      | Some "object" -> object_of ~defs loc map
      | Some "array" -> array_of ~defs loc map
      | Some typ ->
        let%bind repr = opt_string loc map "x-ocaml-repr" in
        let%bind converter = opt_string loc map "x-ocaml-converter" in
        let%map s = scalar_of loc ~typ ~repr ~converter in
        Ir.Scalar s)

and object_of ~defs loc map =
  let open Result.Let_syntax in
  let%bind required = string_list loc map "required" in
  let required = String.Set.of_list required in
  match Map.find map "properties" with
  | None -> err loc "an object needs properties"
  | Some props ->
    let ploc = Ir.child loc "properties" in
    (* Declaration order, not alphabetical. The generated decoder reads
       fields in IR order, and a cursor is only single-pass when that order
       matches the one the venue writes them in -- which is the whole reason
       the cursor exists. A String.Map here would silently throw that away. *)
    let%bind plist = lift ploc Jsonx.Dec.members props in
    let%bind fields =
      List.map plist ~f:(fun (json_name, sub) ->
        field_of ~defs ploc ~required ~json_name sub)
      |> Result.all
    in
    let%map () = check_name_collisions ploc fields in
    Ir.Object fields

and field_of ~defs ploc ~required ~json_name sub =
  let open Result.Let_syntax in
  let loc = Ir.child ploc json_name in
  let%bind map = members loc sub in
  let%bind annotated = opt_string loc map "x-ocaml-name" in
  let%bind ocaml_name = ocaml_name_of loc ~json_name ~annotated in
  let%map shape = shape_of ~defs loc sub in
  { Ir.json_name
  ; ocaml_name
  ; shape
  ; presence = (if Set.mem required json_name then Ir.Required else Ir.Optional)
  ; loc
  }

(* Two wire names mapping to one OCaml name is a build-time error, not a
   surprise at the end of a long compile. *)
and check_name_collisions loc fields =
  let by_name = String.Table.create () in
  let clash =
    List.find_map fields ~f:(fun f ->
      match Hashtbl.add by_name ~key:f.Ir.ocaml_name ~data:f.Ir.json_name with
      | `Ok -> None
      | `Duplicate ->
        Some (f.Ir.ocaml_name, Hashtbl.find_exn by_name f.Ir.ocaml_name, f.Ir.json_name))
  in
  match clash with
  | None -> Ok ()
  | Some (ocaml_name, a, b) ->
    errf loc "%S and %S both map to the OCaml name %S" a b ocaml_name

and array_of ~defs loc map =
  let open Result.Let_syntax in
  match Map.find map "prefixItems", Map.find map "items" with
  | Some prefix, _ ->
    let ploc = Ir.child loc "prefixItems" in
    let%bind items = lift ploc (Jsonx.Dec.list Fn.id) prefix in
    let%map shapes =
      List.mapi items ~f:(fun i v -> shape_of ~defs (Ir.child ploc (Int.to_string i)) v)
      |> Result.all
    in
    Ir.Tuple shapes
  | None, Some items ->
    let%map shape = shape_of ~defs (Ir.child loc "items") items in
    Ir.Array shape
  | None, None -> err loc "an array needs items or prefixItems"

(* A discriminated [oneOf]. Every branch must be a local [$ref]: a case's
   generated type and constructor are named after the [$defs] entry, and an
   inline branch would leave the generator inventing both. *)
and union_of ~defs loc map branches =
  let open Result.Let_syntax in
  let bloc = Ir.child loc "oneOf" in
  let%bind discriminator = opt_string loc map "x-ocaml-discriminator" in
  match discriminator with
  | None -> object_or_array_of ~defs bloc branches
  | Some discriminator ->
    let%bind items = lift bloc (Jsonx.Dec.list Fn.id) branches in
    let%map cases =
      List.mapi items ~f:(fun i branch ->
        let iloc = Ir.child bloc (Int.to_string i) in
        let%bind shape = shape_of ~defs iloc branch in
        match shape with
        | Ir.Ref def ->
          let%map tag = tag_of ~defs iloc ~discriminator ~def in
          { Ir.tag; def }
        | _ -> errf iloc "each oneOf branch must be a $ref to a $defs entry")
      |> Result.all
    in
    Ir.Union { Ir.discriminator; cases }

(* A [oneOf] without a discriminator is told apart by the value's JSON type,
   so its branches must have different ones; only an object and an array are
   supported, the one shape a venue has been seen to need. A branch may be a
   [$ref], resolved through the already-parsed [$defs] to find its type. *)
and object_or_array_of ~defs bloc branches =
  let open Result.Let_syntax in
  let%bind items = lift bloc (Jsonx.Dec.list Fn.id) branches in
  let%bind shapes =
    List.mapi items ~f:(fun i branch ->
      let iloc = Ir.child bloc (Int.to_string i) in
      let%map shape = shape_of ~defs iloc branch in
      iloc, shape)
    |> Result.all
  in
  let rec kind = function
    | Ir.Object _ -> Some `Object
    | Ir.Array _ -> Some `Array
    | Ir.Ref name -> Option.bind (List.Assoc.find defs name ~equal:String.equal) ~f:kind
    | _ -> None
  in
  let refused =
    "a oneOf without an x-ocaml-discriminator must be one object and one array, told \
     apart by the value's JSON type"
  in
  match shapes with
  | [ (aloc, a); (bloc', b) ] ->
    (match kind a, kind b with
     | Some `Object, Some `Array -> Ok (Ir.Object_or_array { object_ = a; array = b })
     | Some `Array, Some `Object -> Ok (Ir.Object_or_array { object_ = b; array = a })
     | None, _ -> err aloc refused
     | _, None -> err bloc' refused
     | _ -> err bloc refused)
  | _ -> err bloc refused
;;

(* Folded rather than mapped, so a [$def] can reference an earlier one and a
   union case can have its tag read from an already-parsed entry. Emit relies
   on the same declaration order, so a forward reference is refused here for
   the same reason it would not compile there. *)
let defs_of loc map =
  let open Result.Let_syntax in
  match Map.find map "$defs" with
  | None -> Ok []
  | Some defs ->
    let dloc = Ir.child loc "$defs" in
    let%bind dlist = lift dloc Jsonx.Dec.members defs in
    let%map reversed =
      List.fold_result dlist ~init:[] ~f:(fun acc (name, sub) ->
        let%map shape = shape_of ~defs:acc (Ir.child dloc name) sub in
        (name, shape) :: acc)
    in
    List.rev reversed
;;

let of_value value =
  let open Result.Let_syntax in
  let loc = Ir.root_loc in
  let%bind map = members loc value in
  let%bind () = reject_unknown loc map in
  let%bind id = opt_string loc map "$id" in
  let%bind title = opt_string loc map "x-ocaml-type-name" in
  let%bind fallback = opt_string loc map "title" in
  let%bind defs = defs_of loc map in
  let%bind root = shape_of_body ~defs loc map in
  match Option.first_some title fallback with
  | None -> err loc "no title or x-ocaml-type-name to name the generated type"
  | Some type_name ->
    Ok { Ir.id = Option.value id ~default:"<anonymous>"; type_name; root; defs }
;;

(* [Jsonx.Dec.of_string] frees the document before it returns, so the parse
   has to happen inside the callback. What comes back is an [Ir.t], which
   owns every string it carries and borrows nothing from the document. *)
let of_string payload =
  match Jsonx.Dec.of_string of_value payload with
  | Ok parsed -> parsed
  | Error e -> Error (of_jsondec Ir.root_loc e)
;;
