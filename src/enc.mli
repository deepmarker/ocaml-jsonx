(** Runtime support for generated direct yyjson encoders. *)

val add_member
  :  Yyjson.Mutable.doc
  -> Yyjson.Mutable.va
  -> string
  -> Yyjson.Mutable.va
  -> unit

val add_element : Yyjson.Mutable.doc -> Yyjson.Mutable.va -> Yyjson.Mutable.va -> unit

(** [to_string build] owns a fresh mutable yyjson document, installs the
    value returned by [build] as its root, serializes it, and frees the arena
    on both success and exception paths. *)
val to_string : (Yyjson.Mutable.doc -> Yyjson.Mutable.va) -> string
