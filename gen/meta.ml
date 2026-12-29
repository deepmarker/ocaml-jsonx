open Core

(** A metadata projection: which few values of a message a reader extracts,
    checked against the message's {!Ir}.

    The IR describes the wire and nothing else, so what a consumer wants out
    of a message is stated beside the schema rather than inside it: a list
    of output fields, each a path into the schema, how its leaf is read, and
    -- when the path crosses an array -- how the values of its elements
    reduce to one. A projection that names a member the schema does not
    declare, reads a leaf as a type it is not, or crosses an array without
    saying how to reduce it is refused, naming the field.

    The result is a tree of the objects the reader has to walk. Everything
    off that tree is skipped unread. *)

type read =
  | String (** a JSON string, unescaped *)
  | Digits (** a JSON string of decimal digits, as an [int] *)
  | Int (** a JSON integer, as an [int] *)
[@@deriving sexp_of, compare, equal]

type reduce =
  | Min
  | Max
  | First
  | Last
[@@deriving sexp_of, compare, equal]

type field =
  { name : string (** the OCaml record field *)
  ; path : string list (** member names, with ["*"] for an array's elements *)
  ; read : read
  ; reduce : reduce option
  ; optional : bool
    (** [true] unless every member on the path is required and no array is
        crossed: the result field is then an option *)
  }
[@@deriving sexp_of]

type node =
  { members : (string * member) list (** in first-mention order *)
  ; reject : string list (** members whose presence means "not this message" *)
  }

and member =
  { required : bool
  ; target : target
  }

and target =
  | Leaf of int (** index into {!t.fields} *)
  | Object of node
  | Elements of elements
  | Object_or_elements of
      { obj : node option
      ; elts : elements option
      }
  (** a member that is an object or an array, by its JSON type: what is
      projected from each. A value of the kind with nothing projected is
      stepped over. *)

and elements =
  | Element_leaf of int
  | Element_object of node
[@@deriving sexp_of]

type t =
  { name : string (** names the generated module and its C symbol *)
  ; fields : field list
  ; root : node
  }
[@@deriving sexp_of]

type error = { message : string } [@@deriving sexp_of]

let to_string_hum { message } = message
let errf fmt = Printf.ksprintf (fun message -> Error { message }) fmt

(* {1 The projection file} *)

let ocaml_keywords =
  String.Set.of_list
    [ "and"
    ; "as"
    ; "assert"
    ; "begin"
    ; "class"
    ; "constraint"
    ; "do"
    ; "done"
    ; "downto"
    ; "else"
    ; "end"
    ; "exception"
    ; "external"
    ; "false"
    ; "for"
    ; "fun"
    ; "function"
    ; "functor"
    ; "if"
    ; "in"
    ; "include"
    ; "inherit"
    ; "initializer"
    ; "lazy"
    ; "let"
    ; "match"
    ; "method"
    ; "module"
    ; "mutable"
    ; "new"
    ; "nonrec"
    ; "object"
    ; "of"
    ; "open"
    ; "or"
    ; "private"
    ; "rec"
    ; "sig"
    ; "struct"
    ; "then"
    ; "to"
    ; "true"
    ; "try"
    ; "type"
    ; "val"
    ; "virtual"
    ; "when"
    ; "while"
    ; "with"
    ]
;;

(* Record fields and the module name are both spliced into generated code,
   so both have to be plain lowercase identifiers. *)
let identifier what s =
  let ok =
    (not (String.is_empty s))
    && Char.is_lowercase s.[0]
    && String.for_all s ~f:(fun c -> Char.is_alphanum c || Char.equal c '_')
    && not (Set.mem ocaml_keywords s)
  in
  if ok then Ok s else errf "%s %S is not a plain lowercase OCaml identifier" what s
;;

let read_of_string = function
  | "string" -> Ok String
  | "digits" -> Ok Digits
  | "int" -> Ok Int
  | s -> errf "unknown read %S (string, digits or int)" s
;;

let reduce_of_string = function
  | "min" -> Ok Min
  | "max" -> Ok Max
  | "first" -> Ok First
  | "last" -> Ok Last
  | s -> errf "unknown reduce %S (min, max, first or last)" s
;;

type spec_field =
  { s_name : string
  ; s_path : string list
  ; s_read : string option
  ; s_reduce : string option
  }

let known v keys =
  List.iter (Jsonx.Dec.members v) ~f:(fun (k, _) ->
    if not (List.mem keys k ~equal:String.equal)
    then
      Jsonx.Dec.refuse
        { Jsonx.Dec.path = []
        ; expected = sprintf "one of %s" (String.concat ~sep:", " keys)
        ; actual = sprintf "the key %S" k
        })
;;

let decode_spec =
  let open Jsonx.Dec in
  fun v ->
    known v [ "name"; "description"; "reject_if_present"; "fields" ];
    let c = cursor v in
    let name = req c "name" string in
    let reject = Option.value (opt c "reject_if_present" (list string)) ~default:[] in
    let fields =
      req
        c
        "fields"
        (list (fun v ->
           known v [ "name"; "path"; "read"; "reduce" ];
           let c = cursor v in
           { s_name = req c "name" string
           ; s_path = req c "path" (list string)
           ; s_read = opt c "read" string
           ; s_reduce = opt c "reduce" string
           }))
    in
    name, reject, fields
;;

(* {1 Checking against the IR} *)

let rec resolve (ir : Ir.t) (shape : Ir.shape) =
  match shape with
  | Ref name ->
    (match List.Assoc.find ir.defs name ~equal:String.equal with
     | Some s -> resolve ir s
     | None -> errf "reference to undeclared $defs/%s" name)
  | s -> Ok s
;;

let read_fits (read : read) (shape : Ir.shape) =
  match read, shape with
  | String, Scalar String | Digits, Scalar String -> true
  | Int, Scalar (Int | Int64 | Timestamp) -> true
  | _ -> false
;;

let reduce_fits read reduce =
  match read, reduce with
  | String, (Min | Max) -> false
  | _ -> true
;;

(* Walk [path] through [shape], returning whether every member on it is
   required, whether it crosses an array, and the leaf's shape. *)
let rec walk ir shape path ~required ~crosses =
  let open Result.Let_syntax in
  let%bind shape = resolve ir shape in
  match path, shape with
  | [], leaf -> Ok (required, crosses, leaf)
  | "*" :: rest, Ir.Array elt ->
    if crosses
    then errf "crosses two arrays, which a path may not"
    else (
      let%bind elt = resolve ir elt in
      match rest, elt with
      | _ :: _, Ir.Object_or_array _ ->
        errf "an array of object-or-array is not supported"
      | _ -> walk ir elt rest ~required ~crosses:true)
  (* Through an object-or-array, a value is only there when the message has
     the branch the path takes, so nothing below it is required. *)
  | "*" :: _, Ir.Object_or_array { array; _ } ->
    walk ir array path ~required:false ~crosses
  | _ :: _, Ir.Object_or_array { object_; _ } ->
    walk ir object_ path ~required:false ~crosses
  | "*" :: _, _ -> errf "\"*\" where the schema has no array"
  | m :: rest, Ir.Object fields ->
    (match List.find fields ~f:(fun f -> String.equal f.json_name m) with
     | None -> errf "the schema declares no member %S here" m
     | Some f ->
       let required = required && Ir.equal_presence f.presence Required in
       walk ir f.shape rest ~required ~crosses)
  | m :: _, _ -> errf "member %S where the schema has no object" m
;;

let check_field ir (s : spec_field) =
  let open Result.Let_syntax in
  let in_field r =
    Result.map_error r ~f:(fun { message } ->
      { message = sprintf "field %S: %s" s.s_name message })
  in
  in_field
    (let%bind name = identifier "field name" s.s_name in
     let%bind read = read_of_string (Option.value s.s_read ~default:"string") in
     let%bind reduce =
       match s.s_reduce with
       | None -> Ok None
       | Some r -> Result.map (reduce_of_string r) ~f:Option.some
     in
     let%bind () = if List.is_empty s.s_path then errf "an empty path" else Ok () in
     let%bind required, crosses, leaf =
       walk ir ir.root s.s_path ~required:true ~crosses:false
     in
     let%bind () =
       if read_fits read leaf
       then Ok ()
       else errf "cannot be read as %s" (Sexp.to_string (sexp_of_read read))
     in
     let%bind () =
       match crosses, reduce with
       | true, None -> errf "crosses an array, so it needs a reduce"
       | false, Some _ -> errf "crosses no array, so it takes no reduce"
       | true, Some r when not (reduce_fits read r) ->
         errf "a string reduces with first or last only"
       | _ -> Ok ()
     in
     Ok { name; path = s.s_path; read; reduce; optional = (not required) || crosses })
;;

(* {1 The tree the reader walks} *)

let empty = { members = []; reject = [] }

let element_shape = function
  | Ir.Array elt -> elt
  | s -> s
;;

let required_member shape m =
  match shape with
  | Ir.Object fields ->
    List.find fields ~f:(fun f -> String.equal f.Ir.json_name m)
    |> Option.value_map ~default:false ~f:(fun f -> Ir.equal_presence f.presence Required)
  | _ -> false
;;

(* Add [path] (ending at field [index]) under [node], whose schema is
   [shape]. Paths were checked by [walk], so only a clash between two
   fields -- one wanting a member as a value, another as an object -- is
   left to find here. *)
let rec insert ir node shape path index =
  let open Result.Let_syntax in
  let%bind shape = resolve ir shape in
  match path with
  | [] -> errf "internal: empty path"
  | m :: rest ->
    let member_shape =
      match shape with
      | Ir.Object fields ->
        List.find_map fields ~f:(fun f ->
          Option.some_if (String.equal f.json_name m) f.shape)
      | _ -> None
    in
    let%bind member_shape =
      match member_shape with
      | Some s -> resolve ir s
      | None -> errf "internal: %S not in schema" m
    in
    let existing = List.Assoc.find node.members m ~equal:String.equal in
    let%bind target =
      match rest, existing with
      | [], None -> Ok (Leaf index)
      | [], Some _ -> errf "member %S is projected twice" m
      | _ :: _, _ when is_object_or_array member_shape ->
        let obj, elts =
          match existing with
          | Some { target = Object_or_elements { obj; elts }; _ } -> obj, elts
          | _ -> None, None
        in
        (match member_shape, rest with
         | Ir.Object_or_array { array; _ }, "*" :: rest ->
           let%bind array = resolve ir array in
           let%map elts = insert_elements ir m elts (element_shape array) rest index in
           Object_or_elements { obj; elts = Some elts }
         | Ir.Object_or_array { object_; _ }, _ ->
           let%bind object_ = resolve ir object_ in
           let%map sub = insert ir (Option.value obj ~default:empty) object_ rest index in
           Object_or_elements { obj = Some sub; elts }
         | _ -> errf "internal: %S is not an object or an array" m)
      | "*" :: rest, (None | Some { target = Elements _; _ }) ->
        let prev =
          match existing with
          | Some { target = Elements e; _ } -> Some e
          | _ -> None
        in
        let%map e = insert_elements ir m prev (element_shape member_shape) rest index in
        Elements e
      | _ :: _, (None | Some { target = Object _; _ }) ->
        let sub =
          match existing with
          | Some { target = Object n; _ } -> n
          | _ -> empty
        in
        let%map sub = insert ir sub member_shape rest index in
        Object sub
      | _, Some _ -> errf "member %S is projected both as a value and as a container" m
    in
    let member = { required = required_member shape m; target } in
    let members =
      match existing with
      | None -> node.members @ [ m, member ]
      | Some _ ->
        List.map node.members ~f:(fun (k, v) ->
          if String.equal k m then k, member else k, v)
    in
    Ok { node with members }

(* The elements of member [m], whose shape is [elt], with [rest] added under
   them; [prev] is what was already projected from them. *)
and insert_elements ir m prev elt rest index =
  let open Result.Let_syntax in
  match rest, prev with
  | [], None -> Ok (Element_leaf index)
  | [], Some _ -> errf "the elements of %S are projected twice" m
  | _, (None | Some (Element_object _)) ->
    let sub =
      match prev with
      | Some (Element_object n) -> n
      | _ -> empty
    in
    let%map sub = insert ir sub elt rest index in
    Element_object sub
  | _, Some (Element_leaf _) ->
    errf "the elements of %S are projected both as values and as objects" m

and is_object_or_array = function
  | Ir.Object_or_array _ -> true
  | _ -> false
;;

let of_spec ir ~name ~reject specs =
  let open Result.Let_syntax in
  let%bind name = identifier "projection name" name in
  let%bind root_shape = resolve ir ir.root in
  let%bind () =
    match root_shape with
    | Ir.Object _ -> Ok ()
    | _ -> errf "the schema's root must be an object"
  in
  let%bind fields = List.map specs ~f:(check_field ir) |> Result.all in
  let%bind () =
    match List.find_a_dup fields ~compare:(fun a b -> String.compare a.name b.name) with
    | Some f -> errf "field %S is declared twice" f.name
    | None -> Ok ()
  in
  let%bind () = if List.is_empty fields then errf "no fields" else Ok () in
  let%bind root =
    List.foldi fields ~init:(Ok empty) ~f:(fun i acc f ->
      let%bind node = acc in
      insert ir node ir.root f.path i
      |> Result.map_error ~f:(fun { message } ->
        { message = sprintf "field %S: %s" f.name message }))
  in
  (* [reject_if_present] names members of the root object. *)
  let%bind () =
    match
      List.find reject ~f:(fun m -> List.Assoc.mem root.members m ~equal:String.equal)
    with
    | Some m -> errf "member %S is both projected and rejected" m
    | None -> Ok ()
  in
  Ok { name; fields; root = { root with reject } }
;;

let of_string ir payload =
  match Jsonx.Dec.of_string decode_spec payload with
  | Error e -> Error { message = Jsonx.Dec.to_string_hum e }
  | Ok (name, reject, specs) -> of_spec ir ~name ~reject specs
;;
