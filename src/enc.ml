let add_member doc object_ name value =
  let key = Yyjson.Mutable.string doc name in
  if not (Yyjson.Mutable.obj_add doc object_ key value) then failwith "yyjson_mut_obj_add"
;;

let add_element doc array value =
  if not (Yyjson.Mutable.arr_add doc array value) then failwith "yyjson_mut_arr_add"
;;

let to_string build =
  let doc = Yyjson.Mutable.create () in
  Fun.protect
    ~finally:(fun () -> Yyjson.Mutable.free doc)
    (fun () ->
       let root = build doc in
       Yyjson.Mutable.doc_set_root doc root;
       Yyjson.Mutable.to_string doc)
;;
